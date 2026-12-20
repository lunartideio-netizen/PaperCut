import AppKit
import PaperCutCore
import SwiftUI

/// 方案 A 左侧 60%：专业手稿逐字稿编辑区（LazyVStack 长稿虚拟化、播放自动滚屏、双击/多词合并改字、⌥Return 强制断句、NG/口癖一键审阅）
public struct TranscriptEditorPane: View {
    @Bindable var store: EditorStore
    let palette: PaperCutPalette

    @State private var wordFrames: [UUID: CGRect] = [:]
    @State private var isDraggingSelection: Bool = false
    @State private var isFillerPopoverPresented: Bool = false
    @State private var fillerWordsDraft: String = ""

    nonisolated private static let manuscriptSpaceName = "PaperCutManuscriptSpace"

    public init(store: EditorStore, palette: PaperCutPalette) {
        self.store = store
        self.palette = palette
    }

    public var body: some View {
        VStack(spacing: 0) {
            editorialSubToolbar

            if !store.words.isEmpty {
                autoCleanReviewBar
            }

            if store.isFindReplaceVisible {
                findAndReplaceBar
            }

            ZStack(alignment: .bottom) {
                manuscriptScrollArea

                floatingSilenceControlBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
        }
        .background(palette.canvasBg)
    }

    // MARK: - 1. 顶部文稿精修工具条（零教学废话，980×640 窄窗严格单行）

    private var editorialSubToolbar: some View {
        HStack(spacing: 7) {
            Menu {
                ForEach(PunctuationPolicy.allCases, id: \.self) { policy in
                    Button {
                        store.subtitleSettings.punctuationPolicy = policy
                    } label: {
                        if store.subtitleSettings.punctuationPolicy == policy {
                            Label(policy.displayName, systemImage: "checkmark")
                        } else {
                            Text(policy.displayName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "captions.bubble")
                    Text(store.subtitleSettings.punctuationPolicy.toolbarShortLabel)
                        .lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("标点规则：\(store.subtitleSettings.punctuationPolicy.displayName)")

            HStack(spacing: 5) {
                if let meta = store.metadata {
                    Text(meta.hasVideoTrack ? (meta.isVertical ? "9:16" : "16:9") : "音频")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.inkSecondary)
                }
                Text("\(store.subtitleSettings.maxCharsPerLine)字/行")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.inkPrimary)
                Stepper(
                    "",
                    value: $store.subtitleSettings.maxCharsPerLine,
                    in: 6...32
                )
                .labelsHidden()
                .controlSize(.small)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    store.isFindReplaceVisible.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                    Text("替换")
                        .lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(store.isFindReplaceVisible ? palette.accent : palette.inkPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    store.isFindReplaceVisible ? palette.accentSoft : palette.surfaceElevated,
                    in: RoundedRectangle(cornerRadius: 6)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("全局查找替换或批量软删 (⌘F)")

            Button {
                store.autoScrollTranscript.toggle()
            } label: {
                Image(systemName: "arrow.up.and.down.text.horizontal")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(store.autoScrollTranscript ? palette.accent : palette.inkSecondary)
                    .frame(width: 26, height: 25)
                    .background(
                        store.autoScrollTranscript ? palette.accentSoft : palette.surfaceElevated,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(store.autoScrollTranscript ? "播放自动滚屏跟随：已开启" : "播放自动滚屏跟随：已关闭")

            Spacer(minLength: 4)

            if !store.selectedWordIDs.isEmpty {
                HStack(spacing: 5) {
                    Text("\(store.selectedWordIDs.count)词")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(1)
                        .fixedSize()

                    Button(store.selectedWordIDs.count > 1 ? "合并改字" : "改字") {
                        store.beginEditingSelectedWords()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                    .help("双击词或按 Return (↩) 原地合并修改文本")

                    Button("断句 ↵") {
                        store.toggleManualLineBreakOnSelection()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                    .help("在此词后插入/取消强制字幕分行 (⌥↩)")

                    Button("软删") {
                        store.softDeleteSelectedWords()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                    .help("软删除选中词 (Delete)")

                    Button("恢复") {
                        store.restoreSelectedWords()
                    }
                    .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: false))
                }
                .fixedSize()
            }

            HStack(spacing: 2) {
                Button {
                    store.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.canUndo ? palette.inkPrimary : palette.inkMuted)
                .disabled(!store.canUndo)
                .help("撤销 (⌘Z)")

                Button {
                    store.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.canRedo ? palette.inkPrimary : palette.inkMuted)
                .disabled(!store.canRedo)
                .help("重做 (⇧⌘Z)")
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    // MARK: - 2. NG 重说句 & 口癖自动标删审阅条

    private var autoCleanReviewBar: some View {
        HStack(spacing: 8) {
            Button {
                store.setAutoCutRetakes(!store.autoCleanSettings.autoCutRetakes)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: store.autoCleanSettings.autoCutRetakes ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("切 NG (\(store.totalRetakeTagCount))")
                        .lineLimit(1)
                }
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(store.autoCleanSettings.autoCutRetakes ? palette.accent : palette.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    store.autoCleanSettings.autoCutRetakes ? palette.accentSoft : palette.surfaceElevated,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("一键开关自动识别到的 NG 重说句切除（不影响手动删词）")

            Button {
                store.setAutoCutFillers(!store.autoCleanSettings.autoCutFillers)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: store.autoCleanSettings.autoCutFillers ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("切口癖 (\(store.totalFillerTagCount))")
                        .lineLimit(1)
                }
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(store.autoCleanSettings.autoCutFillers ? palette.accent : palette.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    store.autoCleanSettings.autoCutFillers ? palette.accentSoft : palette.surfaceElevated,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("一键开关口癖语气词自动切除")

            Button {
                fillerWordsDraft = store.autoCleanSettings.fillerWords.joined(separator: "，")
                isFillerPopoverPresented = true
            } label: {
                Text("词库")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.inkSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(palette.surfaceElevated, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .popover(isPresented: $isFillerPopoverPresented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("自定义口癖词库（用逗号分隔）")
                        .font(.system(size: 12, weight: .semibold))
                    TextField("呃，啊，嗯，那个，就是说", text: $fillerWordsDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .onSubmit {
                            store.updateCustomFillerWords(from: fillerWordsDraft)
                            isFillerPopoverPresented = false
                        }
                    HStack {
                        Button("恢复默认") {
                            fillerWordsDraft = AutoCleanSettings.defaultFillerWords.joined(separator: "，")
                        }
                        .font(.system(size: 11))
                        Spacer()
                        Button("应用") {
                            store.updateCustomFillerWords(from: fillerWordsDraft)
                            isFillerPopoverPresented = false
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                    }
                }
                .padding(12)
            }

            if !store.autoCutReviewRanges.isEmpty {
                HStack(spacing: 2) {
                    Button {
                        store.jumpToAutoCutReview(step: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("跳到上一处自动标删切点试听")

                    Text("核对 \(min(store.reviewJumpCursor + 1, store.autoCutReviewRanges.count))/\(store.autoCutReviewRanges.count)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.inkSecondary)

                    Button {
                        store.jumpToAutoCutReview(step: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("跳到下一处自动标删切点试听")
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(palette.surfaceElevated, in: Capsule())
                .fixedSize()
            }

            Spacer(minLength: 4)

            if store.deletedWordCount > 0 || store.activeCutSilenceCount > 0 {
                Text("切 \(store.activeCutSilenceCount) 气口 · 删 \(store.deletedWordCount) 词")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(palette.canvasBg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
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
                    .onSubmit { store.replaceAllOccurrences() }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.hairline, lineWidth: 1))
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
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.hairline, lineWidth: 1))
                .frame(minWidth: 120, maxWidth: 185)

            Button(store.replaceQuery.trimmingCharacters(in: .whitespaces).isEmpty ? "批量软删" : "全部替换") {
                store.replaceAllOccurrences()
            }
            .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
            .disabled(store.findQuery.trimmingCharacters(in: .whitespaces).isEmpty)

            if let feedback = store.replaceFeedback {
                Text(feedback)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accent)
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
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(palette.surfaceElevated)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 1)
        }
    }

    // MARK: - 4. 段落级 LazyVStack 虚拟化手稿滚动区（支持播放自动滚屏跟随 + 按住跨词划选）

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
                withAnimation(.easeInOut(duration: 0.25)) {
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
            // 释放滚出视口段落的几何缓存，长口播保持 O(可见词数) 常量命中开销
            for tok in paragraph.tokens {
                if case .word(let w) = tok {
                    wordFrames.removeValue(forKey: w.id)
                }
            }
        }
    }

    private func hitTestWordID(at point: CGPoint, allowNearestFallback: Bool = false) -> UUID? {
        for (id, rect) in wordFrames {
            if rect.insetBy(dx: -3, dy: -4).contains(point) {
                return id
            }
        }
        guard allowNearestFallback else { return nil }
        var bestID: UUID?
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (id, rect) in wordFrames {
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

    // MARK: - 5. 单词 Token（零延迟双击改字 + 多词合并改字气泡 + NG/口癖小角标 + ↵ 断句符）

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
                    .font(.system(size: 16.5, weight: isPlayingNow ? .semibold : .regular))
                    .foregroundStyle(word.isDeleted ? palette.inkMuted : palette.inkPrimary)
                    .strikethrough(word.isDeleted, color: palette.accent)
                    .fixedSize()

                if showDeletionBadge, word.isDeleted, let badge = word.deletionReason?.badgeLabel {
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 3))
                } else if !word.isDeleted && word.manualLineBreakAfter {
                    Text("↵")
                        .font(.system(size: 11, weight: .bold))
                        .fixedSize()
                        .foregroundStyle(palette.accent)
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
            wordFrames[word.id] = newRect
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
                .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("输入修正后的文本", text: $store.editingWordDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 205)
                        .onSubmit {
                            store.commitEditingWord()
                        }
                    Button("确定") {
                        store.commitEditingWord()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                }
            }
            .padding(12)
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
            .foregroundStyle(gap.isCut ? palette.accent : palette.inkSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(gap.isCut ? palette.accentSoft : palette.surfaceElevated)
            )
            .overlay(
                Capsule()
                    .stroke(gap.isCut ? palette.accentBorder : palette.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .padding(.horizontal, 3)
    }

    // MARK: - 转写中 & 空白态提示（极简无废话）

    private var transcribingPlaceholderView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(store.processingStatusText)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
            }
            ProgressView(value: store.processingProgress)
                .tint(palette.accent)
                .frame(maxWidth: 360)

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
            if store.modelState.isReady {
                Button("使用「\(store.selectedEngine.toolbarShortName)」开始转写") {
                    store.retranscribeCurrentMedia()
                }
                .buttonStyle(EditorialPillButtonStyle(palette: palette, isAccent: true))
                .padding(.top, 2)
            } else {
                Text("请先在顶部下载或切换至已就绪的本地语音模型。")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.inkSecondary)
            }
        }
        .padding(20)
        .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
    }

    // MARK: - 底部悬浮去气口三滑块条

    private var floatingSilenceControlBar: some View {
        HStack(spacing: 10) {
            Toggle(
                isOn: Binding(
                    get: { store.silenceSettings.autoCutSilences },
                    set: { store.setAllSilencesCut($0) }
                )
            ) {
                Text("切气口")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.inkPrimary)
                    .lineLimit(1)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(palette.accent)
            .fixedSize()

            Divider().frame(height: 18)

            compactSlider(
                title: "阈值",
                valueText: "\(Int(store.silenceSettings.thresholdDB))dB",
                value: Binding(
                    get: { store.silenceSettings.thresholdDB },
                    set: { store.updateSilenceThreshold($0) }
                ),
                range: -48 ... -20
            )

            compactSlider(
                title: "最短停顿",
                valueText: String(format: "%.2fs", store.silenceSettings.minDuration),
                value: Binding(
                    get: { store.silenceSettings.minDuration },
                    set: { store.updateSilenceMinDuration($0) }
                ),
                range: 0.20 ... 1.50
            )

            compactSlider(
                title: "保留缓冲",
                valueText: "\(Int(store.silenceSettings.paddingMs))ms",
                value: Binding(
                    get: { store.silenceSettings.paddingMs },
                    set: { store.updateSilencePadding($0) }
                ),
                range: 0 ... 220
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(palette.hairline, lineWidth: 1))
        .shadow(color: Color.black.opacity(palette.isDark ? 0.26 : 0.06), radius: 10, y: 3)
    }

    private func compactSlider(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.inkSecondary)
                .lineLimit(1)
                .fixedSize()
            Slider(value: value, in: range) { editing in
                store.handleSliderEditingChanged(editing)
            }
            .tint(palette.accent)
            .frame(minWidth: 46, idealWidth: 70, maxWidth: 84)
            .controlSize(.small)
            Text(valueText)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(palette.inkPrimary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 36, alignment: .trailing)
        }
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
            .foregroundStyle(isAccent ? Color(hex: 0xFAF7F1) : palette.inkPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isAccent ? palette.accent : palette.surfaceElevated)
            )
            .opacity(configuration.isPressed ? 0.82 : 1.0)
    }
}
