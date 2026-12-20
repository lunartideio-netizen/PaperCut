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
        let sortedWords = words.sorted { $0.start < $1.start }
        let keptWords = sortedWords.filter { !$0.isDeleted }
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

        // 2. 收集开启状态的静音切除区间：用存活词做区间差集（宽静音中间夹有存活短词时，精准劈为词前与词后两段切点）
        for gap in silences where gap.isCut && gap.cutDuration >= 0.04 {
            let initial = TimeIntervalRange(start: gap.effectiveStart, end: gap.effectiveEnd).clamped(to: totalDuration)
            guard initial.duration >= 0.04 else { continue }

            var pieces: [TimeIntervalRange] = [initial]
            let startIdx = firstWordEndingAfter(initial.start, in: keptWords)

            for kIdx in startIdx..<keptWords.count {
                let kw = keptWords[kIdx]
                if kw.start >= initial.end { break }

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

        // 3. 排序并合并重叠或间距 <= 30ms（不足 1 帧）的切点
        let sortedCuts = rawCuts
            .filter { $0.duration >= 0.02 }
            .sorted { $0.start < $1.start }

        guard var current = sortedCuts.first else { return [] }
        var merged: [TimeIntervalRange] = []

        for next in sortedCuts.dropFirst() {
            if next.start <= current.end + 0.03 {
                current.end = max(current.end, next.end)
            } else {
                merged.append(current)
                current = next
            }
        }
        merged.append(current)
        return merged
    }

    /// 计算保留区间（Keep Ranges），直接驱动导出切片与新时间码计算
    public static func computeKeepRanges(
        totalDuration: Double,
        cutRanges: [TimeIntervalRange]
    ) -> [TimeIntervalRange] {
        guard totalDuration > 0 else { return [] }
        guard !cutRanges.isEmpty else {
            return [TimeIntervalRange(start: 0, end: totalDuration)]
        }

        var keeps: [TimeIntervalRange] = []
        var cursor: Double = 0

        for cut in cutRanges {
            let clamped = cut.clamped(to: totalDuration)
            if clamped.start - cursor >= 0.035 {
                keeps.append(TimeIntervalRange(start: cursor, end: clamped.start))
            }
            cursor = max(cursor, clamped.end)
        }

        if totalDuration - cursor >= 0.035 {
            keeps.append(TimeIntervalRange(start: cursor, end: totalDuration))
        }

        return keeps
    }

    /// 将原片时间点映射到粗剪新成片上的时间点
    public static func remapToExportTime(
        _ sourceTime: Double,
        keepRanges: [TimeIntervalRange]
    ) -> Double {
        let t = max(0, sourceTime)
        var accumulated: Double = 0

        for range in keepRanges {
            if t < range.start {
                return accumulated
            }
            if t <= range.end {
                return accumulated + (t - range.start)
            }
            accumulated += range.duration
        }
        return accumulated
    }

    /// 导出成片预计总时长
    public static func totalKeptDuration(_ keepRanges: [TimeIntervalRange]) -> Double {
        keepRanges.reduce(0) { $0 + $1.duration }
    }

    /// O(log N) 二分查找实时预览跳过目标：若当前播放头落入被切区间，返回应跳往的保留起点
    public static func skipTargetIfInCut(
        currentTime: Double,
        cutRanges: [TimeIntervalRange]
    ) -> Double? {
        guard !cutRanges.isEmpty else { return nil }
        var low = 0
        var high = cutRanges.count - 1

        while low <= high {
            let mid = (low + high) >> 1
            let cut = cutRanges[mid]
            if currentTime < cut.start {
                high = mid - 1
            } else if currentTime >= cut.end - 0.015 {
                low = mid + 1
            } else {
                return cut.end
            }
        }
        return nil
    }

    /// O(log N) 二分查找当前播放头命中的存活词汇 ID（供 60Hz 播放观察者零开销高亮）
    public static func findActiveWordID(
        at currentTime: Double,
        in activeSortedWords: [TranscriptWord]
    ) -> UUID? {
        guard !activeSortedWords.isEmpty else { return nil }
        var low = 0
        var high = activeSortedWords.count - 1

        while low <= high {
            let mid = (low + high) >> 1
            let w = activeSortedWords[mid]
            if currentTime < w.start {
                high = mid - 1
            } else if currentTime > w.end + 0.04 {
                low = mid + 1
            } else {
                return w.id
            }
        }
        return nil
    }

    /// O(log N) 二分查找当前播放头命中的预览字幕文本
    public static func findActiveSubtitleText(
        at currentTime: Double,
        in cues: [SubtitleCue]
    ) -> String? {
        guard !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1

        while low <= high {
            let mid = (low + high) >> 1
            let cue = cues[mid]
            if currentTime < cue.sourceStart - 0.04 {
                high = mid - 1
            } else if currentTime > cue.sourceEnd + 0.08 {
                low = mid + 1
            } else {
                return cue.text
            }
        }
        return nil
    }

    /// 将词流与静音胶囊流编排为具有出版物呼吸感的自然段落
    public static func buildManuscriptParagraphs(
        words: [TranscriptWord],
        silences: [SilenceGap]
    ) -> [ManuscriptParagraph] {
        var tokens: [ManuscriptToken] = words.map { .word($0) } + silences.map { .silence($0) }
        tokens.sort {
            if abs($0.startTime - $1.startTime) > 0.005 {
                return $0.startTime < $1.startTime
            }
            switch ($0, $1) {
            case (.silence, .word): return true
            default: return false
            }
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

    private static func firstWordEndingAfter(_ time: Double, in sortedWords: [TranscriptWord]) -> Int {
        var low = 0
        var high = sortedWords.count
        while low < high {
            let mid = (low + high) >> 1
            if sortedWords[mid].end <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}
