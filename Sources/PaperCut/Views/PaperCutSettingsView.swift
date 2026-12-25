import AppKit
import PaperCutCore
import SwiftUI

/// 独立 macOS 偏好设置窗口（⌘,）：统一收拢语音模型、外置目录、剪映草稿库与口癖词库等低频配置
public struct PaperCutSettingsView: View {
    @Bindable var store: EditorStore
    private let onBringMainWindowFront: (() -> Void)?
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var fillerWordsDraft: String = ""
    @State private var fillerSavedHint: Bool = false
    @State private var fillerHintTask: Task<Void, Never>?

    public init(store: EditorStore, onBringMainWindowFront: (() -> Void)? = nil) {
        self.store = store
        self.onBringMainWindowFront = onBringMainWindowFront
    }

    private var palette: PaperCutPalette {
        PaperCutPalette.resolve(mode: store.appearanceMode, systemScheme: systemColorScheme)
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                speechEngineSection
                storageAndJianyingSection
                fillerVocabularySection
            }
            .padding(22)
        }
        .frame(width: 600, height: 500)
        .background(palette.surfaceCard)
        .preferredColorScheme(store.appearanceMode.preferredColorScheme)
        .task {
            fillerWordsDraft = store.autoCleanSettings.fillerWords.joined(separator: "，")
            await store.refreshModelStatus()
        }
        .onChange(of: store.autoCleanSettings.fillerWords) { _, newWords in
            let joined = newWords.joined(separator: "，")
            if joined != fillerWordsDraft {
                fillerWordsDraft = joined
            }
        }
        .onDisappear {
            fillerHintTask?.cancel()
            fillerHintTask = nil
        }
    }

    // MARK: - 1. 本地离线语音模型

    private var speechEngineSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地离线语音模型")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(palette.inkSecondary)

                Spacer()

                if store.metadata != nil {
                    if store.isProcessingMedia {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在转写 \(Int((store.processingProgress * 100).rounded()))%")
                                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(palette.accentText)
                        }
                    } else {
                        Button {
                            store.retranscribeCurrentMedia()
                            onBringMainWindowFront?()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("用当前模型重转写 (⇧⌘R)")
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isExporting)
                    }
                }
            }

            HStack(spacing: 9) {
                ForEach(SpeechEngineKind.allCases) { kind in
                    engineCard(kind)
                }
            }

            if case .downloading(let progress, let statusText) = store.modelState {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(statusText)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.inkPrimary)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(palette.accentText)
                        Button("取消") {
                            store.cancelModelDownload()
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.inkSecondary)
                        .buttonStyle(.plain)
                    }
                    ProgressView(value: progress)
                        .tint(palette.accent)
                }
                .padding(10)
                .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 8))
            } else if case .needsDownload = store.modelState {
                HStack {
                    Text("「\(store.selectedEngine.toolbarShortName)」尚未下载（\(store.selectedEngine.approxDownloadSizeDescription)）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.inkSecondary)
                    Spacer()
                    Button("选择目录并下载…") {
                        store.startModelDownload()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                }
                .padding(10)
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func engineCard(_ kind: SpeechEngineKind) -> some View {
        let isSelected = (store.selectedEngine == kind)
        let isReady = store.engineReadiness[kind] ?? !kind.requiresExternalStorage

        return Button {
            store.selectSpeechEngine(kind)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(kind.toolbarShortName)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(palette.accentText)
                    }
                }

                Text(engineSubtitle(kind))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Circle()
                        .fill(isReady ? palette.success : palette.accentText)
                        .frame(width: 5.5, height: 5.5)
                    Text(kind.requiresExternalStorage ? (isReady ? "已就绪 (外置盘)" : "需授权下载") : "系统内置")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isReady ? palette.success : palette.accentText)
                }
                .padding(.top, 2)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(isSelected ? palette.accentSoft : palette.canvasBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isSelected ? palette.accent : palette.controlBorder, lineWidth: isSelected ? 1.3 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind.toolbarShortName)，\(engineSubtitle(kind))，\(isReady ? "已就绪" : "需授权下载")")
    }

    private func engineSubtitle(_ kind: SpeechEngineKind) -> String {
        switch kind {
        case .senseVoice: return "推荐主力 · 极速中文口播"
        case .whisperTurbo: return "中英混杂 / 术语更准"
        case .appleNative: return "零外置体积 · 系统兜底"
        }
    }

    // MARK: - 2. 存储目录与剪映连接

    private var storageAndJianyingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("存储目录与剪映连接（零占用主硬盘）")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(palette.inkSecondary)

            VStack(spacing: 8) {
                pathRow(
                    title: "外置离线模型目录",
                    statusBadge: nil,
                    path: store.resolvedExternalModelsDirectory?.path ?? "未授权（点击指定外置目录）",
                    buttonTitle: "更改…"
                ) {
                    _ = store.promptChooseExternalModelsDirectory()
                }

                pathRow(
                    title: "工程自动保存库",
                    statusBadge: nil,
                    path: store.resolvedProjectsRootDirectory.path,
                    buttonTitle: "更改…"
                ) {
                    _ = store.promptChooseProjectsRootDirectory()
                }

                pathRow(
                    title: "剪映专业版草稿库",
                    statusBadge: store.resolvedJianyingDraftRoot != nil ? "已连接" : "未检测到",
                    statusConnected: store.resolvedJianyingDraftRoot != nil,
                    path: store.resolvedJianyingDraftRoot?.path ?? "点击手动选择 com.lveditor.draft 目录",
                    buttonTitle: "更换…"
                ) {
                    _ = store.promptChooseJianyingDraftRoot()
                }
            }
        }
    }

    private func pathRow(
        title: String,
        statusBadge: String?,
        statusConnected: Bool = true,
        path: String,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)
                    if let badge = statusBadge {
                        Text("· \(badge)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(statusConnected ? palette.success : palette.accentText)
                    }
                }
                Text(path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.inkMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button(buttonTitle, action: action)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.controlBorder, lineWidth: 0.8))
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 3. 自定义口癖词库

    private var fillerVocabularySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("自定义口癖自动标删词库（逗号分隔）")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(palette.inkSecondary)

                Spacer()

                if fillerSavedHint {
                    Text("已生效")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.success)
                }

                Button("恢复默认") {
                    fillerWordsDraft = AutoCleanSettings.defaultFillerWords.joined(separator: "，")
                    applyFillerDraft()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.inkSecondary)
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                TextField("呃，啊，嗯，那个，就是说", text: $fillerWordsDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.inkPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(palette.controlBorder, lineWidth: 1))
                    .onSubmit {
                        applyFillerDraft()
                    }

                Button("应用") {
                    applyFillerDraft()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
            }
        }
    }

    private func applyFillerDraft() {
        store.updateCustomFillerWords(from: fillerWordsDraft)
        fillerSavedHint = true
        fillerHintTask?.cancel()
        fillerHintTask = Task {
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            fillerSavedHint = false
        }
    }
}
