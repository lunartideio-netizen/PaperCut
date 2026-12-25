import AppKit
import PaperCutCore
import SwiftUI

/// 非可观察坐标缓存盒：彻底消除 @State wordFrames 在滚动/布局时引发的 SwiftUI 重绘风暴
@MainActor
private final class WordFrameCache {
    var frames: [UUID: CGRect] = [:]
}

/// 方案 A 左侧 59%：专业手稿逐字稿编辑区（LazyVStack 长稿虚拟化、零抖动高亮、跨主题可读气泡、窄窗自适应工具条）
public struct TranscriptEditorPane: View {
    @Bindable var store: EditorStore
    let palette: PaperCutPalette

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frameCache = WordFrameCache()
    @State private var isDraggingSelection: Bool = false
    @State private var isSilencePopoverPresented: Bool = false
    @State private var isSubtitlePopoverPresented: Bool = false
    @FocusState private var isFindFieldFocused: Bool
    @FocusState private var isEditWordFieldFocused: Bool

    nonisolated private static let manuscriptSpaceName = "PaperCutManuscriptSpace"

    public init(store: EditorStore, palette: PaperCutPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        VStack(spacing: 0) {
            unifiedManuscriptBar

            if store.isFindReplaceVisible {
                findAndReplaceBar
            }

            ZStack(alignment: .bottom) {
                manuscriptScrollArea

                if !store.selectedWordIDs.isEmpty {
                    floatingSelectionActionBar
                        .padding(.horizontal, 16)
                        .padding(.bottom, 18)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: store.selectedWordIDs.isEmpty)
        }
        .background(palette.canvasBg)
        .onChange(of: store.isFindReplaceVisible) { _, visible in
            if visible {
                isFindFieldFocused = true
            }
        }
        .onChange(of: store.editingWordID) { _, newID in
            if newID != nil {
                Task { @MainActor in
                    isEditWordFieldFocused = true
                }
            }
        }
    }

    // MARK: - 1. 左侧唯一 1 行精简工具条（窄窗自动隐藏尾部冗余统计，杜绝 980px 横向溢出）

    private var unifiedManuscriptBar: some View {
        ViewThatFits(in: .horizontal) {
            manuscriptBarRow(showTrailingStats: true, compactLabels: false)
            manuscriptBarRow(showTrailingStats: false, compactLabels: false)
            manuscriptBarRow(showTrailingStats: false, compactLabels: true)
        }
        .padding(.horizontal, 16)
        .frame(height: 42)
        .background(palette.canvasBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    private func manuscriptBarRow(showTrailingStats: Bool, compactLabels: Bool) -> some View {
        HStack(spacing: 7) {
            // 三连清洗 1：切气口 + 节奏预设气泡
            HStack(spacing: 0) {
                Button {
                    store.setAllSilencesCut(!store.silenceSettings.autoCutSilences)
                } label: {
                    Image(systemName: store.silenceSettings.autoCutSilences ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.leading, 8)
                        .padding(.trailing, 4)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.silenceSettings.autoCutSilences ? "关闭自动切气口" : "开启自动切气口")
                .help("一键开关自动切气口")

                Button {
                    isSilencePopoverPresented.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text(
                            store.silenceSettings.autoCutSilences
                                ? (compactLabels ? "气口·\(store.currentSilencePresetLabel)" : "切气口 · \(store.currentSilencePresetLabel)")
                                : "切气口"
                        )
                        .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .opacity(0.75)
                    }
                    .padding(.trailing, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("切换紧凑 / 标准 / 宽松气口预设或微调声学参数")
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(store.silenceSettings.autoCutSilences ? palette.accentText : palette.inkSecondary)
            .background(
                store.silenceSettings.autoCutSilences ? palette.accentSoft : palette.surfaceElevated,
                in: Capsule()
            )
            .fixedSize()
            .popover(isPresented: $isSilencePopoverPresented, arrowEdge: .bottom) {
                silenceTuningPopoverContent
            }

            if !store.words.isEmpty {
                // 三连清洗 2：切 NG
                Button {
                    store.setAutoCutRetakes(!store.autoCleanSettings.autoCutRetakes)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.autoCleanSettings.autoCutRetakes ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(compactLabels ? "NG(\(store.totalRetakeTagCount))" : "切 NG (\(store.totalRetakeTagCount))")
                            .lineLimit(1)
                    }
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(store.autoCleanSettings.autoCutRetakes ? palette.accentText : palette.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        store.autoCleanSettings.autoCutRetakes ? palette.accentSoft : palette.surfaceElevated,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("一键开关自动识别到的 NG 重说句切除（不影响手动删词）")

                // 三连清洗 3：切口癖
                Button {
                    store.setAutoCutFillers(!store.autoCleanSettings.autoCutFillers)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.autoCleanSettings.autoCutFillers ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(compactLabels ? "口癖(\(store.totalFillerTagCount))" : "切口癖 (\(store.totalFillerTagCount))")
                            .lineLimit(1)
                    }
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(store.autoCleanSettings.autoCutFillers ? palette.accentText : palette.inkSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        store.autoCleanSettings.autoCutFillers ? palette.accentSoft : palette.surfaceElevated,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("一键开关口癖语气词自动切除（可在 ⌘, 偏好设置自定义词库）")

                if !store.autoCutReviewRanges.isEmpty {
                    HStack(spacing: 2) {
                        Button {
                            store.jumpToAutoCutReview(step: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("上一处自动标删切点")
                        .help("跳到上一处自动标删切点试听")

                        Text("\(compactLabels ? "" : "核对 ")\(min(store.reviewJumpCursor + 1, store.autoCutReviewRanges.count))/\(store.autoCutReviewRanges.count)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.inkSecondary)

                        Button {
                            store.jumpToAutoCutReview(step: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .bold))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一处自动标删切点")
                        .help("跳到下一处自动标删切点试听")
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.surfaceElevated, in: Capsule())
                    .fixedSize()
                }
            }

            Spacer(minLength: 4)

            // 字幕排版收拢气泡
            Button {
                isSubtitlePopoverPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text(compactLabels ? "字幕·\(store.subtitleSettings.maxCharsPerLine)字" : "字幕排版 · \(store.subtitleSettings.maxCharsPerLine)字")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.inkMuted)
                }
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(palette.inkPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.controlBorder, lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $isSubtitlePopoverPresented, arrowEdge: .bottom) {
                subtitleLayoutPopoverContent
            }
            .help("调整字幕标点策略、每行字数上限与播放自动滚屏")

            if showTrailingStats && (store.deletedWordCount > 0 || store.activeCutSilenceCount > 0) {
                Text("切 \(store.activeCutSilenceCount) 气口 · 删 \(store.deletedWordCount) 词")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.inkMuted)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var silenceTuningPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("口播切气口节奏")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(palette.inkPrimary)
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { store.silenceSettings.autoCutSilences },
                        set: { store.setAllSilencesCut($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(palette.accent)
            }

            HStack(spacing: 6) {
                ForEach(SilenceRhythmPreset.allCases) { preset in
                    let isActive = store.silenceSettings.autoCutSilences && store.activeSilencePreset == preset
                    Button {
                        store.applySilencePreset(preset)
                    } label: {
                        VStack(spacing: 2) {
                            Text(preset.shortLabel)
                                .font(.system(size: 12, weight: .semibold))
                            Text(String(format: "%.2fs", preset.minDuration))
                                .font(.system(size: 10).monospacedDigit())
                                .opacity(0.85)
                        }
                        .foregroundStyle(isActive ? palette.onAccent : palette.inkPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isActive ? palette.accentFill : palette.surfaceElevated)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(preset.detailLabel)
                }
            }

            Divider()

            VStack(spacing: 9) {
                popoverSliderRow(
                    title: "静音阈值",
                    valueText: "\(Int(store.silenceSettings.thresholdDB))dB",
                    value: Binding(
                        get: { store.silenceSettings.thresholdDB },
                        set: { store.updateSilenceThreshold($0) }
                    ),
                    range: -48 ... -20
                )

                popoverSliderRow(
                    title: "最短停顿",
                    valueText: String(format: "%.2fs", store.silenceSettings.minDuration),
                    value: Binding(
                        get: { store.silenceSettings.minDuration },
                        set: { store.updateSilenceMinDuration($0) }
                    ),
                    range: 0.20 ... 1.50
                )

                popoverSliderRow(
                    title: "保留缓冲",
                    valueText: "\(Int(store.silenceSettings.paddingMs))ms",
                    value: Binding(
                        get: { store.silenceSettings.paddingMs },
                        set: { store.updateSilencePadding($0) }
                    ),
                    range: 0 ... 220
                )
            }
        }
        .padding(14)
        .frame(width: 280)
        .background(palette.surfaceCard)
        .preferredColorScheme(store.appearanceMode.preferredColorScheme)
    }

    private func popoverSliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.inkSecondary)
                .frame(width: 52, alignment: .leading)
            Slider(value: value, in: range) { editing in
                store.handleSliderEditingChanged(editing)
            }
            .tint(palette.accent)
            .controlSize(.small)
            Text(valueText)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(palette.inkPrimary)
                .frame(width: 42, alignment: .trailing)
        }
    }

    private var subtitleLayoutPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("字幕排版与跟随")
                .font(.system(size: 12.5, weight: .bold))
                .foregroundStyle(palette.inkPrimary)

            VStack(alignment: .leading, spacing: 5) {
                Text("标点清洗策略")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.inkSecondary)
                Picker("", selection: $store.subtitleSettings.punctuationPolicy) {
                    ForEach(PunctuationPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("单行上限字数")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.inkPrimary)
                    if let meta = store.metadata {
                        Text(meta.hasVideoTrack ? (meta.isVertical ? "当前画幅 9:16 竖屏" : "当前画幅 16:9 横屏") : "当前素材为纯音频")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.inkMuted)
                    }
                }
                Spacer()
                Text("\(store.subtitleSettings.maxCharsPerLine) 字")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.inkPrimary)
                Stepper("", value: $store.subtitleSettings.maxCharsPerLine, in: 6...32)
                    .labelsHidden()
                    .controlSize(.small)
            }

            Divider()

            Toggle(isOn: $store.autoScrollTranscript) {
                Text("播放时自动滚屏跟随高亮")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(palette.accent)
        }
        .padding(14)
        .frame(width: 270)
        .background(palette.surfaceCard)
        .preferredColorScheme(store.appearanceMode.preferredColorScheme)
    }

    // MARK: - 3. 全局查找替换条

    private var findAndReplaceBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.inkMuted)
                TextField("查找错字或口癖…", text: $store.findQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkPrimary)
                    .focused($isFindFieldFocused)
                    .onSubmit { store.replaceAllOccurrences() }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.controlBorder, lineWidth: 1))
            .frame(minWidth: 110, maxWidth: 175)

            Image(systemName: "arrow.right")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.inkMuted)
                .fixedSize()

            TextField("替换为（留空即软删）", text: $store.replaceQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.inkPrimary)
                .onSubmit { store.replaceAllOccurrences() }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.controlBorder, lineWidth: 1))
                .frame(minWidth: 120, maxWidth: 185)

            Button(store.replaceQuery.trimmingCharacters(in: .whitespaces).isEmpty ? "批量软删" : "全部替换") {
                store.replaceAllOccurrences()
            }
            .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
            .disabled(store.findQuery.trimmingCharacters(in: .whitespaces).isEmpty)

            if let feedback = store.replaceFeedback {
                Text(feedback)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accentText)
                    .lineLimit(1)
                    .fixedSize()
            }

            Spacer(minLength: 4)

            Button {
                store.isFindReplaceVisible = false
                store.replaceFeedback = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(EditorialIconButtonStyle(palette: palette))
            .fixedSize()
            .accessibilityLabel("关闭查找替换栏")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(palette.surfaceElevated)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    // MARK: - 4. 段落级 LazyVStack 虚拟化手稿滚动区

    private var manuscriptScrollArea: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    if store.isProcessingMedia && store.words.isEmpty {
                        transcribingPlaceholderView
                    } else if store.words.isEmpty && store.silences.isEmpty {
                        emptyTranscriptHintView
                    } else {
                        ForEach(store.paragraphs) { paragraph in
                            paragraphRow(paragraph)
                                .id(paragraph.id)
                        }
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 24)
                .padding(.bottom, 110)
                .frame(maxWidth: .infinity, alignment: .leading)
                .coordinateSpace(name: Self.manuscriptSpaceName)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 7, coordinateSpace: .named(Self.manuscriptSpaceName))
                        .onChanged { drag in
                            if !isDraggingSelection {
                                if let anchorID = hitTestWordID(at: drag.startLocation) {
                                    isDraggingSelection = true
                                    store.beginDragWordSelection(anchorWordID: anchorID)
                                }
                            }
                            if isDraggingSelection, let currentID = hitTestWordID(at: drag.location, allowNearestFallback: true) {
                                store.updateDragWordSelection(currentWordID: currentID)
                            }
                        }
                        .onEnded { _ in
                            if isDraggingSelection {
                                isDraggingSelection = false
                                store.endDragWordSelection()
                            }
                        }
                )
            }
            .onChange(of: store.activePlayingParagraphID) { _, newParaID in
                guard store.isPlaying, store.autoScrollTranscript, let newParaID else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    scrollProxy.scrollTo(newParaID, anchor: .center)
                }
            }
        }
    }

    private func paragraphRow(_ paragraph: ManuscriptParagraph) -> some View {
        HStack(alignment: .top, spacing: 18) {
            Text(TimecodeFormatter.mmss(paragraph.startTime))
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(palette.inkMuted)
                .frame(width: 44, alignment: .leading)
                .padding(.top, 5)

            ManuscriptFlowLayout(horizontalSpacing: 2, verticalSpacing: 10) {
                ForEach(Array(paragraph.tokens.enumerated()), id: \.element.id) { idx, token in
                    switch token {
                    case .word(let word):
                        wordTokenView(word, showDeletionBadge: shouldShowDeletionBadge(at: idx, in: paragraph.tokens, for: word))
                    case .silence(let gap):
                        silencePillView(gap)
                    }
                }
            }
        }
        .onDisappear {
            for tok in paragraph.tokens {
                if case .word(let w) = tok {
                    frameCache.frames.removeValue(forKey: w.id)
                }
            }
        }
    }

    private func hitTestWordID(at point: CGPoint, allowNearestFallback: Bool = false) -> UUID? {
        for (id, rect) in frameCache.frames {
            if rect.insetBy(dx: -3, dy: -4).contains(point) {
                return id
            }
        }
        guard allowNearestFallback else { return nil }
        var bestID: UUID?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (id, rect) in frameCache.frames {
            let dy = abs(rect.midY - point.y)
            guard dy < 28 else { continue }
            let dx = max(0, max(rect.minX - point.x, point.x - rect.maxX))
            let score = dy * 3.0 + dx
            if score < bestDist {
                bestDist = score
                bestID = id
            }
        }
        return bestID
    }

    // MARK: - 5. 单词 Token（固定字重防抖动 + 主题隔离改字气泡）

    private func shouldShowDeletionBadge(at index: Int, in tokens: [ManuscriptToken], for word: TranscriptWord) -> Bool {
        guard word.isDeleted, let reason = word.deletionReason, reason.badgeLabel != nil else {
            return false
        }
        guard index > 0 else { return true }
        if case .word(let prevWord) = tokens[index - 1],
           prevWord.isDeleted,
           prevWord.deletionReason == reason {
            return false
        }
        return true
    }

    @ViewBuilder
    private func wordTokenView(_ word: TranscriptWord, showDeletionBadge: Bool = true) -> some View {
        let isSelected = store.selectedWordIDs.contains(word.id)
        let isPlayingNow = store.activePlayingWordID == word.id
        let isEditingThis = Binding<Bool>(
            get: { store.editingWordID == word.id },
            set: { newVal in
                if !newVal && store.editingWordID == word.id {
                    store.editingWordID = nil
                }
            }
        )

        Button {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                store.beginEditingWord(word)
                return
            }
            let flags = NSEvent.modifierFlags
            store.handleWordClick(
                word,
                shiftPressed: flags.contains(.shift),
                commandPressed: flags.contains(.command)
            )
        } label: {
            HStack(spacing: 2.5) {
                Text(word.text)
                    .font(.system(size: 16.5, weight: .regular))
                    .foregroundStyle(word.isDeleted ? palette.inkMuted : palette.inkPrimary)
                    .strikethrough(word.isDeleted, color: palette.accent)
                    .fixedSize()

                if showDeletionBadge, word.isDeleted, let badge = word.deletionReason?.badgeLabel {
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 3))
                } else if !word.isDeleted && word.manualLineBreakAfter {
                    Text("↵")
                        .font(.system(size: 11, weight: .bold))
                        .fixedSize()
                        .foregroundStyle(palette.accentText)
                }
            }
            .fixedSize()
            .padding(.horizontal, 3.5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(
                        isSelected
                            ? palette.accentSoft
                            : (isPlayingNow ? palette.surfaceElevated : Color.clear)
                    )
            )
            .overlay(alignment: .bottom) {
                if isPlayingNow {
                    Rectangle()
                        .fill(palette.accent)
                        .frame(height: 2)
                }
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(palette.accentBorder, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(Self.manuscriptSpaceName))
        } action: { newRect in
            frameCache.frames[word.id] = newRect
        }
        .contextMenu {
            if store.selectedWordIDs.count > 1 && store.selectedWordIDs.contains(word.id) {
                Button("合并修改已选 \(store.selectedWordIDs.count) 词 (↩)…") {
                    store.beginEditingSelectedWords()
                }
            } else {
                Button("修改错字 (↩)…") {
                    store.beginEditingWord(word)
                }
            }
            Button(word.manualLineBreakAfter ? "取消此处强制断句 (⌥↩)" : "在此词后强制断句 (⌥↩)") {
                store.toggleManualLineBreakOnSelection(targetWordOverride: word)
            }
            Button(word.isDeleted ? "恢复该词" : "软删除该词") {
                store.selectedWordIDs = [word.id]
                store.toggleDeleteSelectedWords()
            }
            Divider()
            Button("从此处播放 (\(TimecodeFormatter.precise(word.start)))") {
                store.seek(to: word.start)
                store.startPlayback()
            }
        }
        .popover(isPresented: isEditingThis, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    store.editingTargetWordIDs.count > 1
                        ? "合并修改已选 \(store.editingTargetWordIDs.count) 词（留空确定即批量软删）"
                        : "修改字幕文字（留空确定即软删）"
                )
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.inkSecondary)

                HStack(spacing: 6) {
                    TextField("输入修正后的文本", text: $store.editingWordDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.inkPrimary)
                        .focused($isEditWordFieldFocused)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(width: 205)
                        .background(palette.canvasBg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.controlBorder, lineWidth: 1))
                        .onSubmit {
                            store.commitEditingWord()
                        }

                    Button("确定") {
                        store.commitEditingWord()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                }
            }
            .padding(12)
            .background(palette.surfaceCard)
            .preferredColorScheme(store.appearanceMode.preferredColorScheme)
        }
    }

    // MARK: - 静音/气口胶囊

    private func silencePillView(_ gap: SilenceGap) -> some View {
        let durationStr = String(format: "%.1fs", gap.rawDuration)
        return Button {
            store.seek(to: gap.rawStart)
            store.toggleSilenceGap(id: gap.id)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: gap.isCut ? "scissors" : "speaker.wave.1")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(gap.isCut ? "静音 \(durationStr)" : "保留 \(durationStr)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(gap.isCut ? palette.accentText : palette.inkSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(gap.isCut ? palette.accentSoft : palette.surfaceElevated)
            )
            .overlay(
                Capsule()
                    .stroke(gap.isCut ? palette.accentBorder : palette.controlBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .padding(.horizontal, 3)
        .accessibilityLabel(gap.isCut ? "已切除的静音段，时长 \(durationStr)，点击切换保留" : "已保留的停顿，时长 \(durationStr)，点击切换切除")
    }

    // MARK: - 转写中 & 空白态提示

    private var transcribingPlaceholderView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(store.processingStatusText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
                Spacer()
                Button("取消") {
                    store.cancelMediaImport()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
            }
            ProgressView(value: store.processingProgress)
                .tint(palette.accent)
                .frame(maxWidth: 380)

            if !store.silences.isEmpty {
                Text("已检出 \(store.silences.count) 处气口停顿")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkSecondary)
            }
        }
        .padding(20)
        .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
    }

    private var emptyTranscriptHintView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("尚未生成逐字稿")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.inkPrimary)

            switch store.modelState {
            case .ready:
                Button("使用「\(store.selectedEngine.toolbarShortName)」开始转写") {
                    store.retranscribeCurrentMedia()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                .padding(.top, 2)
            case .downloading(let progress, let statusText):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(statusText) (\(Int((progress * 100).rounded()))%)，完成后将自动开始转写")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.inkSecondary)
                }
            default:
                Text("请点击顶部「下载」或打开「设置 (⌘,)」切换至已就绪的本地语音模型。")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.inkSecondary)
            }
        }
        .padding(20)
        .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
    }

    // MARK: - 按需浮出的划词上下文操作胶囊

    private var floatingSelectionActionBar: some View {
        let count = store.selectedWordIDs.count
        let showDeletePrimary = store.selectedWordsHaveUndeleted
        let barBg = palette.isDark ? Color(hex: 0x1A1310) : Color(hex: 0x2E231D)
        let barText = Color(hex: 0xF3EFE6)
        let barSubText = Color(hex: 0xF3EFE6, opacity: 0.72)
        let pillBg = Color(hex: 0xF3EFE6, opacity: 0.14)

        return HStack(spacing: 8) {
            Text("已选 \(count) 词")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(barSubText)
                .lineLimit(1)
                .fixedSize()

            Rectangle()
                .fill(Color(hex: 0xF3EFE6, opacity: 0.18))
                .frame(width: 1, height: 14)

            Button {
                if showDeletePrimary {
                    store.softDeleteSelectedWords()
                } else {
                    store.restoreSelectedWords()
                }
            } label: {
                Text(showDeletePrimary ? "软删 (⌫)" : "恢复 (⌫)")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accentFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                store.beginEditingSelectedWords()
            } label: {
                Text(count > 1 ? "合并改字 (↩)" : "改字 (↩)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(barText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(pillBg, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                store.toggleManualLineBreakOnSelection()
            } label: {
                Text("断句 ↵ (⌥↩)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(barText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(pillBg, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                _ = store.handleEscapeAction()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(barSubText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消文字选择")
            .help("取消选择 (Esc)")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .background(barBg, in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.36 : 0.22), radius: 14, y: 5)
        .fixedSize()
    }
}

public struct EditorialPillButtonStyle: ButtonStyle {
    let palette: PaperCutPalette
    let isAccent: Bool

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isAccent ? palette.onAccent : palette.inkPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isAccent ? palette.accentFill : palette.surfaceElevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isAccent ? Color.clear : palette.controlBorder, lineWidth: 0.7)
            )
            .opacity(configuration.isPressed ? 0.82 : 1.0)
    }
}
