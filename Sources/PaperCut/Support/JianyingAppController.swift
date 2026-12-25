import AppKit
import CoreGraphics
import Foundation
import PaperCutCore

/// 剪映客户端当前运行态分类
public enum JianyingRunningState: Sendable, Equatable {
    /// 未运行
    case notRunning
    /// 仅驻留菜单栏托盘或停留在启动器首页（无活跃编辑工程）
    case idleInTrayOrHome
    /// 正在编辑器中打开某个工程（附带可选工程名）
    case editingActiveProject(projectName: String?)
}

/// 当检测到剪映正在编辑其他工程时的用户决策
public enum ActiveEditorConflictChoice: Sendable, Equatable {
    case restartAndLoadNow
    case writeOnlyWithoutRestart
    case cancel
}

/// 剪映专业版（`com.lemon.lvpro` / `VideoFusion-macOS.app`）探测、安全落盘协调与直开草稿控制器
@MainActor
public enum JianyingAppController {
    public static let bundleIdentifier = "com.lemon.lvpro"

    private struct NativeBridgeDescriptor: Decodable {
        let port: Int
        let token: String
        let pid: Int32?
    }

    private struct EditorStatePayload: Decodable {
        let ready: Bool?
        let projectId: String?
        let projectName: String?
        let openingProjectId: String?
    }

    /// 优先探测外置应用盘 `/Volumes/Apps`，再回退系统 `/Applications` 与 LaunchServices
    public static func locateJianyingAppURL() -> URL? {
        let fm = FileManager.default
        let explicitCandidates = [
            "/Volumes/Apps/VideoFusion-macOS.app",
            "/Volumes/Apps/剪映专业版.app",
            "/Applications/VideoFusion-macOS.app",
            "/Applications/剪映专业版.app"
        ]
        for path in explicitCandidates where fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    /// 探测剪映当前运行状态：优先通过剪映本地桥接 `/editor/state` 精确核实是否有已打开工程，回退窗口尺寸启发式判断
    public static func inspectRunningState() async -> JianyingRunningState {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated }
        guard !runningApps.isEmpty else {
            return .notRunning
        }

        let pids = Set(runningApps.map(\.processIdentifier))

        // 1. 优先查询剪映本机 Native Bridge（校验 bridge.pid 属于当前存活剪映进程，防残留 JSON 误判）
        if let bridge = readNativeBridgeDescriptor(),
           (bridge.pid == nil || pids.contains(bridge.pid!)),
           let state = await fetchEditorState(bridge: bridge) {
            let activeID = (state.projectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let openingID = (state.openingProjectId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if state.ready == true && !activeID.isEmpty {
                let name = (state.projectName ?? "").isEmpty ? nil : state.projectName
                return .editingActiveProject(projectName: name)
            }
            if !openingID.isEmpty {
                return .editingActiveProject(projectName: state.projectName)
            }
            return .idleInTrayOrHome
        }

        // 2. 保守回退：当剪映运行中但 Native Bridge 未明确返回闲置时，不再仅凭可见窗口尺寸猜闲置（防最小化/分屏编辑被误杀）
        return .editingActiveProject(projectName: nil)
    }

    /// 弹窗询问：检测到剪映正在编辑其他工程时如何处理
    public static func promptActiveEditorConflict(
        currentProjectName: String?,
        proposedDraftBaseName: String
    ) -> ActiveEditorConflictChoice {
        let alert = NSAlert()
        alert.alertStyle = .informational
        if let currentProjectName, !currentProjectName.isEmpty {
            alert.messageText = "剪映当前正在编辑「\(currentProjectName)」，是否切换到新草稿？"
        } else {
            alert.messageText = "剪映正在打开其他工程，是否重启以打开新草稿？"
        }
        alert.informativeText = "选择「保存并打开新草稿」将让剪映自动保存当前进度、刷新草稿索引并直接进入「\(proposedDraftBaseName)」的多轨时间轴；若不想打断当前剪辑，可选择「仅写入草稿库」。"
        alert.addButton(withTitle: "保存并打开新草稿")
        alert.addButton(withTitle: "仅写入草稿库（稍后打开）")
        alert.addButton(withTitle: "取消")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .restartAndLoadNow
        case .alertSecondButtonReturn:
            return .writeOnlyWithoutRestart
        default:
            return .cancel
        }
    }

    /// 优雅退出正在运行的剪映客户端并等待落盘结束（避免剪映退出时用旧内存列表覆盖新写入的 `root_meta_info.json`）
    public static func gracefullyTerminateRunningJianying(timeoutSeconds: Double = 5.0) async -> Bool {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated }
        guard !apps.isEmpty else { return true }

        for app in apps {
            _ = app.terminate()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let alive = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                .contains { !$0.isTerminated }
            if !alive {
                try? await Task.sleep(for: .milliseconds(160))
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// 启动剪映专业版；若传入 `draftID` 且本机剪映支持本地桥接，自动直接打开该草稿进入多轨时间轴编辑器
    public static func launchJianying(openingDraftID draftID: String? = nil) async throws {
        guard let appURL = locateJianyingAppURL() else {
            throw PaperCutDomainError.jianyingAppNotFound
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let launchedApp = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)

        guard let draftID, !draftID.isEmpty else { return }

        // 后台轮询等待剪映本地桥接就绪（冷启动通常 1.5~4 秒），支持响应任务取消
        let targetPID = launchedApp.processIdentifier
        let deadline = Date().addingTimeInterval(9.0)
        while !Task.isCancelled && Date() < deadline {
            do {
                try await Task.sleep(for: .milliseconds(280))
            } catch {
                return
            }
            guard !Task.isCancelled, let bridge = readNativeBridgeDescriptor() else { continue }
            if let bridgePID = bridge.pid, targetPID > 0, bridgePID != targetPID {
                continue
            }
            if await requestOpenProjectInEditor(bridge: bridge, draftID: draftID) {
                break
            }
        }
    }

    // MARK: - 本地 Native Bridge 通信（127.0.0.1 零云端、零积分消耗）

    private static func readNativeBridgeDescriptor() -> NativeBridgeDescriptor? {
        let tmpDir = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let fileURL = URL(fileURLWithPath: tmpDir, isDirectory: true)
            .appendingPathComponent("infinite-canvas-native-bridge.json")
        guard let data = try? Data(contentsOf: fileURL),
              let desc = try? JSONDecoder().decode(NativeBridgeDescriptor.self, from: data),
              desc.port > 0,
              desc.port <= 65535,
              !desc.token.isEmpty else {
            return nil
        }
        return desc
    }

    private static func fetchEditorState(bridge: NativeBridgeDescriptor) async -> EditorStatePayload? {
        guard let url = URL(string: "http://127.0.0.1:\(bridge.port)/editor/state") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 0.35)
        req.httpMethod = "GET"
        req.setValue(bridge.token, forHTTPHeaderField: "x-infinite-canvas-native-token")
        req.setValue("1", forHTTPHeaderField: "x-jianying-mcp-protocol")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200 else {
            return nil
        }
        return try? JSONDecoder().decode(EditorStatePayload.self, from: data)
    }

    private static func requestOpenProjectInEditor(bridge: NativeBridgeDescriptor, draftID: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(bridge.port)/editor/project/open") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 2.0)
        req.httpMethod = "POST"
        req.setValue(bridge.token, forHTTPHeaderField: "x-infinite-canvas-native-token")
        req.setValue("1", forHTTPHeaderField: "x-jianying-mcp-protocol")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["projectId": draftID])

        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return false
        }
        return true
    }
}
