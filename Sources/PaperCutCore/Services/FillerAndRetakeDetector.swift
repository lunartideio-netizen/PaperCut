import Foundation

/// NG 重说句（同一句录多遍留最后一遍）与口癖语气词自动识别引擎
/// - 具备显式重录触发词识别（「不对 / 说错了 / 重来 / 重说一遍」）、半句卡壳前缀重启识别、整句相似度识别
/// - 内置排比句保护锁（「第一…第二…」「首先…其次…」绝不误伤）
public enum FillerAndRetakeDetector {
    /// 显式重录口令词（包含常见同音 ASR 误识兜底，如「众说一遍」「饿不对」）
    private static let explicitAbortPhrases: [String] = [
        "不对", "说错了", "重来", "重说一遍", "众说一遍", "重说一下",
        "重新说", "再来一遍", "卡了", "嘴瓢", "讲错了", "念错了"
    ]

    /// 排比句/列举结构对比特征词：前后两句分别命中不同序号词时严禁判为 NG 重说
    private static let parallelMarkers: [String] = [
        "第一", "第二", "第三", "第四", "第五",
        "首先", "其次", "再次", "最后",
        "其一", "其二", "其三",
        "一方面", "另一方面",
        "第1", "第2", "第3", "第4"
    ]

    private static let clausePunctuation: Set<Character> = [
        "，", ",", "。", ".", "？", "?", "！", "!", "；", ";", "：", ":"
    ]

    private struct SpokenClause {
        let wordIndices: [Int]
        let startTime: Double
        let endTime: Double
        let rawJoined: String
        let normalizedCore: String
        let hasAbortMarker: Bool
    }

    /// 转写完成后对词流执行完整的 NG 重说句 + 口癖识别并按设置预标删
    public static func detectAndApply(
        in words: [TranscriptWord],
        settings: AutoCleanSettings
    ) -> [TranscriptWord] {
        guard !words.isEmpty else { return [] }
        var updated = words

        // 清理旧的自动识别标记，完整保留用户已有的 .manual 手动软删
        for idx in updated.indices {
            if updated[idx].deletionReason == .filler || updated[idx].deletionReason == .retakeNG {
                updated[idx].deletionReason = nil
                updated[idx].isDeleted = false
            }
        }

        let normalizedFillers = settings.fillerWords
            .map { stripPunctuationAndSpaces($0).lowercased() }
            .filter { !$0.isEmpty }

        // 1. 构建自然口播短句（按句末/句中标点或 >= 0.35s 停顿切分）
        let clauses = buildClauses(from: updated, fillerSet: Set(normalizedFillers))

        // 2. 识别 NG 重说句（显式放弃口令 + 近邻重说相似度，始终保留最后一遍）
        var retakeClauseIndices = Set<Int>()

        for cIdx in clauses.indices {
            let clause = clauses[cIdx]

            // 2a. 显式重录口令短句（如「呃不对重说一遍」）
            if clause.hasAbortMarker {
                retakeClauseIndices.insert(cIdx)
                // 若前一句紧贴该放弃口令（间隔 <= 1.8s）且与后一句开头相同，把前面说了一半的废句一并标为 NG
                if cIdx > 0, cIdx + 1 < clauses.count {
                    let prevClause = clauses[cIdx - 1]
                    let nextClause = clauses[cIdx + 1]
                    if clause.startTime - prevClause.endTime <= 1.8,
                       commonPrefixLength(prevClause.normalizedCore, nextClause.normalizedCore) >= 2 {
                        retakeClauseIndices.insert(cIdx - 1)
                    }
                }
                continue
            }

            guard clause.normalizedCore.count >= 3 else { continue }

            // 2b. 向后扫描 12 秒内的后续 1~3 个短句：若后面重说了同一句，标删当前前遍，保留后面说顺的一遍
            let maxLookahead = min(clauses.count - 1, cIdx + 3)
            guard cIdx + 1 <= maxLookahead else { continue }

            for nextIdx in (cIdx + 1)...maxLookahead {
                let candidate = clauses[nextIdx]
                if candidate.startTime - clause.endTime > 12.0 { break }
                if candidate.hasAbortMarker { continue }
                guard candidate.normalizedCore.count >= 3 else { continue }

                // 排比句保护锁：严禁误删「第一点很重要，第二点也很重要」
                if isParallelEnumerationPair(clause.rawJoined, candidate.rawJoined) {
                    continue
                }

                if isRetakePair(earlierCore: clause.normalizedCore, laterCore: candidate.normalizedCore) {
                    retakeClauseIndices.insert(cIdx)
                    break
                }
            }
        }

        for cIdx in retakeClauseIndices {
            for wIdx in clauses[cIdx].wordIndices where updated[wIdx].deletionReason != .manual {
                updated[wIdx].deletionReason = .retakeNG
                updated[wIdx].isDeleted = settings.autoCutRetakes
            }
        }

        // 3. 在未被标为 NG 的存活词中识别口癖语气词（支持单 token 与跨相邻词如「就是」+「说」）
        tagFillerTokens(in: &updated, normalizedFillers: normalizedFillers, shouldCut: settings.autoCutFillers)

        return updated
    }

    /// 当用户在审阅条切换「自动切 NG / 自动切口癖」开关时，仅无损翻转对应类别词，绝不触碰手动删词
    public static func applyToggleStates(
        in words: [TranscriptWord],
        settings: AutoCleanSettings
    ) -> [TranscriptWord] {
        var updated = words
        for idx in updated.indices {
            switch updated[idx].deletionReason {
            case .retakeNG:
                updated[idx].isDeleted = settings.autoCutRetakes
            case .filler:
                updated[idx].isDeleted = settings.autoCutFillers
            case .manual, .none:
                break
            }
        }
        return updated
    }

    /// 提取所有当前处于自动切除态（NG 或口癖）的合并时间锚点，供审阅条「上一处 / 下一处」秒跳试听
    public static func reviewJumpRanges(in words: [TranscriptWord]) -> [TimeIntervalRange] {
        let sorted = words
            .filter { $0.isDeleted && ($0.deletionReason == .retakeNG || $0.deletionReason == .filler) }
            .sorted { $0.start < $1.start }
        guard var current = sorted.first.map({ TimeIntervalRange(start: $0.start, end: $0.end) }) else {
            return []
        }

        var ranges: [TimeIntervalRange] = []
        for w in sorted.dropFirst() {
            if w.start <= current.end + 0.45 {
                current.end = max(current.end, w.end)
            } else {
                ranges.append(current)
                current = TimeIntervalRange(start: w.start, end: w.end)
            }
        }
        ranges.append(current)
        return ranges
    }

    // MARK: - 分句与相似度核心细节

    private static func buildClauses(
        from words: [TranscriptWord],
        fillerSet: Set<String>
    ) -> [SpokenClause] {
        var clauses: [SpokenClause] = []
        var bucket: [Int] = []

        func flush() {
            guard !bucket.isEmpty else { return }
            let first = words[bucket.first!]
            let last = words[bucket.last!]
            let rawText = bucket.map { words[$0].text }.joined()
            let strippedAll = stripPunctuationAndSpaces(rawText).lowercased()
            // 强重录口令可直接命中；高歧义词（不对/重来）仅在独立短句（<=10字）且位于句尾时视作中断；「卡了」仅匹配独立或明确口播中断，防误伤「信用卡了/打卡了」
            let strongAbortPhrases = ["重说一遍", "重来一遍", "再来一遍", "重新说", "说错了", "念错了", "嘴瓢了", "卡壳了", "剪掉", "重录", "重说", "众说一遍"]
            let ambiguousSuffixAborts = ["不对", "重来"]
            let exactCardAborts: Set<String> = ["卡了", "呃卡了", "这里卡了", "刚才卡了", "这卡了", "嘴卡了", "词卡了"]
            let hasStrongAbort = strongAbortPhrases.contains { strippedAll.contains($0) }
            let hasAmbiguousAbort = strippedAll.count <= 10 && (
                exactCardAborts.contains(strippedAll)
                    || ambiguousSuffixAborts.contains { phrase in
                        strippedAll == phrase || strippedAll.hasSuffix(phrase) || strippedAll.contains("呃\(phrase)") || strippedAll.contains("恶\(phrase)")
                    }
            )
            let hasAbort = hasStrongAbort || hasAmbiguousAbort

            let corePieces = bucket.compactMap { idx -> String? in
                let clean = stripPunctuationAndSpaces(words[idx].text).lowercased()
                guard !clean.isEmpty, !fillerSet.contains(clean) else { return nil }
                return clean
            }
            let core = stripLeadingHesitations(corePieces.joined())

            clauses.append(
                SpokenClause(
                    wordIndices: bucket,
                    startTime: first.start,
                    endTime: last.end,
                    rawJoined: rawText,
                    normalizedCore: core,
                    hasAbortMarker: hasAbort
                )
            )
            bucket.removeAll(keepingCapacity: true)
        }

        for idx in words.indices {
            if words[idx].deletionReason == .manual && words[idx].isDeleted {
                flush()
                continue
            }
            if let prevIdx = bucket.last {
                let gap = words[idx].start - words[prevIdx].end
                let prevEndsPunct = words[prevIdx].text.last.map { clausePunctuation.contains($0) } ?? false
                if prevEndsPunct || gap >= 0.35 {
                    flush()
                }
            }
            bucket.append(idx)
        }
        flush()
        return clauses
    }

    private static func isRetakePair(earlierCore: String, laterCore: String) -> Bool {
        if earlierCore == laterCore {
            return true
        }
        let prefixLen = commonPrefixLength(earlierCore, laterCore)
        let earlierLen = earlierCore.count
        let laterLen = laterCore.count

        // 1. 半句卡壳重起：要求前句 >= 4 字（避免误伤「第一步…」「今天我…」等 3 字短引导）且前缀重合 >= 75%
        if earlierLen >= 4, laterLen >= earlierLen,
           Double(prefixLen) / Double(earlierLen) >= 0.75 {
            return true
        }

        // 2. 整句重录微调措辞：字符二元组 Dice 相似度 >= 0.74 且长度接近
        let lengthRatio = Double(min(earlierLen, laterLen)) / Double(max(earlierLen, laterLen))
        guard lengthRatio >= 0.58 else { return false }
        return bigramDiceSimilarity(earlierCore, laterCore) >= 0.74
    }

    private static func isParallelEnumerationPair(_ leftRaw: String, _ rightRaw: String) -> Bool {
        let leftHits = parallelMarkers.filter { leftRaw.contains($0) }
        let rightHits = parallelMarkers.filter { rightRaw.contains($0) }
        if !leftHits.isEmpty && !rightHits.isEmpty && Set(leftHits) != Set(rightHits) {
            return true
        }
        // 正则识别任意「第N」序号（涵盖第6点、第10条等，且不误伤英文 A/B/C）
        let enumPattern = #"第[0-9一二三四五六七八九十百]+"#
        if let lRange = leftRaw.range(of: enumPattern, options: .regularExpression),
           let rRange = rightRaw.range(of: enumPattern, options: .regularExpression),
           leftRaw[lRange] != rightRaw[rRange] {
            return true
        }
        // 若两句去掉中文/阿拉伯数字序号后完全相同但数字不同，视为排比列举
        let numChars = CharacterSet(charactersIn: "0123456789一二三四五六七八九十百甲乙丙丁")
        let leftNums = String(leftRaw.unicodeScalars.filter { numChars.contains($0) })
        let rightNums = String(rightRaw.unicodeScalars.filter { numChars.contains($0) })
        if !leftNums.isEmpty && !rightNums.isEmpty && leftNums != rightNums {
            let leftNoNum = String(leftRaw.unicodeScalars.filter { !numChars.contains($0) })
            let rightNoNum = String(rightRaw.unicodeScalars.filter { !numChars.contains($0) })
            if stripPunctuationAndSpaces(leftNoNum) == stripPunctuationAndSpaces(rightNoNum) {
                return true
            }
        }
        return false
    }

    private static func tagFillerTokens(
        in words: inout [TranscriptWord],
        normalizedFillers: [String],
        shouldCut: Bool
    ) {
        guard !normalizedFillers.isEmpty else { return }
        // 移除「额」的无条件豁免（避免分词拆出「名额/金额」时误切正文），仅保留纯发声叹词
        let singleCharHesitations: Set<String> = ["呃", "嗯", "噢"]
        let multiFillers = normalizedFillers.filter { $0.count >= 2 }.sorted { $0.count > $1.count }
        let singleFillers = Set(normalizedFillers.filter { $0.count == 1 })

        var idx = 0
        while idx < words.count {
            if words[idx].deletionReason != nil || words[idx].isDeleted {
                idx += 1
                continue
            }

            let cleanedSingle = stripPunctuationAndSpaces(words[idx].text).lowercased()
            guard !cleanedSingle.isEmpty else {
                idx += 1
                continue
            }

            // A. 跨相邻 token 多字口癖匹配（如 "就是" + "说"）
            var matchedSpanEnd: Int?
            for phrase in multiFillers {
                if cleanedSingle == phrase {
                    matchedSpanEnd = idx
                    break
                }
                var acc = cleanedSingle
                var k = idx + 1
                while k < min(words.count, idx + 4),
                      words[k].deletionReason == nil,
                      !words[k].isDeleted,
                      words[k].start - words[k - 1].end <= 0.25 {
                    acc += stripPunctuationAndSpaces(words[k].text).lowercased()
                    if acc == phrase {
                        matchedSpanEnd = k
                        break
                    }
                    if acc.count >= phrase.count { break }
                    k += 1
                }
                if matchedSpanEnd != nil { break }
            }

            if let endIdx = matchedSpanEnd {
                for j in idx...endIdx {
                    words[j].deletionReason = .filler
                    words[j].isDeleted = shouldCut
                }
                idx = endIdx + 1
                continue
            }

            // B. 单字发声犹豫词（独立成 token 时识别，防误伤句末「好啊」「是啊」）
            if singleFillers.contains(cleanedSingle) {
                let isPureHesitation = singleCharHesitations.contains(cleanedSingle)
                let precededByPauseOrStart: Bool = {
                    guard idx > 0 else { return true }
                    let prev = words[idx - 1]
                    let prevPunct = prev.text.last.map { clausePunctuation.contains($0) } ?? false
                    return prevPunct || (words[idx].start - prev.end >= 0.16)
                }()
                let followedByPauseOrPunct: Bool = {
                    if let lastCh = words[idx].text.last, clausePunctuation.contains(lastCh) {
                        return true
                    }
                    guard idx + 1 < words.count else { return true }
                    return (words[idx + 1].start - words[idx].end) >= 0.14
                }()

                if isPureHesitation || (precededByPauseOrStart && followedByPauseOrPunct) {
                    words[idx].deletionReason = .filler
                    words[idx].isDeleted = shouldCut
                }
            }

            idx += 1
        }
    }

    private static func stripPunctuationAndSpaces(_ text: String) -> String {
        String(
            text.unicodeScalars.filter { scalar in
                !CharacterSet.punctuationCharacters.contains(scalar)
                    && !CharacterSet.symbols.contains(scalar)
                    && !CharacterSet.whitespacesAndNewlines.contains(scalar)
            }
        )
    }

    private static func stripLeadingHesitations(_ core: String) -> String {
        var result = core
        let prefixes = ["呃", "额", "嗯", "啊", "饿"]
        var changed = true
        while changed {
            changed = false
            for p in prefixes where result.hasPrefix(p) && result.count > p.count + 1 {
                result.removeFirst(p.count)
                changed = true
            }
        }
        return result
    }

    private static func commonPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        var ia = a.startIndex
        var ib = b.startIndex
        while ia < a.endIndex && ib < b.endIndex && a[ia] == b[ib] {
            count += 1
            ia = a.index(after: ia)
            ib = b.index(after: ib)
        }
        return count
    }

    private static func bigramDiceSimilarity(_ a: String, _ b: String) -> Double {
        let charsA = Array(a)
        let charsB = Array(b)
        if charsA == charsB { return 1.0 }
        guard charsA.count >= 2, charsB.count >= 2 else { return 0.0 }

        var multisetA: [String: Int] = [:]
        for i in 0..<(charsA.count - 1) {
            let bg = String([charsA[i], charsA[i + 1]])
            multisetA[bg, default: 0] += 1
        }

        var intersection = 0
        for i in 0..<(charsB.count - 1) {
            let bg = String([charsB[i], charsB[i + 1]])
            if let avail = multisetA[bg], avail > 0 {
                intersection += 1
                multisetA[bg] = avail - 1
            }
        }

        let totalBigrams = (charsA.count - 1) + (charsB.count - 1)
        return (2.0 * Double(intersection)) / Double(totalBigrams)
    }
}
