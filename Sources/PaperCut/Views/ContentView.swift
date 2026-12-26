import AppKit
import PaperCutCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private enum HomeArtworkCache {
    private static var cache: [String: NSImage?] = [:]

    private static func load(key: String, candidates: [String]) -> NSImage? {
        if let cached = cache[key] {
            return cached
        }
        let exts = ["png", "webp", "jpg", "jpeg"]
        var found: NSImage?
        outer: for name in candidates {
            for ext in exts {
                if let bundleURL = Bundle.main.url(forResource: name, withExtension: ext),
                   let img = NSImage(contentsOf: bundleURL) {
                    found = img
                    break outer
                }
            }
        }
        cache[key] = found
        return found
    }

    static func emptyRecent(isDark: Bool) -> NSImage? {
        load(
            key: isDark ? "empty_dark" : "empty_light",
            candidates: isDark
                ? ["EmptyRecentProjectsDark", "EmptyRecentProjects", "EmptyState"]
                : ["EmptyRecentProjects", "EmptyState", "empty_recent_projects"]
        )
    }

    static func dropIdle(isDark: Bool) -> NSImage? {
        load(
            key: isDark ? "drop_idle_dark" : "drop_idle_light",
            candidates: isDark ? ["HomeDropIdleDark", "HomeDropIdle"] : ["HomeDropIdle"]
        )
    }

    static func dropActive(isDark: Bool) -> NSImage? {
        load(
            key: isDark ? "drop_active_dark" : "drop_active_light",
            candidates: isDark ? ["HomeDropActiveDark", "HomeDropActive"] : ["HomeDropActive"]
        )
    }
}

/// 3D 纸卡翻面交互视图：单参数 Animatable 驱动 Y 轴 180° 连续翻转，90° 侧身瞬间零重影无缝交接，支持中途打断回弹
private struct PaperFlipDropCard: View, @MainActor Animatable {
    var flipProgress: Double
    let idleImage: NSImage?
    let activeImage: NSImage?
    let idleSize: CGSize
    let activeSize: CGSize
    let palette: PaperCutPalette
    let reduceMotion: Bool

    var animatableData: Double {
        get { flipProgress }
        set { flipProgress = newValue }
    }

    var body: some View {
        let clamped = min(max(flipProgress, 0), 1)
        let angle = flipProgress * 180.0
        let showingBack = angle >= 90.0
        // 翻转中途微抬（像拿起纸卡翻面），翻正后轻稳落位
        let midFlipLift = sin(clamped * .pi)
        let scale = reduceMotion ? 1.0 : (1.0 + 0.055 * midFlipLift + 0.025 * clamped)
        let shadowAlpha = reduceMotion ? 0.0 : (0.09 * midFlipLift + 0.04 * clamped)

        ZStack {
            // 正面：折纸胶片口袋（0° → 90° 侧身隐去）
            Group {
                if let idleImage {
                    Image(nsImage: idleImage)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .scaledToFit()
                        .frame(maxWidth: idleSize.width, maxHeight: idleSize.height)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(palette.inkSecondary)
                }
            }
            .opacity(reduceMotion ? (1.0 - clamped) : (showingBack ? 0.0 : 1.0))
            .rotation3DEffect(
                .degrees(reduceMotion ? 0 : angle),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.42
            )

            // 背面：纸剪交叉丝带 +（-90° → 0° 迎面旋出）
            Group {
                if let activeImage {
                    Image(nsImage: activeImage)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                        .scaledToFit()
                        .frame(maxWidth: activeSize.width, maxHeight: activeSize.height)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 34, weight: .regular))
                        .foregroundStyle(palette.accent)
                }
            }
            .opacity(reduceMotion ? clamped : (showingBack ? 1.0 : 0.0))
            .rotation3DEffect(
                .degrees(reduceMotion ? 0 : (angle - 180.0)),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.42
            )
        }
        .scaleEffect(scale)
        .shadow(
            color: palette.inkPrimary.opacity(palette.isDark ? shadowAlpha * 1.4 : shadowAlpha),
            radius: 14,
            y: 7
        )
    }
}

/// 根视图：一体化无框顶栏 + 错误恢复与模型状态栏 + A+C 融合工作区
public struct ContentView: View {
    @Bindable var store: EditorStore
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDropTargeted: Bool = false
    @State private var isDropHovered: Bool = false
    @State private var projectPendingDelete: SavedProjectSummary?

    public init(store: EditorStore) {
        self.store = store
    }

    private var palette: PaperCutPalette {
        PaperCutPalette.resolve(mode: store.appearanceMode, systemScheme: systemColorScheme)
    }

    public var body: some View {
        VStack(spacing: 0) {
            unifiedEditorialHeader

            modelAndErrorGuidanceStack

            if store.metadata == nil {
                emptyDropZoneCanvas
            } else {
                activeEditorWorkspace
            }
        }
        .background(palette.canvasBg)
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(store.appearanceMode.preferredColorScheme)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }
        .confirmationDialog(
            "确认移除最近粗剪记录？",
            isPresented: Binding(
                get: { projectPendingDelete != nil },
                set: { if !$0 { projectPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移出记录（不删除原视频）", role: .destructive) {
                if let target = projectPendingDelete {
                    store.removeRecentProject(target)
                }
                projectPendingDelete = nil
            }
            Button("取消", role: .cancel) {
                projectPendingDelete = nil
            }
        } message: {
            if let target = projectPendingDelete {
                Text("将清除「\(target.mediaDisplayName)」的自动保存粗剪快照，原视频文件不受影响。")
            }
        }
        .task {
            await store.refreshModelStatus()
        }
    }

    // MARK: - 1. 一体化无缝顶栏（红绿灯融入亚麻背景；全顶栏背景可拖拽，首页极简）

    private var unifiedEditorialHeader: some View {
        ZStack {
            // 全顶栏背景拖拽层（点击非控件区域即可拖动窗口，无需先激活窗口）
            palette.canvasBg
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)

            HStack(spacing: 10) {
                if let meta = store.metadata {
                    // 编辑页左侧：< 首页 / 文件名 + 压缩时长胶囊
                    HStack(spacing: 8) {
                        Button {
                            store.closeCurrentProjectToHome()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 11.5, weight: .bold))
                                Text("首页")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(palette.inkPrimary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(EditorialIconButtonStyle(palette: palette))
                        .fixedSize()
                        .disabled(store.isExporting || store.isImportingToJianying)
                        .accessibilityLabel("返回首页与最近粗剪工程列表")
                        .help("返回首页与最近粗剪工程列表 (⌥⌘W)")

                        Text("/")
                            .foregroundStyle(palette.inkMuted)
                            .fixedSize()

                        Text(meta.url.lastPathComponent)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.inkPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(minWidth: 48, maxWidth: 220, alignment: .leading)

                        HStack(spacing: 5) {
                            Text(TimecodeFormatter.mmss(meta.duration))
                                .foregroundStyle(palette.inkSecondary)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(palette.inkMuted)
                            Text(TimecodeFormatter.mmss(store.roughCutDuration))
                                .foregroundStyle(palette.inkPrimary)
                            if store.savedPercentage > 0 {
                                Text("(-\(store.savedPercentage)%)")
                                    .foregroundStyle(palette.accentText)
                            }
                        }
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.surfaceElevated, in: Capsule())
                    }
                } else {
                    // 首页左侧：纯品牌标识
                    HStack(spacing: 6) {
                        Image(systemName: "scissors")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(palette.accent)
                        Text("PaperCut · 纸剪")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(palette.inkPrimary)
                            .lineLimit(1)
                    }
                    .fixedSize()
                }

                // 顶栏中部留白始终保留最小 28pt 可拖拽区域
                Color.clear
                    .frame(minWidth: 28, maxWidth: .infinity, minHeight: 32)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)

                if store.metadata == nil {
                    // 首页右侧：仅保留深浅外观与偏好设置
                    HStack(spacing: 8) {
                        appearanceMenuButton

                        SettingsLink {
                            HStack(spacing: 5) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 12.5, weight: .medium))
                                Text("设置")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundStyle(palette.inkPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.controlBorder, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .accessibilityLabel("偏好设置")
                        .help("打开偏好设置：语音模型、存储目录、剪映路径与口癖词库 (⌘,)")
                    }
                } else {
                    // 编辑页右侧：撤销/重做 | 查找、设置 | 另存、一键导入剪映
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            Button {
                                store.undo()
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .frame(width: 26, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(EditorialIconButtonStyle(palette: palette))
                            .foregroundStyle(store.canUndo ? palette.inkPrimary : palette.inkMuted)
                            .disabled(!store.canUndo)
                            .accessibilityLabel("撤销")
                            .help("撤销 (⌘Z)")

                            Button {
                                store.redo()
                            } label: {
                                Image(systemName: "arrow.uturn.forward")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .frame(width: 26, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(EditorialIconButtonStyle(palette: palette))
                            .foregroundStyle(store.canRedo ? palette.inkPrimary : palette.inkMuted)
                            .disabled(!store.canRedo)
                            .accessibilityLabel("重做")
                            .help("重做 (⇧⌘Z)")
                        }
                        .fixedSize()

                        Rectangle()
                            .fill(palette.hairline)
                            .frame(width: 1, height: 15)

                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                                store.isFindReplaceVisible.toggle()
                            }
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(store.isFindReplaceVisible ? palette.accentText : palette.inkPrimary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(EditorialIconButtonStyle(palette: palette, isActive: store.isFindReplaceVisible))
                        .fixedSize()
                        .accessibilityLabel("查找替换")
                        .help("全局查找替换或批量软删 (⌘F)")

                        SettingsLink {
                            Image(systemName: "gearshape")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.inkPrimary)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(EditorialIconButtonStyle(palette: palette))
                        .fixedSize()
                        .accessibilityLabel("偏好设置")
                        .help("偏好设置：语音模型切换、目录与词库 (⌘,)")

                        Rectangle()
                            .fill(palette.hairline)
                            .frame(width: 1, height: 15)

                        Button {
                            if store.isExporting {
                                store.cancelExport()
                            } else {
                                store.promptAndExportRoughCutFiles()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: store.isExporting ? "xmark.circle.fill" : "folder.badge.plus")
                                    .font(.system(size: 11.5, weight: .medium))
                                Text(store.isExporting ? "取消另存" : "另存视频+SRT…")
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(store.isExporting ? palette.accentText : palette.inkPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                store.isExporting ? palette.accentSoft : palette.surfaceElevated,
                                in: RoundedRectangle(cornerRadius: 7)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(store.isExporting ? palette.accentBorder : palette.controlBorder, lineWidth: 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .disabled(store.isImportingToJianying)
                        .help("选择保存文件夹并硬件编码另存粗剪 MP4 + 对齐 SRT (⇧⌘E)")

                        Button {
                            store.importDirectlyToJianying()
                        } label: {
                            HStack(spacing: 5) {
                                if store.isImportingToJianying {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.up.forward.app.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                }
                                Text(store.isImportingToJianying ? "正在导入…" : "一键导入剪映")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(palette.onAccent)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 6.5)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(store.isImportingToJianying ? palette.inkMuted : palette.accentFill)
                            )
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .disabled(store.isImportingToJianying)
                        .help("0 秒免重编码生成剪映无损草稿并直达多轨时间轴 (⌘E)")
                    }
                }
            }
            .padding(.leading, 80)
            .padding(.trailing, 18)
        }
        .frame(height: 50)
        .overlay(alignment: .bottom) {
            if store.metadata != nil {
                Rectangle().fill(palette.hairline).frame(height: 1)
            }
        }
    }

    private var appearanceMenuButton: some View {
        Menu {
            ForEach(ThemeAppearanceMode.allCases) { mode in
                Button {
                    store.appearanceMode = mode
                } label: {
                    if store.appearanceMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Label(mode.label, systemImage: mode.iconName)
                    }
                }
            }
        } label: {
            Image(systemName: store.appearanceMode.iconName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(palette.inkSecondary)
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("切换外观模式，当前：\(store.appearanceMode.label)")
        .help("切换亚麻浅色 / 焦炭深色外观")
    }

    // MARK: - 2. 模型缺失引导 + 下载进度条 + 自动保存警告 + 人话错误提示栏

    @ViewBuilder
    private var modelAndErrorGuidanceStack: some View {
        switch store.modelState {
        case .needsDownload:
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(palette.accent)

                Text("\(store.selectedEngine.toolbarShortName) · 未下载（\(store.selectedEngine.approxDownloadSizeDescription)）")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.inkPrimary)

                Spacer()

                Button("下载") {
                    store.startModelDownload()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(palette.surfaceElevated)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.hairline).frame(height: 1)
            }

        case .downloading(let progress, let statusText):
            HStack(spacing: 14) {
                ProgressView()
                    .controlSize(.small)

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(statusText)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.inkPrimary)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundStyle(palette.accentText)
                    }
                    ProgressView(value: progress)
                        .tint(palette.accent)
                }

                Button("取消") {
                    store.cancelModelDownload()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(palette.surfaceElevated)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.hairline).frame(height: 1)
            }

        default:
            EmptyView()
        }

        if let saveWarn = store.autoSaveErrorMessage {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                Text(saveWarn)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
                    .lineLimit(2)
                Spacer()
                Button("更改保存目录…") {
                    _ = store.promptChooseProjectsRootDirectory()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                Button {
                    store.autoSaveErrorMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(palette.inkSecondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭自动保存提示")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 7)
            .background(palette.accentSoft)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.accentBorder).frame(height: 1)
            }
        }

        if let err = store.activeError {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(palette.accent)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(err.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.inkPrimary)
                        Text(err.message)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.inkSecondary)
                    }

                    Spacer()

                    if let actionTitle = err.actionKind.buttonTitle {
                        Button(actionTitle) {
                            store.performRecoveryAction(err.actionKind)
                        }
                        .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                    }

                    if err.technicalDetail != nil {
                        Button(store.showTechnicalErrorDetail ? "收起详情" : "技术详情") {
                            store.showTechnicalErrorDetail.toggle()
                        }
                        .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                    }

                    Button {
                        store.clearError()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(palette.inkSecondary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭错误提示")
                }

                if store.showTechnicalErrorDetail, let detail = err.technicalDetail {
                    Text(detail)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.inkSecondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(palette.accentSoft)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.accentBorder).frame(height: 1)
            }
        }
    }

    // MARK: - 3. 首页（无记录时纯净单中心双态插画；有记录时自动切换紧凑顶部 + 最近工程列表）

    private var emptyDropZoneCanvas: some View {
        let showActiveArtwork = isDropHovered || isDropTargeted || store.isProcessingMedia
        let hasRecentProjects = !store.recentProjects.isEmpty

        return GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    if !hasRecentProjects {
                        Spacer(minLength: 24)
                    }

                    VStack(spacing: 14) {
                        Button {
                            if !store.isProcessingMedia {
                                store.promptOpenMediaPanel()
                            }
                        } label: {
                            PaperFlipDropCard(
                                flipProgress: showActiveArtwork ? 1.0 : 0.0,
                                idleImage: HomeArtworkCache.dropIdle(isDark: palette.isDark),
                                activeImage: HomeArtworkCache.dropActive(isDark: palette.isDark),
                                idleSize: CGSize(
                                    width: hasRecentProjects ? 176 : 276,
                                    height: hasRecentProjects ? 138 : 216
                                ),
                                activeSize: CGSize(
                                    width: hasRecentProjects ? 158 : 246,
                                    height: hasRecentProjects ? 138 : 216
                                ),
                                palette: palette,
                                reduceMotion: reduceMotion
                            )
                            .animation(
                                reduceMotion
                                    ? .easeInOut(duration: 0.18)
                                    : .spring(response: 0.56, dampingFraction: 0.78, blendDuration: 0.15),
                                value: showActiveArtwork
                            )
                            .frame(
                                maxWidth: hasRecentProjects ? 320 : 380,
                                minHeight: hasRecentProjects ? 156 : 244
                            )
                            .contentShape(Rectangle())
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .stroke(
                                        isDropTargeted ? palette.accentBorder : Color.clear,
                                        lineWidth: 1.5
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isProcessingMedia)
                        .onHover { hovering in
                            isDropHovered = hovering
                            if hovering {
                                NSCursor.pointingHand.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .onDisappear {
                            if isDropHovered {
                                isDropHovered = false
                                NSCursor.pop()
                            }
                        }
                        .accessibilityLabel("导入视频或音频素材")

                        if store.isProcessingMedia {
                            VStack(spacing: 10) {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(store.processingStatusText)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(palette.inkPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                ProgressView(value: store.processingProgress)
                                    .tint(palette.accent)
                                    .frame(width: 240)

                                Button("取消") {
                                    store.cancelMediaImport()
                                }
                                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                            }
                        }
                    }
                    .frame(maxWidth: 680)
                    .padding(.top, hasRecentProjects ? 24 : 0)
                    .padding(.bottom, hasRecentProjects ? 24 : 44)

                    if hasRecentProjects {
                        recentProjectsSection
                            .frame(maxWidth: 680)
                    } else {
                        Spacer(minLength: 24)
                    }
                }
                .padding(.horizontal, 36)
                .padding(.bottom, hasRecentProjects ? 36 : 0)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var recentProjectsSection: some View {
        if store.recentProjects.isEmpty {
            emptyRecentProjectsState
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("最近粗剪工程")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)

                    Spacer()

                    Button {
                        _ = store.promptChooseProjectsRootDirectory()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "externaldrive")
                                .font(.system(size: 11))
                            Text(store.resolvedProjectsRootDirectory.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(palette.inkMuted)
                    }
                    .buttonStyle(.plain)
                    .help("点击可更改工程快照自动保存目录")
                }

                VStack(spacing: 7) {
                    ForEach(store.recentProjects.prefix(10)) { item in
                        recentProjectRow(item)
                    }
                }
                .disabled(store.isProcessingMedia)
                .opacity(store.isProcessingMedia ? 0.55 : 1.0)
            }
        }
    }

    /// 无工程记录时的空状态（缩小为次级脚注比例，绝不与上方导入主角抢重心）
    private var emptyRecentProjectsState: some View {
        VStack(spacing: 9) {
            if let customImage = HomeArtworkCache.emptyRecent(isDark: palette.isDark) {
                Image(nsImage: customImage)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFit()
                    .frame(maxWidth: 142, maxHeight: 102)
                    .opacity(0.82)
                    .accessibilityHidden(true)
            } else {
                fallbackPaperCutEmptyArtwork
                    .scaleEffect(0.82)
                    .opacity(0.82)
                    .accessibilityHidden(true)
            }

            Text("暂无最近粗剪记录")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.inkMuted)
        }
        .frame(maxWidth: .infinity)
    }

    private var fallbackPaperCutEmptyArtwork: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(palette.surfaceElevated.opacity(0.75))
                .frame(width: 82, height: 60)
                .rotationEffect(.degrees(-5))
                .offset(x: -5, y: 2)

            RoundedRectangle(cornerRadius: 7)
                .fill(palette.surfaceCard)
                .frame(width: 84, height: 62)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(palette.inkMuted.opacity(0.35), lineWidth: 1.2)
                )
                .overlay {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 4) {
                            Capsule()
                                .fill(palette.accent.opacity(0.85))
                                .frame(width: 14, height: 2.5)
                            Capsule()
                                .fill(palette.inkMuted.opacity(0.26))
                                .frame(width: 34, height: 2.5)
                        }
                        Capsule()
                            .fill(palette.inkMuted.opacity(0.22))
                            .frame(width: 54, height: 2.5)
                        HStack(spacing: 3) {
                            ForEach(0..<8, id: \.self) { idx in
                                Capsule()
                                    .fill(idx == 2 ? palette.accent.opacity(0.55) : palette.inkMuted.opacity(0.24))
                                    .frame(width: 4, height: idx % 2 == 0 ? 4 : 7)
                            }
                        }
                    }
                }

            ZStack {
                Circle()
                    .fill(palette.canvasBg)
                    .frame(width: 24, height: 24)
                Circle()
                    .stroke(palette.accentBorder, lineWidth: 1)
                    .frame(width: 24, height: 24)
                Image(systemName: "scissors")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
            }
            .offset(x: 38, y: 24)
        }
        .frame(width: 120, height: 84)
    }

    private func recentProjectRow(_ item: SavedProjectSummary) -> some View {
        let isAvailable = store.recentProjectMediaAvailable[item.id] ?? true

        return HStack(spacing: 12) {
            Image(systemName: isAvailable ? "film.stack" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isAvailable ? palette.accent : palette.accentText)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(item.mediaDisplayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(item.engineKind.toolbarShortName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.inkSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.surfaceElevated, in: Capsule())

                    if !isAvailable {
                        Text("原片离线")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(palette.accentSoft, in: Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text("\(TimecodeFormatter.mmss(item.originalDuration)) → \(TimecodeFormatter.mmss(item.roughCutDuration))")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.inkSecondary)
                    if item.savedPercentage > 0 {
                        Text("(-\(item.savedPercentage)%)")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.accentText)
                    }
                    if item.retakeCutCount > 0 || item.fillerCutCount > 0 {
                        Text("· NG \(item.retakeCutCount) / 口癖 \(item.fillerCutCount)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                    }
                }
            }

            Spacer()

            Button(isAvailable ? "继续粗剪" : "重新定位…") {
                store.openRecentProject(item)
            }
            .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: !isAvailable))

            Button {
                projectPendingDelete = item
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.inkMuted)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EditorialIconButtonStyle(palette: palette))
            .accessibilityLabel("移除「\(item.mediaDisplayName)」的最近记录")
            .help("从最近列表中移除该快照")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture {
            store.openRecentProject(item)
        }
    }

    // MARK: - 4. A + C 融合工作台（上双栏 + 下可折叠通栏波形轴）

    private var activeEditorWorkspace: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let leftWidth = floor(geo.size.width * 0.59)
                let rightWidth = max(320, geo.size.width - leftWidth - 1)

                HStack(spacing: 0) {
                    TranscriptEditorPane(store: store, palette: palette)
                        .frame(width: leftWidth)

                    Rectangle()
                        .fill(palette.hairline)
                        .frame(width: 1)

                    MonitorAndExportPane(store: store, palette: palette)
                        .frame(width: rightWidth)
                }
            }

            if store.isWaveformDrawerExpanded {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 1)

                WaveformTimelineView(store: store, palette: palette)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: - 文件拖入解析

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL?
            if let data = item as? Data {
                resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                resolvedURL = url
            } else {
                resolvedURL = nil
            }
            if let fileURL = resolvedURL {
                Task { @MainActor in
                    store.importMedia(from: fileURL)
                }
            }
        }
        return true
    }
}
