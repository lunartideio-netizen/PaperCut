import CryptoKit
import Foundation

/// 集中式无感自动保存、断点秒恢复与最近粗剪工程管理服务
/// - 优先默认落盘外置盘 `/Volumes/Files/PaperCut/Projects`（若已挂载），严格保护主硬盘空间，且绝不往用户原视频目录写入零碎附属文件
public enum ProjectPersistenceService {
    public static let customRootDefaultsKey = "PaperCut.projectsRootPath"
    public static let defaultExternalProjectsPath = "/Volumes/Files/PaperCut/Projects"
    private static let indexFileName = "recent_projects.json"
    private static let maxRecentProjects = 30

    /// 解析当前生效的工程快照库目录（若用户明确指定的外置卷已拔出，仍保留目标路径而绝不静默脑裂回写主硬盘）
    public static func resolveProjectsRootDirectory(customOverride: URL? = nil) -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        if let customOverride {
            return customOverride
        }

        if let savedPath = UserDefaults.standard.string(forKey: customRootDefaultsKey),
           !savedPath.isEmpty {
            return URL(fileURLWithPath: savedPath, isDirectory: true)
        }

        if fm.fileExists(atPath: "/Volumes/Files", isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: defaultExternalProjectsPath, isDirectory: true)
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return appSupport.appendingPathComponent("PaperCut/Projects", isDirectory: true)
    }

    /// 校验目标保存目录所在外置卷是否已挂载（防止向 `/Volumes/<未挂载卷>` 误建空文件夹或写入失败）
    public static func isTargetVolumeMounted(for directory: URL) -> Bool {
        let path = directory.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return true }
        let comps = path.split(separator: "/")
        guard comps.count >= 2 else { return false }
        let volumeRoot = "/Volumes/\(comps[1])"
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: volumeRoot, isDirectory: &isDir) && isDir.boolValue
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

    /// 按快照 ID 直接加载工程（强制校验 schemaVersion 一致性）
    public static func loadSnapshot(byID id: String, rootDirectory: URL? = nil) -> ProjectSnapshot? {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        guard isTargetVolumeMounted(for: root) else { return nil }
        let snapshotURL = root.appendingPathComponent("\(id).papercut.json")
        guard let data = try? Data(contentsOf: snapshotURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(ProjectSnapshot.self, from: data),
              snapshot.schemaVersion == ProjectSnapshot.currentSchemaVersion else {
            return nil
        }
        return snapshot
    }

    /// 原子保存完整工程快照并同步更新首页最近工程索引，返回更新后的最近列表避免二次读盘
    @discardableResult
    public static func saveSnapshot(
        _ snapshot: ProjectSnapshot,
        roughCutDuration: Double,
        savedPercentage: Int,
        rootDirectory: URL? = nil
    ) throws -> [SavedProjectSummary] {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        guard isTargetVolumeMounted(for: root) else {
            throw PaperCutDomainError.exportFailed(reason: "工程自动保存库所在外置硬盘未挂载（\(root.path)），请插好硬盘或更换保存库目录")
        }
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
        // 替换同路径旧记录时同步删除旧 ID 快照文件，防磁盘孤儿积累
        let replacedIDs = list
            .filter { $0.mediaPath == summary.mediaPath && $0.id != summary.id }
            .map(\.id)
        for oldID in replacedIDs {
            try? fm.removeItem(at: root.appendingPathComponent("\(oldID).papercut.json"))
        }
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
        return list
    }

    /// 读取最近粗剪工程列表（索引损坏时自动备份 .corrupt.json 并从磁盘 *.papercut.json 重建，绝不静默清空）
    public static func listRecentProjects(rootDirectory: URL? = nil) -> [SavedProjectSummary] {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        guard isTargetVolumeMounted(for: root) else { return [] }
        let fm = FileManager.default
        let indexURL = root.appendingPathComponent(indexFileName)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if fm.fileExists(atPath: indexURL.path) {
            if let data = try? Data(contentsOf: indexURL),
               let decoded = try? decoder.decode([SavedProjectSummary].self, from: data) {
                return decoded
            }
            // 索引文件存在但已损坏：先留备份再从磁盘快照重建
            let corruptBackup = root.appendingPathComponent("recent_projects.corrupt.json")
            try? fm.removeItem(at: corruptBackup)
            try? fm.copyItem(at: indexURL, to: corruptBackup)
            return rebuildIndexFromSnapshots(in: root)
        }
        return []
    }

    private static func rebuildIndexFromSnapshots(in root: URL) -> [SavedProjectSummary] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var rebuilt: [SavedProjectSummary] = []

        for url in urls where url.lastPathComponent.hasSuffix(".papercut.json") {
            guard let data = try? Data(contentsOf: url),
                  let snap = try? decoder.decode(ProjectSnapshot.self, from: data),
                  snap.schemaVersion == ProjectSnapshot.currentSchemaVersion else {
                continue
            }
            let cuts = TimelineSplicer.computeCutRanges(
                totalDuration: snap.metadata.duration,
                words: snap.words,
                silences: snap.silences,
                wordCutPaddingMs: snap.autoCleanSettings.wordCutPaddingMs
            )
            let keeps = TimelineSplicer.computeKeepRanges(totalDuration: snap.metadata.duration, cutRanges: cuts)
            let roughDur = TimelineSplicer.totalKeptDuration(keeps)
            let savedPct = snap.metadata.duration > 0
                ? Int(round(max(0, 1.0 - roughDur / snap.metadata.duration) * 100))
                : 0
            let retakeCount = snap.words.reduce(0) { $0 + (($1.isDeleted && $1.deletionReason == .retakeNG) ? 1 : 0) }
            let fillerCount = snap.words.reduce(0) { $0 + (($1.isDeleted && $1.deletionReason == .filler) ? 1 : 0) }
            rebuilt.append(
                SavedProjectSummary(
                    id: snap.id,
                    mediaPath: snap.mediaPath,
                    mediaDisplayName: URL(fileURLWithPath: snap.mediaPath).lastPathComponent,
                    originalDuration: snap.metadata.duration,
                    roughCutDuration: roughDur,
                    savedPercentage: savedPct,
                    engineKind: snap.engineKind,
                    retakeCutCount: retakeCount,
                    fillerCutCount: fillerCount,
                    updatedAt: snap.updatedAt
                )
            )
        }
        rebuilt.sort { $0.updatedAt > $1.updatedAt }
        let trimmed = Array(rebuilt.prefix(maxRecentProjects))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let indexData = try? encoder.encode(trimmed) {
            try? indexData.write(to: root.appendingPathComponent(indexFileName), options: .atomic)
        }
        return trimmed
    }

    /// 删除指定工程快照及最近列表记录
    @discardableResult
    public static func removeProject(id: String, rootDirectory: URL? = nil) -> [SavedProjectSummary] {
        let root = resolveProjectsRootDirectory(customOverride: rootDirectory)
        guard isTargetVolumeMounted(for: root) else { return [] }
        let fm = FileManager.default
        try? fm.removeItem(at: root.appendingPathComponent("\(id).papercut.json"))

        var list = listRecentProjects(rootDirectory: root)
        list.removeAll { $0.id == id }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let indexData = try? encoder.encode(list) {
            try? indexData.write(to: root.appendingPathComponent(indexFileName), options: .atomic)
        }
        return list
    }
}
