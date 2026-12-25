import Foundation

/// 字幕断句、中英混排空格保护、标点清洗与时间轴重对齐引擎
public enum SubtitleFormatter {
    private static let hardBreakChars: Set<Character> = ["。", "？", "！", "?", "!", "；", ";", "\n"]
    private static let softBreakChars: Set<Character> = ["，", ",", "、", "：", ":"]
    private static let trailingStripTargets: Set<Character> = ["，", ",", "。", "、", "；", ";", "：", ":", "."]
    private static let allPunctuationTargets: Set<Character> = [
        "，", ",", "。", ".", "、", "；", ";", "：", ":", "？", "?", "！", "!",
        "“", "”", "\"", "‘", "’", "'", "（", "）", "(", ")", "《", "》", "—", "…"
    ]

    /// 生成对齐到粗剪新时间轴上的字幕列表
    public static func buildCues(
        words: [TranscriptWord],
        keepRanges: [TimeIntervalRange],
        settings: SubtitleSettings
    ) -> [SubtitleCue] {
        let activeWords = words
            .filter { !$0.isDeleted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start < $1.start }

        guard !activeWords.isEmpty, !keepRanges.isEmpty else { return [] }

        let maxChars = max(6, settings.maxCharsPerLine)
        var rawGroups: [[TranscriptWord]] = []
        var bucket: [TranscriptWord] = []
        var bucketVisualWeight: Double = 0

        let mapper = TimelineSplicer.ExportTimeMapper(keepRanges: keepRanges)
        let totalExportDuration = mapper.totalDuration

        func flushBucket() {
            guard !bucket.isEmpty else { return }
            rawGroups.append(bucket)
            bucket.removeAll(keepingCapacity: true)
            bucketVisualWeight = 0
        }

        for (idx, word) in activeWords.enumerated() {
            let wordWeight = visualCharWeight(of: word.text)

            if let prev = bucket.last {
                // O(log K) 二分重映射，按粗剪后的新成片时间差判断停顿断句
                let prevMappedEnd = mapper.map(prev.end)
                let currMappedStart = mapper.map(word.start)
                let effectivePauseGap = max(0, currMappedStart - prevMappedEnd)

                let prevEndsHard = prev.text.last.map { hardBreakChars.contains($0) } ?? false
                let prevEndsSoft = prev.text.last.map { softBreakChars.contains($0) } ?? false

                // 防单字孤尾：若当前词已是句末最后一个短词（<=1.5 字重），允许最多 1.5 字弹性收尾，避免出现单字字幕（如单字「巧」）
                let wordEndsHard = word.text.last.map { hardBreakChars.contains($0) } ?? false
                let isLastWordOrBeforePause: Bool = {
                    if wordEndsHard || idx == activeWords.count - 1 { return true }
                    let nextWord = activeWords[idx + 1]
                    let currEnd = mapper.map(word.end)
                    let nextStart = mapper.map(nextWord.start)
                    return (nextStart - currEnd) >= 0.42
                }()
                let effectiveMax = (isLastWordOrBeforePause && wordWeight <= 1.5)
                    ? Double(maxChars) + 1.5
                    : Double(maxChars)

                if prev.manualLineBreakAfter {
                    // 用户按 ⌥Return 插入的强制断句符 ↵ 拥有最高优先级
                    flushBucket()
                } else if prevEndsHard {
                    flushBucket()
                } else if effectivePauseGap >= 0.42 {
                    flushBucket()
                } else if bucketVisualWeight + wordWeight > effectiveMax + 0.01 {
                    flushBucket()
                } else if prevEndsSoft && bucketVisualWeight >= max(4.0, Double(maxChars) * 0.45) {
                    flushBucket()
                }
            }

            // 单个超长纯文本词兜底按字数硬切（仅针对无空格超长中文串）
            if wordWeight > Double(maxChars) + 1.0 && bucket.isEmpty && !word.text.contains(" ") {
                let splitPieces = splitOversizedWord(word, maxChars: maxChars)
                for piece in splitPieces {
                    rawGroups.append([piece])
                }
            } else {
                // 若与上一个英文/数字词之间会产生空格，计入 0.5 视觉字宽
                if let prev = bucket.last, needsSpaceBetween(prev.text, and: word.text) {
                    bucketVisualWeight += 0.5
                }
                bucket.append(word)
                bucketVisualWeight += wordWeight
            }
        }
        flushBucket()

        var cues: [SubtitleCue] = []
        cues.reserveCapacity(rawGroups.count)

        for group in rawGroups {
            guard let first = group.first, let last = group.last else { continue }
            let rawText = joinTokensPreservingLatinSpacing(group.map(\.text))
            let cleanedText = applyPunctuationPolicy(rawText, policy: settings.punctuationPolicy)
            guard !cleanedText.isEmpty else { continue }

            let mappedStart = mapper.map(first.start)
            var mappedEnd = mapper.map(last.end)
            if mappedEnd - mappedStart < 0.12 {
                mappedEnd = mappedStart + 0.12
            }
            if totalExportDuration > 0 {
                mappedEnd = min(mappedEnd, totalExportDuration)
                if mappedEnd <= mappedStart {
                    mappedEnd = min(totalExportDuration, mappedStart + 0.04)
                }
            }

            cues.append(
                SubtitleCue(
                    id: cues.count + 1,
                    start: mappedStart,
                    end: mappedEnd,
                    sourceStart: first.start,
                    sourceEnd: last.end,
                    text: cleanedText
                )
            )
        }

        // 严格消除重映射后的任何字幕倒挂或极近重叠（保证 cues[i].end <= cues[i+1].start）
        if cues.count > 1 {
            for idx in 0..<(cues.count - 1) {
                let nextStart = cues[idx + 1].start
                if cues[idx].end > nextStart {
                    let idealEnd = max(cues[idx].start + 0.02, nextStart - 0.01)
                    let clampedEnd = min(idealEnd, nextStart)
                    cues[idx] = SubtitleCue(
                        id: cues[idx].id,
                        start: cues[idx].start,
                        end: max(cues[idx].start, clampedEnd),
                        sourceStart: cues[idx].sourceStart,
                        sourceEnd: cues[idx].sourceEnd,
                        text: cues[idx].text
                    )
                }
            }
        }

        return cues
    }

    /// 智能拼接词序列：相邻英文单词/数字之间自动保留单个空格（防止 Mac + App 粘连为 MacApp），中文之间零多余空格
    public static func joinTokensPreservingLatinSpacing(_ tokens: [String]) -> String {
        var out = ""
        var prevToken: String?

        for raw in tokens {
            let piece = raw.trimmingCharacters(in: .newlines)
            guard !piece.isEmpty else { continue }
            if let prev = prevToken, needsSpaceBetween(prev, and: piece) {
                out.append(" ")
            }
            out.append(piece)
            prevToken = piece
        }
        return out
    }

    /// 判断左右两个相邻 token 之间是否必须插入半角空格
    public static func needsSpaceBetween(_ left: String, and right: String) -> Bool {
        guard let last = left.last, let first = right.first else { return false }
        if last.isWhitespace || first.isWhitespace { return false }
        if isASCIIAlphanumeric(last) && isASCIIAlphanumeric(first) {
            return true
        }
        // 英文逗号/冒号后紧跟英文词，如 "Hello," + "World" -> "Hello, World"
        if (last == "," || last == ":") && isASCIIAlphanumeric(first) {
            return true
        }
        return false
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (scalar.value >= 48 && scalar.value <= 57)    // 0-9
            || (scalar.value >= 65 && scalar.value <= 90)    // A-Z
            || (scalar.value >= 97 && scalar.value <= 122)   // a-z
    }

    /// 导出标准 UTF-8 SRT 文本
    public static func serializeSRT(_ cues: [SubtitleCue]) -> String {
        guard !cues.isEmpty else { return "" }
        return cues.map { cue in
            let s = TimecodeFormatter.srtTimestamp(cue.start)
            let e = TimecodeFormatter.srtTimestamp(cue.end)
            return "\(cue.id)\n\(s) --> \(e)\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    /// 应用短视频标点规则（注意保护 3.0 / v2.5 等小数点不被误当英文句号删掉）
    public static func applyPunctuationPolicy(_ input: String, policy: PunctuationPolicy) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        switch policy {
        case .keepAll:
            return trimmed

        case .stripTrailingCommaPeriod:
            var chars = Array(trimmed)
            while let first = chars.first, trailingStripTargets.contains(first) {
                chars.removeFirst()
            }
            while let last = chars.last, trailingStripTargets.contains(last) {
                chars.removeLast()
            }
            // 行内中文/英文逗号顿号转为空格，保留数字间小数点（如 3.0）
            var body: [Character] = []
            body.reserveCapacity(chars.count)
            for i in chars.indices {
                let ch = chars[i]
                if ch == "，" || ch == "、" || ch == "；" || ch == ";" {
                    body.append(" ")
                } else if ch == "," {
                    let prevIsDigit = i > 0 && isASCIIAlphanumeric(chars[i - 1]) && chars[i - 1].isNumber
                    let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
                    body.append((prevIsDigit && nextIsDigit) ? "," : " ")
                } else {
                    body.append(ch)
                }
            }
            return collapseSpaces(String(body))

        case .stripAll:
            let chars = Array(trimmed)
            var mapped: [Character] = []
            mapped.reserveCapacity(chars.count)
            for i in chars.indices {
                let ch = chars[i]
                if ch == "." {
                    let prevIsDigit = i > 0 && chars[i - 1].isNumber
                    let nextIsDigit = i + 1 < chars.count && chars[i + 1].isNumber
                    mapped.append((prevIsDigit && nextIsDigit) ? "." : " ")
                } else if allPunctuationTargets.contains(ch) {
                    mapped.append(" ")
                } else {
                    mapped.append(ch)
                }
            }
            return collapseSpaces(String(mapped))
        }
    }

    /// 视觉字宽：汉字计 1.0，英文/数字半角字符计 0.55，标点与空白不计
    private static func visualCharWeight(of text: String) -> Double {
        var total: Double = 0
        for ch in text {
            if allPunctuationTargets.contains(ch) || ch.isWhitespace {
                continue
            }
            if isASCIIAlphanumeric(ch) {
                total += 0.55
            } else {
                total += 1.0
            }
        }
        return total
    }

    private static func collapseSpaces(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func splitOversizedWord(_ word: TranscriptWord, maxChars: Int) -> [TranscriptWord] {
        let chars = Array(word.text)
        guard chars.count > maxChars else { return [word] }

        var pieces: [TranscriptWord] = []
        let total = Double(chars.count)
        let span = max(0.05, word.duration)
        var offset = 0

        while offset < chars.count {
            let endIdx = min(chars.count, offset + maxChars)
            let subText = String(chars[offset..<endIdx])
            let s = word.start + span * (Double(offset) / total)
            let e = word.start + span * (Double(endIdx) / total)
            let isLastPiece = (endIdx == chars.count)
            pieces.append(
                TranscriptWord(
                    text: subText,
                    start: s,
                    end: e,
                    isDeleted: word.isDeleted,
                    deletionReason: word.deletionReason,
                    manualLineBreakAfter: isLastPiece ? word.manualLineBreakAfter : false
                )
            )
            offset = endIdx
        }
        return pieces
    }
}
