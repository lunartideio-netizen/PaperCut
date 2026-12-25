import AppKit
import PaperCutCore
import SwiftUI

@MainActor
public final class PaperCutAppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?
    private var pendingOpenURL: URL?
    public weak var activeStore: EditorStore?
    public weak var mainWindow: NSWindow?

    public func applicationWillFinishLaunching(_ notification: Notification) {
        scrubVirtualDisplaySavedWindowFrames()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            self?.ensureMainWindowVisibleOnPhysicalScreen(orderFront: true)
        }
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        ensureMainWindowVisibleOnPhysicalScreen(orderFront: false)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ensureMainWindowVisibleOnPhysicalScreen(orderFront: true)
        return true
    }

    public func application(_ sender: NSApplication, open urls: [URL]) {
        guard let first = urls.first(where: { $0.isFileURL }) else { return }
        ensureMainWindowVisibleOnPhysicalScreen(orderFront: true)
        if let store = activeStore {
            store.importMedia(from: first)
        } else {
            pendingOpenURL = first
        }
    }

    public func registerMainWindow(_ window: NSWindow) {
        if mainWindow !== window {
            mainWindow = window
            configureMainWindowChrome(window)
            ensureMainWindowVisibleOnPhysicalScreen(orderFront: false)
        }
    }

    private func configureMainWindowChrome(_ win: NSWindow) {
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.styleMask.insert(.fullSizeContentView)
        win.isMovableByWindowBackground = false
    }

    /// 清理曾被虚拟屏幕（如 Open Computer Use）污染的窗口持久化坐标，防止窗口启动在不可见虚拟屏上
    private func scrubVirtualDisplaySavedWindowFrames() {
        let physicalScreens = NSScreen.screens.filter {
            !$0.localizedName.localizedCaseInsensitiveContains("Open Computer Use")
        }
        guard !physicalScreens.isEmpty else { return }

        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("NSWindow Frame ") {
            guard let raw = defaults.string(forKey: key) else { continue }
            let nums = raw.split(separator: " ").compactMap { Double($0) }
            guard nums.count >= 4 else { continue }
            let winRect = NSRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
            let onPhysical = physicalScreens.contains { screen in
                screen.visibleFrame.intersects(winRect.insetBy(dx: 60, dy: 60))
            }
            if !onPhysical {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func resolvePrimaryMainWindow() -> NSWindow? {
        if let tracked = mainWindow {
            return tracked
        }
        return NSApp.windows.first { win in
            !(win is NSPanel)
                && win.canBecomeMain
                && !(win.identifier?.rawValue.localizedCaseInsensitiveContains("settings") ?? false)
        }
    }

    /// 确保主窗口始终落在真实物理显示器可见区域内，绝不误修改 Settings 窗口样式
    public func ensureMainWindowVisibleOnPhysicalScreen(orderFront: Bool) {
        let physicalScreens = NSScreen.screens.filter {
            !$0.localizedName.localizedCaseInsensitiveContains("Open Computer Use")
        }
        guard let primaryScreen = physicalScreens.first ?? NSScreen.main else { return }
        guard let mainWin = resolvePrimaryMainWindow() else { return }

        if mainWin.isMiniaturized && orderFront {
            mainWin.deminiaturize(nil)
        }

        configureMainWindowChrome(mainWin)

        let currentScreenIsVirtual = mainWin.screen?.localizedName.localizedCaseInsensitiveContains("Open Computer Use") ?? true
        let intersectsPhysical = physicalScreens.contains { screen in
            screen.visibleFrame.intersects(mainWin.frame.insetBy(dx: 60, dy: 60))
        }

        if currentScreenIsVirtual || !intersectsPhysical {
            let visible = primaryScreen.visibleFrame
            let targetW = min(max(mainWin.frame.width, 980), max(980, visible.width - 60))
            let targetH = min(max(mainWin.frame.height, 640), max(640, visible.height - 60))
            let targetX = visible.midX - targetW / 2.0
            let targetY = visible.midY - targetH / 2.0
            mainWin.setFrame(NSRect(x: targetX, y: targetY, width: targetW, height: targetH), display: true)
        }

        if orderFront || !mainWin.isVisible {
            mainWin.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        activeStore?.teardown()
        // 严格零残留防爆盘：退出时彻底清空临时抽音轨目录与测试目录
        AudioWaveformExtractor.cleanupTemporaryFiles()
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// 唯一注册桌面级键盘监听器（严格隔离窗口：仅响应主编辑窗口，完全放行设置窗、气泡窗、表单与文本输入框）
    public func attachKeyMonitorIfNeeded(to store: EditorStore) {
        activeStore = store
        DispatchQueue.main.async { [weak self] in
            self?.ensureMainWindowVisibleOnPhysicalScreen(orderFront: true)
        }
        if let pending = pendingOpenURL {
            pendingOpenURL = nil
            store.importMedia(from: pending)
        }
        guard keyMonitor == nil else { return }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let store = self.activeStore else { return event }

            // 严格窗口隔离：非主窗口（如 Settings 偏好设置窗口、Popover 气泡、Sheet 表单）一律原样放行
            guard let eventWindow = event.window,
                  let mainWin = self.resolvePrimaryMainWindow(),
                  eventWindow === mainWin,
                  mainWin.attachedSheet == nil,
                  NSApp.modalWindow == nil else {
                return event
            }
            if let keyWin = NSApp.keyWindow,
               keyWin !== mainWin || keyWin.className.localizedCaseInsensitiveContains("Popover") {
                return event
            }

            let isTypingInTextView = (mainWin.firstResponder is NSTextView)
            if event.keyCode == 53 && !isTypingInTextView {
                if store.handleEscapeAction() {
                    return nil
                }
                return event
            }

            if isTypingInTextView || store.editingWordID != nil {
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .control, .option])

            // ⌘A：全选逐字稿所有词汇
            if mods == [.command], event.charactersIgnoringModifiers?.lowercased() == "a" {
                guard !store.words.isEmpty else { return event }
                store.selectAllWords()
                return nil
            }

            // ⌥Return：在当前选中末尾词后插入/取消强制断句符 ↵
            if mods == [.option], (event.keyCode == 36 || event.keyCode == 76) {
                guard !store.selectedWordIDs.isEmpty else { return event }
                store.toggleManualLineBreakOnSelection()
                return nil
            }

            guard mods.isEmpty else { return event }

            let shiftHeld = event.modifierFlags.contains(.shift)

            switch event.keyCode {
            case 49: // Space -> 播放 / 暂停
                guard store.metadata != nil else { return event }
                store.togglePlayPause()
                return nil

            case 51, 117: // Delete / Forward Delete -> 软删或恢复选中词汇
                guard !store.selectedWordIDs.isEmpty else { return event }
                store.toggleDeleteSelectedWords()
                return nil

            case 13: // W -> 展开/收起底部通栏波形轴
                guard store.metadata != nil else { return event }
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    store.isWaveformDrawerExpanded.toggle()
                }
                return nil

            case 36, 76: // Return -> 支持单选原地改字与多选连续词合并改字
                guard !store.selectedWordIDs.isEmpty else { return event }
                store.beginEditingSelectedWords()
                return nil

            case 123: // ← 左方向键
                guard !store.words.isEmpty else { return event }
                store.moveWordCursor(step: -1, extendSelection: shiftHeld)
                return nil

            case 124: // → 右方向键
                guard !store.words.isEmpty else { return event }
                store.moveWordCursor(step: 1, extendSelection: shiftHeld)
                return nil

            default:
                return event
            }
        }
    }
}

@main
public struct PaperCutApp: App {
    @NSApplicationDelegateAdaptor(PaperCutAppDelegate.self) private var appDelegate
    @State private var store = EditorStore()

    public init() {}

    public var body: some Scene {
        WindowGroup("PaperCut · 纸剪", id: "main") {
            ContentView(store: store)
                .background(
                    MainWindowAccessor { win in
                        appDelegate.registerMainWindow(win)
                    }
                )
                .frame(minWidth: 980, minHeight: 640)
                .handlesExternalEvents(preferring: Set(arrayLiteral: "*"), allowing: Set(arrayLiteral: "*"))
                .onAppear {
                    appDelegate.attachKeyMonitorIfNeeded(to: store)
                }
        }
        .handlesExternalEvents(matching: Set(arrayLiteral: "*"))
        .defaultSize(width: 1260, height: 800)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("导入口播视频 / 音频…") {
                    store.promptOpenMediaPanel()
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(store.isExporting)

                Menu("最近粗剪工程") {
                    if store.recentProjects.isEmpty {
                        Text("暂无最近工程")
                    } else {
                        ForEach(store.recentProjects.prefix(12)) { item in
                            Button("\(item.mediaDisplayName)  (\(TimecodeFormatter.mmss(item.originalDuration)) → \(TimecodeFormatter.mmss(item.roughCutDuration)))") {
                                store.openRecentProject(item)
                            }
                        }
                    }
                }
                .disabled(store.isExporting || store.isProcessingMedia)

                if store.metadata != nil {
                    Button("返回工程列表首页") {
                        store.closeCurrentProjectToHome()
                    }
                    .keyboardShortcut("w", modifiers: [.command, .option])
                    .disabled(store.isExporting || store.isImportingToJianying)
                }

                Divider()

                Button("使用当前模型重新转写") {
                    store.retranscribeCurrentMedia()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.metadata == nil || store.isProcessingMedia || store.isExporting)

                Divider()

                Button(store.isImportingToJianying ? "正在导入剪映…" : "一键导入剪映草稿") {
                    store.importDirectlyToJianying()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(store.metadata == nil || store.isImportingToJianying)

                Button(store.isExporting ? "取消另存导出" : "另存粗剪视频 + 对齐 SRT…") {
                    if store.isExporting {
                        store.cancelExport()
                    } else {
                        store.promptAndExportRoughCutFiles()
                    }
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(store.metadata == nil || store.isImportingToJianying)
            }

            CommandGroup(replacing: .undoRedo) {
                Button("撤销") {
                    if NSApp.keyWindow?.firstResponder is NSTextView {
                        NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                    } else if store.canUndo {
                        store.undo()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command])

                Button("重做") {
                    if NSApp.keyWindow?.firstResponder is NSTextView {
                        NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                    } else if store.canRedo {
                        store.redo()
                    }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }

            CommandMenu("粗剪操作") {
                Button(store.isPlaying ? "暂停预览" : "播放预览") {
                    store.togglePlayPause()
                }
                .disabled(store.metadata == nil)

                Button("全选逐字稿词汇 (⌘A)") {
                    store.selectAllWords()
                }
                .disabled(store.words.isEmpty)

                Button(store.selectedWordIDs.count > 1 ? "合并修改选中词汇 (↩)" : "修改选中词 (↩)") {
                    store.beginEditingSelectedWords()
                }
                .disabled(store.selectedWordIDs.isEmpty)

                Button("插入 / 取消强制字幕断句符 (⌥↩)") {
                    store.toggleManualLineBreakOnSelection()
                }
                .disabled(store.selectedWordIDs.isEmpty)

                Button("软删除 / 恢复选中文字") {
                    store.toggleDeleteSelectedWords()
                }
                .disabled(store.selectedWordIDs.isEmpty)

                Button("查找替换专有名词…") {
                    store.isFindReplaceVisible = true
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(store.metadata == nil)

                Divider()

                Button(store.isWaveformDrawerExpanded ? "收起底部波形轴 (W)" : "展开底部波形轴 (W)") {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        store.isWaveformDrawerExpanded.toggle()
                    }
                }
                .disabled(store.metadata == nil)
            }
        }

        Settings {
            PaperCutSettingsView(store: store) {
                appDelegate.ensureMainWindowVisibleOnPhysicalScreen(orderFront: true)
            }
        }
        .restorationBehavior(.disabled)
    }
}
