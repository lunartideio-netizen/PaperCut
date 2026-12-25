import Foundation

/// 时间轴切片计算引擎：统一合并软删文字与静音切点、支持宽静音内夹短词的区间差集切分、O(log N) 二分检索
public enum TimelineSplicer {
    /// 计算所有需要被切掉的时间区间（已排序、不重叠、支持删词首尾防吞辅音微缓冲、消除帧间碎屑防止爆音）
    public static func computeCutRanges(
        totalDuration: Double,
        words: [TranscriptWord],
        silences: [SilenceGap],
        wordCutPaddingMs: Double = 0.0
    ) -> [TimeIntervalRange] {
        guard totalDuration > 0 else { return [] }

        var rawCuts: [TimeIntervalRange] = []
        let padSec = max(0, min(0.12, wordCutPaddingMs / 1000.0))

        // 1. 收集软删文字区间；若相邻两个词均被删除且中间没有存活词、间隔 <=0.35s，连同词间气口一并抹平防卡顿
        let sortedWords = words.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }
        let keptWords = sortedWords.filter { !$0.isDeleted }
        let keptPrefixMaxEnd = buildPrefixMaxEnd(keptWords)

        var i = 0
        while i < sortedWords.count {
            guard sortedWords[i].isDeleted else {
                i += 1
                continue
            }
            let firstDeletedIdx = i
            var groupStart = sortedWords[i].start
            var groupEnd = sortedWords[i].end
            var j = i + 1
            while j < sortedWords.count && sortedWords[j].isDeleted {
                if sortedWords[j].start - groupEnd <= 0.35 {
                    groupEnd = max(groupEnd, sortedWords[j].end)
                    j += 1
                } else {
                    break
                }
            }

            // 先严格夹紧至前后存活词外侧，防止 ASR 时间戳微重叠切入存活词发声
            if firstDeletedIdx > 0, !sortedWords[firstDeletedIdx - 1].isDeleted {
                let prevKept = sortedWords[firstDeletedIdx - 1]
                if groupStart < prevKept.end {
                    groupStart = prevKept.end
                }
            }
            if j < sortedWords.count, !sortedWords[j].isDeleted {
                let nextKept = sortedWords[j]
                if groupEnd > nextKept.start {
                    groupEnd = nextKept.start
                }
            }

            // 防吞辅音微缓冲：当紧贴前/后存活词（缝隙 < padSec）且被删区间足够长时，在接缝处退让微缓冲保护存活词起尾音
            if padSec > 0.001, groupEnd - groupStart > padSec * 3.2 {
                if firstDeletedIdx > 0, !sortedWords[firstDeletedIdx - 1].isDeleted {
                    let prevKept = sortedWords[firstDeletedIdx - 1]
                    let leftGap = max(0, groupStart - prevKept.end)
                    if leftGap < padSec {
                        let retreat = min(padSec - leftGap, (groupEnd - groupStart) * 0.16)
                        groupStart += retreat
                    }
                }
                if j < sortedWords.count, !sortedWords[j].isDeleted {
                    let nextKept = sortedWords[j]
                    let rightGap = max(0, nextKept.start - groupEnd)
                    if rightGap < padSec {
                        let retreat = min(padSec - rightGap, (groupEnd - groupStart) * 0.16)
                        groupEnd -= retreat
                    }
                }
            }

            if groupEnd - groupStart >= 0.02 {
                rawCuts.append(TimeIntervalRange(start: groupStart, end: groupEnd).clamped(to: totalDuration))
            }
            i = j
        }

        // 2. 收集开启状态的静音切除区间：用存活词做区间差集（基于严格单调 prefixMaxEnd 二分，绝不跳过重叠词）
        for gap in silences where gap.isCut && gap.cutDuration >= 0.04 {
            let initial = TimeIntervalRange(start: gap.effectiveStart, end: gap.effectiveEnd).clamped(to: totalDuration)
            guard initial.duration >= 0.04 else { continue }

            var pieces: [TimeIntervalRange] = [initial]
            let startIdx = firstIndexWithPrefixMaxEndAfter(initial.start, prefixMaxEnd: keptPrefixMaxEnd)

            for kIdx in startIdx..<keptWords.count {
                let kw = keptWords[kIdx]
                if kw.start >= initial.end { break }
                if kw.end <= initial.start { continue }

                var nextPieces: [TimeIntervalRange] = []
                for seg in pieces {
                    if kw.end <= seg.start || kw.start >= seg.end {
                        nextPieces.append(seg)
                    } else {
                        if kw.start - seg.start >= 0.04 {
                            nextPieces.append(TimeIntervalRange(start: seg.start, end: kw.start))
                        }
                        if seg.end - kw.end >= 0.04 {
                            nextPieces.append(TimeIntervalRange(start: kw.end, end: seg.end))
                        }
                    }
                }
                pieces = nextPieces
                if pieces.isEmpty { break }
            }

            rawCuts.append(contentsOf: pieces)
        }

        guard !rawCuts.isEmpty else { return [] }

        // 3. 排序并合并重叠或间距 <= 30ms 的切点（若微小缝隙内存在存活短词，严禁合并吞字）
        let sortedCuts = rawCuts
            .filter { $0.duration >= 0.02 }
            .sorted {
                if $0.start != $1.start { return $0.start < $1.start }
                return $0.end < $1.end
            }

        guard var current = sortedCuts.first else { return [] }
        var merged: [TimeIntervalRange] = []

        for next in sortedCuts.dropFirst() {
            let overlaps = next.start <= current.end
            let tinyGapWithoutKeptWord = next.start <= current.end + 0.03
                && !containsKeptWord(in: current.end, end: next.start, keptWords: keptWords, prefixMaxEnd: keptPrefixMaxEnd)
            if overlaps || tinyGapWithoutKeptWord {
                current.end = max(current.end, next.end)
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    /// O(log K) 预计算前缀和映射器（将长视频字幕重映射从 O(W × K) 降至 O(W log K)）
    public struct ExportTimeMapper: Sendable {
        private let keepRanges: [TimeIntervalRange]
        private let prefixDurations: [Double]

        public init(keepRanges: [TimeIntervalRange]) {
            self.keepRanges = keepRanges
            var prefix: [Double] = []
            prefix.reserveCapacity(keepRanges.count + 1)
            var acc: Double = 0
            prefix.append(0)
            for r in keepRanges {
                acc += r.duration
                prefix.append(acc)
            }
            self.prefixDurations = prefix
        }

        public var totalDuration: Double {
            prefixDurations.last ?? 0
        }

        public func map(_ sourceTime: Double) -> Double {
            guard !keepRanges.isEmpty else { return 0 }
            let t = max(0, sourceTime)
            // 二分找到首个 range.end >= t 的区间
            var low = 0
            var high = keepRanges.count
            while low < high {
                let mid = (low + high) >> 1
                if keepRanges[mid].end < t {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            guard low < keepRanges.count else {
                return totalDuration
            }
            let r = keepRanges[low]
            if t < r.start {
                return prefixDurations[low]
            }
            return prefixDurations[low] + (t - r.start)
        }
    }

    /// 计算保留区间（Keep Ranges），直接驱动导出切片与新时间码计算（支持传入存活词保护极短保留词不被丢弃）
    public static func computeKeepRanges(
        totalDuration: Double,
        cutRanges: [TimeIntervalRange],
        protectedWords: [TranscriptWord] = []
    ) -> [TimeIntervalRange] {
        guard totalDuration > 0 else { return [] }
        guard !cutRanges.isEmpty else {
            return [TimeIntervalRange(start: 0, end: totalDuration)]
        }

        let keptWords = protectedWords.filter { !$0.isDeleted }.sorted { $0.start < $1.start }
        let prefixMaxEnd = buildPrefixMaxEnd(keptWords)

        var keeps: [TimeIntervalRange] = []
        var cursor: Double = 0

        for cut in cutRanges {
            let clamped = cut.clamped(to: totalDuration)
            let gapLen = clamped.start - cursor
            if gapLen >= 0.035 || (gapLen >= 0.015 && containsKeptWord(in: cursor, end: clamped.start, keptWords: keptWords, prefixMaxEnd: prefixMaxEnd)) {
                keeps.append(TimeIntervalRange(start: cursor, end: clamped.start))
            }
            cursor = max(cursor, clamped.end)
        }

        let tailLen = totalDuration - cursor
        if tailLen >= 0.035 || (tailLen >= 0.015 && containsKeptWord(in: cursor, end: totalDuration, keptWords: keptWords, prefixMaxEnd: prefixMaxEnd)) {
            keeps.append(TimeIntervalRange(start: cursor, end: totalDuration))
        }

        return keeps
    }

    /// 将原片时间点映射到粗剪新成片上的时间点（内部采用 O(log K) 二分查找）
    public static func remapToExportTime(
        _ sourceTime: Double,
        keepRanges: [TimeIntervalRange]
    ) -> Double {
        ExportTimeMapper(keepRanges: keepRanges).map(sourceTime)
    }

    /// 导出成片预计总时长
    public static func totalKeptDuration(_ keepRanges: [TimeIntervalRange]) -> Double {
        keepRanges.reduce(0) { $0 + $1.duration }
    }

    /// O(log N) 二分查找实时预览跳过目标：若当前播放头落入被切区间，返回应跳往的保留起点（同时兼容未归并的重叠区间）
    public static func skipTargetIfInCut(
        currentTime: Double,
        cutRanges: [TimeIntervalRange]
    ) -> Double? {
        guard !cutRanges.isEmpty else { return nil }
        // 找到最后一个 start <= currentTime 的区间索引
        var low = 0
        var high = cutRanges.count
        while low < high {
            let mid = (low + high) >> 1
            if cutRanges[mid].start <= currentTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        guard idx >= 0 else { return nil }

        var maxTarget: Double?
        if currentTime < cutRanges[idx].end - 0.015 {
            maxTarget = cutRanges[idx].end
        }
        // 仅当存在嵌套/重叠区间时向左回溯检查；对已归并的互不相交区间，首步即 O(1) 退出
        var j = idx - 1
        while j >= 0 && cutRanges[j].end >= cutRanges[j + 1].start {
            if currentTime < cutRanges[j].end - 0.015 {
                maxTarget = max(maxTarget ?? cutRanges[j].end, cutRanges[j].end)
            }
            j -= 1
        }
        return maxTarget
    }

    /// O(log N) 上界二分查找当前播放头命中的存活词汇 ID（严格按 start 有序，避免容差重叠导致不确定匹配）
    public static func findActiveWordID(
        at currentTime: Double,
        in activeSortedWords: [TranscriptWord]
    ) -> UUID? {
        guard !activeSortedWords.isEmpty else { return nil }
        // 找到最后一个 start <= currentTime 的词
        var low = 0
        var high = activeSortedWords.count
        while low < high {
            let mid = (low + high) >> 1
            if activeSortedWords[mid].start <= currentTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        guard idx >= 0 else { return nil }
        let w = activeSortedWords[idx]
        if currentTime <= w.end + 0.04 {
            return w.id
        }
        return nil
    }

    /// O(log N) 上界二分查找当前播放头命中的预览字幕文本
    public static func findActiveSubtitleText(
        at currentTime: Double,
        in cues: [SubtitleCue]
    ) -> String? {
        guard !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) >> 1
            if cues[mid].sourceStart - 0.04 <= currentTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        guard idx >= 0 else { return nil }
        let cue = cues[idx]
        if currentTime <= cue.sourceEnd + 0.08 {
            return cue.text
        }
        return nil
    }

    /// 将词流与静音胶囊流编排为具有出版物呼吸感的自然段落（使用 5ms 整型量化桶保证 Strict Weak Ordering）
    public static func buildManuscriptParagraphs(
        words: [TranscriptWord],
        silences: [SilenceGap]
    ) -> [ManuscriptParagraph] {
        var tokens: [ManuscriptToken] = words.map { .word($0) } + silences.map { .silence($0) }
        tokens.sort { lhs, rhs in
            let lb = Int64((lhs.startTime * 200.0).rounded())
            let rb = Int64((rhs.startTime * 200.0).rounded())
            if lb != rb { return lb < rb }
            let lRank = (lhs.isSilence ? 0 : 1)
            let rRank = (rhs.isSilence ? 0 : 1)
            if lRank != rRank { return lRank < rRank }
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        guard !tokens.isEmpty else { return [] }

        let sentenceEnders: Set<Character> = ["。", "？", "！", "?", "!"]
        var paragraphs: [ManuscriptParagraph] = []
        var currentTokens: [ManuscriptToken] = []
        var charAccum = 0

        func flushParagraph() {
            guard !currentTokens.isEmpty else { return }
            let firstWordStart = currentTokens.compactMap { token -> Double? in
                if case .word(let w) = token { return w.start }
                return nil
            }.first ?? currentTokens[0].startTime
            paragraphs.append(ManuscriptParagraph(startTime: firstWordStart, tokens: currentTokens))
            currentTokens.removeAll(keepingCapacity: true)
            charAccum = 0
        }

        for token in tokens {
            currentTokens.append(token)
            switch token {
            case .word(let w):
                charAccum += w.text.count
                if let lastChar = w.text.last, sentenceEnders.contains(lastChar), charAccum >= 32 {
                    flushParagraph()
                }
            case .silence(let s):
                if s.rawDuration >= 0.95 && charAccum >= 14 {
                    flushParagraph()
                }
            }
        }
        flushParagraph()

        return paragraphs
    }

    private static func buildPrefixMaxEnd(_ sortedWords: [TranscriptWord]) -> [Double] {
        var prefix: [Double] = []
        prefix.reserveCapacity(sortedWords.count)
        var runningMax: Double = -.infinity
        for w in sortedWords {
            if w.end > runningMax { runningMax = w.end }
            prefix.append(runningMax)
        }
        return prefix
    }

    /// 基于严格单调递增的 prefixMaxEnd 二分查找首个可能与 time 之后重叠的词下标
    private static func firstIndexWithPrefixMaxEndAfter(_ time: Double, prefixMaxEnd: [Double]) -> Int {
        var low = 0
        var high = prefixMaxEnd.count
        while low < high {
            let mid = (low + high) >> 1
            if prefixMaxEnd[mid] <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private static func containsKeptWord(
        in start: Double,
        end: Double,
        keptWords: [TranscriptWord],
        prefixMaxEnd: [Double]
    ) -> Bool {
        guard end > start, !keptWords.isEmpty else { return false }
        let idx = firstIndexWithPrefixMaxEndAfter(start, prefixMaxEnd: prefixMaxEnd)
        for k in idx..<keptWords.count {
            let kw = keptWords[k]
            if kw.start >= end { break }
            if kw.end > start { return true }
        }
        return false
    }
}
