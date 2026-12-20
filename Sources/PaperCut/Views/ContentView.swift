import AppKit
import PaperCutCore
import SwiftUI
import UniformTypeIdentifiers

/// 根视图：统一专业顶栏（含三档离线语音模型切换器）+ 错误恢复栏 + A+C 融合工作区
public struct ContentView: View {
    @Bindable var store: EditorStore
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var isDropTargeted: Bool = false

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
        .preferredColorScheme(store.appearanceMode.preferredColorScheme)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }
        .task {
            await store.refreshModelStatus()
        }
    }

    // MARK: - 1. 顶部统一工具栏

    private var unifiedEditorialHeader: some View {
        HStack(spacing: 9) {
            HStack(spacing: 8) {
                Button {
                    if store.metadata != nil {
                        store.closeCurrentProjectToHome()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "scissors")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(palette.accent)
                        Text("PaperCut · 纸剪")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(palette.inkPrimary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(store.metadata == nil ? "PaperCut · 纸剪" : "返回最近粗剪工程列表 (⌥⌘W)")

                if let meta = store.metadata {
                    Text("/")
                        .foregroundStyle(palette.inkMuted)
                        .fixedSize()
                    Text(meta.url.lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 50, maxWidth: 200, alignment: .leading)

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
                                .foregroundStyle(palette.accent)
                        }
                    }
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.surfaceElevated, in: Capsule())
                }
            }

            Spacer(minLength: 6)

            engineSelectorMenuPill
                .fixedSize()

            if store.canRetranscribeWithSelectedEngine && !store.words.isEmpty {
                Button {
                    store.retranscribeCurrentMedia()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("重转写")
                            .lineLimit(1)
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("用新切换的「\(store.selectedEngine.toolbarShortName)」重新转写当前素材（支持 ⌘Z 撤回）")
            }

            Button {
                store.promptOpenMediaPanel()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.down")
                    Text(store.metadata == nil ? "导入素材" : "换片")
                        .lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("导入本地视频或音频素材 (⌘O)")

            if store.metadata != nil {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        store.isWaveformDrawerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform.path.ecg")
                        Text("波形轴")
                            .lineLimit(1)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(store.isWaveformDrawerExpanded ? palette.accent : palette.inkPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        store.isWaveformDrawerExpanded ? palette.accentSoft : palette.surfaceElevated,
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("展开或收起底部波形时间轴 (W)")
            }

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
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
                    .frame(width: 30, height: 28)
                    .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 7))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("切换亚麻浅色 / 焦炭深色外观")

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
                .foregroundStyle(store.isExporting ? palette.accent : palette.inkPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    store.isExporting ? palette.accentSoft : palette.surfaceElevated,
                    in: RoundedRectangle(cornerRadius: 7)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(store.metadata == nil || store.isImportingToJianying)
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
                .foregroundStyle(Color(hex: 0xFAF7F1))
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill((store.metadata == nil || store.isImportingToJianying) ? palette.inkMuted : palette.accent)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(store.metadata == nil || store.isImportingToJianying)
            .help("0 秒免重编码生成剪映无损草稿并直达多轨时间轴 (⌘E)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.canvasBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    // MARK: - 顶栏三档语音模型选择器胶囊

    @ViewBuilder
    private var engineSelectorMenuPill: some View {
        switch store.modelState {
        case .downloading(let progress, _):
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("\(store.selectedEngine.toolbarShortName) \(Int((progress * 100).rounded()))%")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(palette.accentSoft, in: Capsule())

        default:
            Menu {
                Section("选择本地离线转写模型") {
                    ForEach(SpeechEngineKind.allCases) { kind in
                        let installed = !kind.requiresExternalStorage || ExternalModelManager.isEngineReady(kind)
                        let statusSuffix = kind.requiresExternalStorage ? (installed ? " · 已就绪" : " · 需授权下载") : " · 系统内置"
                        Button {
                            store.selectSpeechEngine(kind)
                        } label: {
                            if store.selectedEngine == kind {
                                Label("\(kind.menuDisplayName)\(statusSuffix)", systemImage: "checkmark")
                            } else {
                                Text("\(kind.menuDisplayName)\(statusSuffix)")
                            }
                        }
                    }
                }

                if store.metadata != nil && !store.isProcessingMedia {
                    Divider()
                    Button("用「\(store.selectedEngine.toolbarShortName)」重新转写当前素材 (⇧⌘R)") {
                        store.retranscribeCurrentMedia()
                    }
                }

                Divider()

                if case .needsDownload = store.modelState {
                    Button("立即选择目录并下载「\(store.selectedEngine.toolbarShortName)」…") {
                        store.startModelDownload()
                    }
                }

                Button("外置模型目录：\(store.resolvedExternalModelsDirectory?.path ?? "未授权（点击指定）")") {
                    _ = store.promptChooseExternalModelsDirectory()
                }
            } label: {
                HStack(spacing: 5) {
                    switch store.modelState {
                    case .ready:
                        Circle()
                            .fill(Color(hex: 0x3D7A47))
                            .frame(width: 6.5, height: 6.5)
                    case .checking:
                        ProgressView().controlSize(.mini)
                    case .needsDownload, .unavailable:
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.accent)
                    case .downloading:
                        EmptyView()
                    }

                    Text(store.selectedEngine.toolbarShortName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(store.modelState.isReady ? palette.inkPrimary : palette.accent)
                        .lineLimit(1)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(palette.inkMuted)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    store.modelState.isReady ? palette.surfaceElevated : palette.accentSoft,
                    in: Capsule()
                )
            }
            .menuStyle(.borderlessButton)
            .help("当前语音引擎：\(store.selectedEngine.menuDisplayName)（点击可切换 SenseVoice / Whisper Turbo / macOS 原生）")
        }
    }

    // MARK: - 2. 模型缺失引导 + 下载进度条 + 人话错误提示栏

    @ViewBuilder
    private var modelAndErrorGuidanceStack: some View {
        switch store.modelState {
        case .needsDownload:
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(palette.accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text("「\(store.selectedEngine.toolbarShortName)」尚未下载到本地")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)
                    Text("\(store.selectedEngine.approxDownloadSizeDescription)，下载前将由你选择保存目录（推荐外置硬盘）。")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkSecondary)
                }

                Spacer()

                Button(store.selectedEngine.requiresExternalStorage ? "选择目录并下载…" : "下载系统离线语音包") {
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
                            .foregroundStyle(palette.accent)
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

    // MARK: - 3. 专业创作者首页（纯拖入/选片入口 + 最近粗剪工程列表，零测试片按钮）

    private var emptyDropZoneCanvas: some View {
        ScrollView {
            VStack(spacing: 26) {
                // 拖入与选片主卡片
                VStack(spacing: 18) {
                    ZStack {
                        Circle()
                            .fill(palette.surfaceElevated)
                            .frame(width: 60, height: 60)
                        Image(systemName: "doc.text.below.ecg")
                            .font(.system(size: 25, weight: .medium))
                            .foregroundStyle(palette.accent)
                    }

                    Text("拖入口播视频或音频开始粗剪")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(palette.inkPrimary)

                    if store.isProcessingMedia {
                        VStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.regular)
                            Text(store.processingStatusText)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.inkPrimary)
                        }
                        .padding(.top, 4)
                    } else {
                        Button {
                            store.promptOpenMediaPanel()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.rectangle.on.folder.fill")
                                Text("选择视频 / 音频 (⌘O)")
                            }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xFAF7F1))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: 680)
                .padding(.horizontal, 40)
                .padding(.vertical, 42)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(palette.surfaceCard)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            isDropTargeted ? palette.accent : palette.hairline,
                            style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [7, 5])
                        )
                )

                // 最近粗剪工程列表（自动保存秒恢复）
                recentProjectsSection
                    .frame(maxWidth: 680)
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 40)
            .frame(maxWidth: .infinity)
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
                            Text("自动保存库：\(store.resolvedProjectsRootDirectory.path)")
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
            }
        }
    }

    /// 无工程记录时的空状态：自动按深浅主题加载 EmptyRecentProjects.png / EmptyRecentProjectsDark.png
    private var emptyRecentProjectsState: some View {
        VStack(spacing: 14) {
            if let customImage = loadCustomEmptyStateIllustration(isDark: palette.isDark) {
                Image(nsImage: customImage)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .scaledToFit()
                    .frame(maxWidth: 236, maxHeight: 172)
            } else {
                fallbackPaperCutEmptyArtwork
            }

            Text("暂无最近粗剪记录")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.inkMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private func loadCustomEmptyStateIllustration(isDark: Bool) -> NSImage? {
        let candidateNames = isDark
            ? ["EmptyRecentProjectsDark", "EmptyRecentProjects", "EmptyState"]
            : ["EmptyRecentProjects", "EmptyState", "empty_recent_projects"]
        let candidateExts = ["png", "webp", "jpg", "jpeg"]
        for name in candidateNames {
            for ext in candidateExts {
                if let bundleURL = Bundle.main.url(forResource: name, withExtension: ext),
                   let img = NSImage(contentsOf: bundleURL) {
                    return img
                }
            }
        }
        return nil
    }

    /// 02 号亚麻/焦炭/红枫橘配色的极简「空白手稿 + 静音虚线 + 剪刀裁切角标」矢量兜底图案
    private var fallbackPaperCutEmptyArtwork: some View {
        ZStack {
            // 底层微倾副稿纸
            RoundedRectangle(cornerRadius: 7)
                .fill(palette.surfaceElevated.opacity(0.75))
                .frame(width: 82, height: 60)
                .rotationEffect(.degrees(-5))
                .offset(x: -5, y: 2)

            // 主空白手稿纸页
            RoundedRectangle(cornerRadius: 7)
                .fill(palette.surfaceCard)
                .frame(width: 84, height: 62)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(palette.inkMuted.opacity(0.35), lineWidth: 1.2)
                )
                .overlay {
                    VStack(alignment: .leading, spacing: 7) {
                        // 顶部红枫橘裁切短标
                        HStack(spacing: 4) {
                            Capsule()
                                .fill(palette.accent.opacity(0.85))
                                .frame(width: 14, height: 2.5)
                            Capsule()
                                .fill(palette.inkMuted.opacity(0.26))
                                .frame(width: 34, height: 2.5)
                        }
                        // 待转写空白段落线
                        Capsule()
                            .fill(palette.inkMuted.opacity(0.22))
                            .frame(width: 54, height: 2.5)
                        // 底部静默虚线音轨
                        HStack(spacing: 3) {
                            ForEach(0..<8, id: \.self) { idx in
                                Capsule()
                                    .fill(idx == 2 ? palette.accent.opacity(0.55) : palette.inkMuted.opacity(0.24))
                                    .frame(width: 4, height: idx % 2 == 0 ? 4 : 7)
                            }
                        }
                    }
                }

            // 右下角小红枫橘剪刀徽章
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
        HStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.accent)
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
                }

                HStack(spacing: 6) {
                    Text("\(TimecodeFormatter.mmss(item.originalDuration)) → \(TimecodeFormatter.mmss(item.roughCutDuration))")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.inkSecondary)
                    if item.savedPercentage > 0 {
                        Text("(-\(item.savedPercentage)%)")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.accent)
                    }
                    if item.retakeCutCount > 0 || item.fillerCutCount > 0 {
                        Text("· NG \(item.retakeCutCount) / 口癖 \(item.fillerCutCount)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                    }
                }
            }

            Spacer()

            Button("继续粗剪") {
                store.openRecentProject(item)
            }
            .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))

            Button {
                store.removeRecentProject(item)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.inkMuted)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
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
                    .transition(.move(edge: .bottom).combined(with: .opacity))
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
