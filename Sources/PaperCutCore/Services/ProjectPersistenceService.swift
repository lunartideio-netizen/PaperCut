import CryptoKit
import Foundation

/// 集中式无感自动保存、断点秒恢复与最近粗剪工程管理服务
/// - 优先默认落盘外置盘 `/Volumes/Files/PaperCut/Projects`（若已挂载），严格保护主硬盘空间，且绝不往用户原视频目录写入零碎附属文件
public enum ProjectPersistenceService {
    public static let customRootDefaultsKey = "PaperCut.projectsRootPath"
    public static let defaultExternalProjectsPath = "/Volumes/Files/PaperCut/Projects"
    private static let indexFileName = "recent_projects.json"
    private static let maxRecentProjects = 30

    /// 解析当前生效的工程快照库目录（支持自定义覆盖 → 外置 `/Volumes/Files/PaperCut/Projects` → Application Support 兜底）
    public static func resolveProjectsRootDirectory(customOverride: URL? = nil) -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        if let customOverride {
            return customOverride
        }

        if let savedPath = UserDefaults.standard.string(forKey: customRootDefaultsKey),
           !savedPath.isEmpty {
            let parentExists = fm.fileExists(
                atPath: URL(fileURLWithPath: savedPath).deletingLastPathComponent().path,
                isDirectory: &isDir
            )
            if parentExists || fm.fileExists(atPath: savedPath) {
                return URL(fileURLWithPath: savedPath, isDirectory: true)
            }
        }

        if fm.fileExists(atPath: "/Volumes/Files", isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: defaultExternalProjectsPath, isDirectory: true)
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return appSupport.appendingPathComponent("PaperCut/Projects", isDirectory: true)
    }

    /// 读取媒体文件指纹（标准化路径 + 字节数 + 修改时间）并派生稳定快照 ID
    public static func mediaIdentity(for mediaURL: URL) -> (id: String, size: UInt64, modifiedTimestamp: Double)? {
        let standardized = mediaURL.standardizedFileURL.path
        // 位于系统临时目录的测试文件不做跨会话最近工程持久化
        if JianyingDraftExporter.isTemporaryMediaFile(mediaURL) {
            return nil
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: standardized) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        guard size > 0 else { return nil }

        let rawKey = "\(standardized)|\(size)|\(Int64(mtime.rounded()))"
        let digest = SHA256.hash(data: Data(rawKey.utf8))
        let hexID = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return (hexID, size, mtime)
    }

    /// 尝试按媒体文件匹配未过期的已存工程快照（原片若被替换或重剪覆盖则自动失效）
    public static func loadSnapshot(forMediaURL mediaURL: URL, rootDirectory: URL? = nil) -> ProjectSnapshot? {
        guard let identity = mediaIdentity(for: mediaURL) else { return nil }
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        let snapshotURL = root.appendingPathComponent("\(identity.id).papercut.json")
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(ProjectSnapshot.self, from: data),
              snapshot.schemaVersion == ProjectSnapshot.currentSchemaVersion,
              snapshot.mediaFileSize == identity.size,
              abs(snapshot.mediaModifiedTimestamp - identity.modifiedTimestamp) < 2.0 else {
            return nil
        }
        return snapshot
    }

    /// 按快照 ID 直接加载工程（供首页「最近粗剪列表」点击续剪）
    public static func loadSnapshot(byID id: String, rootDirectory: URL? = nil) -> ProjectSnapshot? {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        let snapshotURL = root.appendingPathComponent("\(id).papercut.json")
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ProjectSnapshot.self, from: data)
    }

    /// 原子保存完整工程快照并同步更新首页最近工程索引
    public static func saveSnapshot(
        _ snapshot: ProjectSnapshot,
        roughCutDuration: Double,
        savedPercentage: Int,
        rootDirectory: URL? = nil
    ) throws {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let snapshotURL = root.appendingPathComponent("\(snapshot.id).papercut.json")
        let data = try encoder.encode(snapshot)
        try data.write(to: snapshotURL, options: .atomic)

        let retakeCount = snapshot.words.reduce(0) {
            $0 + (($1.isDeleted && $1.deletionReason == .retakeNG) ? 1 : 0)
        }
        let fillerCount = snapshot.words.reduce(0) {
            $0 + (($1.isDeleted && $1.deletionReason == .filler) ? 1 : 0)
        }

        let summary = SavedProjectSummary(
            id: snapshot.id,
            mediaPath: snapshot.mediaPath,
            mediaDisplayName: URL(fileURLWithPath: snapshot.mediaPath).lastPathComponent,
            originalDuration: snapshot.metadata.duration,
            roughCutDuration: roughCutDuration,
            savedPercentage: savedPercentage,
            engineKind: snapshot.engineKind,
            retakeCutCount: retakeCount,
            fillerCutCount: fillerCount,
            updatedAt: snapshot.updatedAt
        )

        var list = listRecentProjects(rootDirectory: root)
        // 同一原视频路径只保留最新一条摘要，避免列表重复堆积
        list.removeAll { $0.id == summary.id || $0.mediaPath == summary.mediaPath }
        list.insert(summary, at: 0)

        if list.count > maxRecentProjects {
            let evicted = list.suffix(from: maxRecentProjects)
            for old in evicted {
                try? fm.removeItem(at: root.appendingPathComponent("\(old.id).papercut.json"))
            }
            list = Array(list.prefix(maxRecentProjects))
        }

        let indexURL = root.appendingPathComponent(indexFileName)
        let indexData = try encoder.encode(list)
        try indexData.write(to: indexURL, options: .atomic)
    }

    /// 读取最近粗剪工程列表（按最近修改时间倒序）
    public static func listRecentProjects(rootDirectory: URL? = nil) -> [SavedProjectSummary] {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        let indexURL = root.appendingPathComponent(indexFileName)
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SavedProjectSummary].self, from: data)) ?? []
    }

    /// 删除指定工程快照及最近列表记录
    public static func removeProject(id: String, rootDirectory: URL? = nil) {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        let fm = FileManager.default
        try? fm.removeItem(at: root.appendingPathComponent("\(id).papercut.json"))

        var list = listRecentProjects(rootDirectory: root)
        list.removeAll { $0.id == id }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let indexData = try? encoder.encode(list) {
            try? indexData.write(to: root.appendingPathComponent(indexFileName), options: .atomic)
        }
    }
}
