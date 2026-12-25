import Foundation

/// 逐字稿全局查找替换引擎（支持不区分大小写、跨相邻词中英混排短语匹配、替换为空串时自动转为软删除切点）
public enum TranscriptReplacer {
    public struct ReplaceOutcome: Sendable, Equatable {
        public let updatedWords: [TranscriptWord]
        public let hitCount: Int

        public init(updatedWords: [TranscriptWord], hitCount: Int) {
            self.updatedWords = updatedWords
            self.hitCount = hitCount
        }
    }

    public static func replaceAll(
        in words: [TranscriptWord],
        find rawTarget: String,
        replace rawReplacement: String
    ) -> ReplaceOutcome {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !words.isEmpty else {
            return ReplaceOutcome(updatedWords: words, hitCount: 0)
        }
        let replacement = rawReplacement.trimmingCharacters(in: .newlines)

        var updatedWords = words
        var hits = 0
        var touchedInPass1 = Set<Int>()

        // 通道 1：单 token 内不区分大小写匹配
        for idx in updatedWords.indices where !updatedWords[idx].isDeleted {
            let original = updatedWords[idx].text
            if original.range(of: target, options: [.caseInsensitive]) != nil {
                let replaced = original.replacingOccurrences(
                    of: target,
                    with: replacement,
                    options: [.caseInsensitive]
                ).trimmingCharacters(in: .whitespaces)

                if replaced.isEmpty {
                    // 替换为空串 = 批量软删该口癖词，并明确标注 .manual 防止后续开关自动清洗时被误恢复
                    updatedWords[idx].isDeleted = true
                    updatedWords[idx].deletionReason = .manual
                    touchedInPass1.insert(idx)
                    hits += 1
                } else if replaced != original {
                    updatedWords[idx].text = replaced
                    touchedInPass1.insert(idx)
                    hits += 1
                }
            }
        }

        // 通道 2：跨相邻存活词滑动窗口匹配（排除通道 1 已修改过的词，杜绝 "SwiftUI" -> "SwiftUI 6" 被二次膨胀）
        let activeIndices = updatedWords.indices.filter { !updatedWords[$0].isDeleted }
        var pos = 0
        let dropMarker = "__PAPERCUT_MERGED_DROP__"

        while pos < activeIndices.count {
            if touchedInPass1.contains(activeIndices[pos]) {
                pos += 1
                continue
            }
            var matchedWindowEnd: Int?
            var windowTokens: [String] = []

            for endPos in pos..<min(activeIndices.count, pos + 8) {
                if touchedInPass1.contains(activeIndices[endPos]) { break }
                // 严禁跨越中间已删词或长停顿合并，防止把被删废话重新「吸」回存活时间区间
                if endPos > pos {
                    let prevReal = activeIndices[endPos - 1]
                    let currReal = activeIndices[endPos]
                    if currReal != prevReal + 1 { break }
                    if updatedWords[currReal].start - updatedWords[prevReal].end > 0.45 { break }
                }
                windowTokens.append(updatedWords[activeIndices[endPos]].text)
                guard endPos > pos else { continue }

                let joinedWithLatinSpace = SubtitleFormatter.joinTokensPreservingLatinSpacing(windowTokens)
                let joinedCompact = windowTokens.joined()

                let hitLatin = joinedWithLatinSpace.range(of: target, options: [.caseInsensitive]) != nil
                let hitCompact = joinedCompact.range(of: target, options: [.caseInsensitive]) != nil

                if hitLatin || hitCompact {
                    // 极小窗口不变量：去掉首词 windowTokens[0] 后必须不再包含 target，否则说明 target 真正起点在更靠后的 pos，绝不吞并前导无辜词
                    let tailTokens = Array(windowTokens.dropFirst())
                    let tailLatin = SubtitleFormatter.joinTokensPreservingLatinSpacing(tailTokens)
                    let tailCompact = tailTokens.joined()
                    let tailStillContains = tailLatin.range(of: target, options: [.caseInsensitive]) != nil
                        || tailCompact.range(of: target, options: [.caseInsensitive]) != nil
                    if !tailStillContains {
                        matchedWindowEnd = endPos
                    }
                    break
                }
                if joinedCompact.count > target.count + 6 { break }
            }

            if let endPos = matchedWindowEnd {
                let sliceTokens = (pos...endPos).map { updatedWords[activeIndices[$0]].text }
                let joinedSource = SubtitleFormatter.joinTokensPreservingLatinSpacing(sliceTokens)
                let baseString = (joinedSource.range(of: target, options: [.caseInsensitive]) != nil)
                    ? joinedSource
                    : sliceTokens.joined()
                let replaced = baseString.replacingOccurrences(
                    of: target,
                    with: replacement,
                    options: [.caseInsensitive]
                ).trimmingCharacters(in: .whitespaces)

                if replaced.isEmpty {
                    for k in pos...endPos {
                        updatedWords[activeIndices[k]].isDeleted = true
                        updatedWords[activeIndices[k]].deletionReason = .manual
                    }
                } else {
                    let firstRealIdx = activeIndices[pos]
                    let lastRealIdx = activeIndices[endPos]
                    updatedWords[firstRealIdx].text = replaced
                    updatedWords[firstRealIdx].end = updatedWords[lastRealIdx].end
                    updatedWords[firstRealIdx].manualLineBreakAfter = updatedWords[lastRealIdx].manualLineBreakAfter
                    for k in (pos + 1)...endPos {
                        updatedWords[activeIndices[k]].text = dropMarker
                        updatedWords[activeIndices[k]].isDeleted = true
                    }
                }
                hits += 1
                pos = endPos + 1
            } else {
                pos += 1
            }
        }

        updatedWords.removeAll { $0.text == dropMarker }
        return ReplaceOutcome(updatedWords: updatedWords, hitCount: hits)
    }
}
