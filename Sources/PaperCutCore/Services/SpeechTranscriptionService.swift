import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import NaturalLanguage
import Speech

/// 离线语音模型就绪状态机（驱动顶部引导条、进度条与人话错误提示）
public enum ModelAvailabilityState: Sendable, Equatable {
    case checking
    case ready(localeIdentifier: String)
    case needsDownload(localeIdentifier: String)
    case downloading(progress: Double, statusText: String)
    case unavailable(PaperCutUserError)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// 可插拔转写引擎协议（支持 macOS 26 原生 SpeechAnalyzer、SenseVoice 极速口播版与 Whisper Large-v3-Turbo）
public protocol TranscriberProtocol: Sendable {
    func checkModelStatus() async -> ModelAvailabilityState
    func downloadModel(onProgress: @Sendable @escaping (Double, String) -> Void) async throws
    func transcribe(
        audioURL: URL,
        totalDuration: Double,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> [TranscriptWord]
}

/// 按所选引擎档位构建对应本地离线转写器实例
public enum SpeechTranscriberFactory {
    public static func make(
        for kind: SpeechEngineKind,
        customModelsRoot: URL? = nil
    ) -> any TranscriberProtocol {
        switch kind {
        case .appleNative:
            return AppleSpeechTranscriber()
        case .senseVoice, .whisperTurbo:
            return SherpaOnnxTranscriber(engineKind: kind, customModelsRoot: customModelsRoot)
        }
    }
}

/// 基于 macOS 26 原生 SpeechAnalyzer + SpeechTranscriber 的零体积本地语音引擎
public struct AppleSpeechTranscriber: TranscriberProtocol {
    private static let candidateLocaleIDs = ["zh_CN", "zh-Hans-CN", "zh-Hans", "zh_HK"]

    public init() {}

    // MARK: - 1. 模型缺失检测

    public func checkModelStatus() async -> ModelAvailabilityState {
        guard SpeechTranscriber.isAvailable else {
            return .unavailable(
                ErrorHumanizer.map(PaperCutDomainError.speechTranscriberUnavailable, context: .modelCheck)
            )
        }

        guard let supportedLocale = await resolveChineseLocale() else {
            return .unavailable(
                ErrorHumanizer.map(PaperCutDomainError.unsupportedChineseLocale, context: .modelCheck)
            )
        }

        let transcriber = makeTranscriber(locale: supportedLocale)
        let status = await AssetInventory.status(forModules: [transcriber])

        switch status {
        case .installed:
            return .ready(localeIdentifier: supportedLocale.identifier)
        case .downloading:
            return .downloading(progress: 0.35, statusText: "系统正在后台下载中文离线语音包…")
        case .supported:
            do {
                if let _ = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    return .needsDownload(localeIdentifier: supportedLocale.identifier)
                } else {
                    return .ready(localeIdentifier: supportedLocale.identifier)
                }
            } catch {
                return .unavailable(ErrorHumanizer.map(error, context: .modelCheck))
            }
        case .unsupported:
            return .unavailable(
                ErrorHumanizer.map(PaperCutDomainError.unsupportedChineseLocale, context: .modelCheck)
            )
        @unknown default:
            return .needsDownload(localeIdentifier: supportedLocale.identifier)
        }
    }

    // MARK: - 2. 离线语音包下载与实时进度回调

    public func downloadModel(onProgress: @Sendable @escaping (Double, String) -> Void) async throws {
        guard SpeechTranscriber.isAvailable else {
            throw PaperCutDomainError.speechTranscriberUnavailable
        }
        guard let supportedLocale = await resolveChineseLocale() else {
            throw PaperCutDomainError.unsupportedChineseLocale
        }

        let createdReservation = try await reserveLocaleIfNeeded(supportedLocale)
        defer {
            if createdReservation {
                Task { _ = await AssetInventory.release(reservedLocale: supportedLocale) }
            }
        }
        let transcriber = makeTranscriber(locale: supportedLocale)

        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
            onProgress(1.0, "中文离线语音包已就绪")
            return
        }

        onProgress(0.02, "正在连接苹果服务器获取中文离线语音包…")

        let pollTask = Task {
            while !Task.isCancelled {
                let fraction = max(0.02, min(0.99, request.progress.fractionCompleted))
                let extra = request.progress.localizedAdditionalDescription
                let percent = Int((fraction * 100).rounded())
                let desc = (extra?.isEmpty == false)
                    ? "正在下载中文离线语音包（\(percent)% · \(extra!)）"
                    : "正在下载中文离线语音包（\(percent)%）…"
                onProgress(fraction, desc)
                try? await Task.sleep(for: .milliseconds(160))
            }
        }
        defer { pollTask.cancel() }

        let progressCancelBox = ProgressCancelBox(progress: request.progress)
        try await withTaskCancellationHandler {
            try await request.downloadAndInstall()
        } onCancel: {
            progressCancelBox.cancel()
        }
        onProgress(1.0, "中文离线语音包安装完成，全程可断网使用")
    }

    // MARK: - 3. 带词级时间戳的本地离线转写

    public func transcribe(
        audioURL: URL,
        totalDuration: Double,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> [TranscriptWord] {
        guard SpeechTranscriber.isAvailable else {
            throw PaperCutDomainError.speechTranscriberUnavailable
        }
        guard let supportedLocale = await resolveChineseLocale() else {
            throw PaperCutDomainError.unsupportedChineseLocale
        }

        let createdReservation = try await reserveLocaleIfNeeded(supportedLocale)
        defer {
            if createdReservation {
                Task { _ = await AssetInventory.release(reservedLocale: supportedLocale) }
            }
        }
        let transcriber = makeTranscriber(locale: supportedLocale)

        // 转写前确认模型确实已就绪，缺失则立即转入模型下载引导而非硬崩
        let status = await AssetInventory.status(forModules: [transcriber])
        if status != .installed {
            if let _ = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                throw PaperCutDomainError.modelNotInstalled
            }
        }

        let audioFile = try AVAudioFile(forReading: audioURL)
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .whileInUse)
        )

        onProgress(0.02)

        let rawWords: [TranscriptWord] = try await withTaskCancellationHandler {
            async let collected: [TranscriptWord] = {
                var allWords: [TranscriptWord] = []
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    guard result.isFinal else { continue }
                    let segmentWords = Self.extractGranularWords(from: result)
                    allWords.append(contentsOf: segmentWords)

                    if totalDuration > 0 {
                        let endSeconds = result.range.end.seconds
                        if endSeconds.isFinite && endSeconds > 0 {
                            onProgress(min(0.98, max(0.03, endSeconds / totalDuration)))
                        }
                    }
                }
                return allWords
            }()

            do {
                if let lastTime = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: lastTime)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
            } catch {
                await analyzer.cancelAndFinishNow()
                _ = try? await collected
                throw error
            }

            return try await collected
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }

        onProgress(1.0)

        let cleaned = Self.normalizeChronology(rawWords, maxDuration: totalDuration)
        if cleaned.isEmpty {
            throw PaperCutDomainError.emptyTranscriptionResult
        }
        return cleaned
    }

    // MARK: - Helpers

    private func resolveChineseLocale() async -> Locale? {
        for id in Self.candidateLocaleIDs {
            if let match = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: id)) {
                return match
            }
        }
        let all = await SpeechTranscriber.supportedLocales
        return all.first { $0.language.languageCode?.identifier == "zh" }
    }

    private func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        var preset = SpeechTranscriber.Preset.transcription
        preset.attributeOptions.insert(.audioTimeRange)
        preset.attributeOptions.insert(.transcriptionConfidence)
        return SpeechTranscriber(locale: locale, preset: preset)
    }

    /// 仅记录并释放本次调用新建的 locale 槽位，绝不强删其他功能已保留的语言槽位
    private func reserveLocaleIfNeeded(_ locale: Locale) async throws -> Bool {
        let reserved = await AssetInventory.reservedLocales
        if reserved.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            return false
        }
        return try await AssetInventory.reserve(locale: locale)
    }

    /// 从 AttributedString runs 中提取精细中文词汇 + 标点与精确起止时间
    private static func extractGranularWords(from result: SpeechTranscriber.Result) -> [TranscriptWord] {
        let attributed = result.text
        let fallbackStart = max(0, result.range.start.seconds.isFinite ? result.range.start.seconds : 0)
        let fallbackDuration = max(0.05, result.range.duration.seconds.isFinite ? result.range.duration.seconds : 0.2)

        struct RawRunSlice {
            let text: String
            let start: Double
            let end: Double
            let confidence: Double?
        }

        var slices: [RawRunSlice] = []
        for run in attributed.runs {
            let text = String(attributed[run.range].characters)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let confidence = run.transcriptionConfidence
            if let timeRange = run.audioTimeRange,
               timeRange.start.seconds.isFinite,
               timeRange.duration.seconds.isFinite {
                let s = max(0, timeRange.start.seconds)
                let e = max(s + 0.02, s + max(0.02, timeRange.duration.seconds))
                slices.append(RawRunSlice(text: text, start: s, end: e, confidence: confidence))
            } else {
                slices.append(
                    RawRunSlice(
                        text: text,
                        start: fallbackStart,
                        end: fallbackStart + fallbackDuration,
                        confidence: confidence
                    )
                )
            }
        }

        // 对超长连续中文串用 NLTokenizer 细分为自然词组；纯标点 run 直接吸附到前一个词尾且不拉长其音频结束时间（防止标点跨静音吞掉气口切点）
        var output: [TranscriptWord] = []
        for slice in slices {
            let trimmedSlice = slice.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSlice.isEmpty else { continue }

            if isPurePunctuation(trimmedSlice) {
                if !output.isEmpty {
                    output[output.count - 1].text += trimmedSlice
                }
                continue
            }

            let subTokens = splitIntoNaturalTokens(trimmedSlice)
            guard subTokens.count > 1 else {
                output.append(
                    TranscriptWord(
                        text: trimmedSlice,
                        start: slice.start,
                        end: slice.end,
                        confidence: slice.confidence
                    )
                )
                continue
            }

            let totalWeight = max(1, subTokens.reduce(0) { acc, tok in
                acc + (isPurePunctuation(tok) ? 0 : max(1, tok.count))
            })
            let lastSpokenIndex = subTokens.lastIndex { !isPurePunctuation($0) } ?? (subTokens.count - 1)
            let span = max(0.02, slice.end - slice.start)
            var cursor = slice.start

            for (i, token) in subTokens.enumerated() {
                if isPurePunctuation(token), !output.isEmpty {
                    output[output.count - 1].text += token
                    continue
                }
                let weight = Double(max(1, token.count))
                let pieceDuration = (i == lastSpokenIndex)
                    ? max(0.01, slice.end - cursor)
                    : span * (weight / Double(totalWeight))
                let nextCursor = min(slice.end, cursor + pieceDuration)
                output.append(
                    TranscriptWord(
                        text: token,
                        start: cursor,
                        end: max(cursor + 0.01, nextCursor),
                        confidence: slice.confidence
                    )
                )
                cursor = nextCursor
            }
        }

        return output
    }

    internal static func isPurePunctuation(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            CharacterSet.punctuationCharacters.contains(scalar)
                || CharacterSet.symbols.contains(scalar)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    /// 使用系统 NLTokenizer 按词切分，并将紧跟其后的标点吸附到前一个词上（保护 3.0 / don't 等英文数字内部连接符不碎裂）
    public static func splitIntoNaturalTokens(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 2 else { return trimmed.isEmpty ? [] : [trimmed] }

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = trimmed
        let wordRanges = tokenizer.tokens(for: trimmed.startIndex..<trimmed.endIndex)
        guard wordRanges.count > 1 else { return [trimmed] }

        // 合并英文/数字内部紧贴无空格的 '.' / '-' / '_' / '\''（如 "3.0"、"v2.5"、"don't"、"FCP-XML"）
        let inlineConnectors: Set<Character> = [".", "-", "_", "'", "’"]
        var mergedRanges: [Range<String.Index>] = [wordRanges[0]]

        for idx in 1..<wordRanges.count {
            let prev = mergedRanges[mergedRanges.count - 1]
            let curr = wordRanges[idx]
            let bridge = String(trimmed[prev.upperBound..<curr.lowerBound])
            if bridge.count == 1,
               let bridgeChar = bridge.first,
               inlineConnectors.contains(bridgeChar),
               let leftChar = trimmed[prev].last,
               let rightChar = trimmed[curr].first,
               leftChar.isASCII && rightChar.isASCII {
                mergedRanges[mergedRanges.count - 1] = prev.lowerBound..<curr.upperBound
            } else {
                mergedRanges.append(curr)
            }
        }

        guard mergedRanges.count > 1 else { return [trimmed] }

        var tokens: [String] = []
        for idx in mergedRanges.indices {
            let start = (idx == 0) ? trimmed.startIndex : mergedRanges[idx].lowerBound
            let end = (idx + 1 < mergedRanges.count) ? mergedRanges[idx + 1].lowerBound : trimmed.endIndex
            let piece = String(trimmed[start..<end]).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty {
                tokens.append(piece)
            }
        }
        return tokens.isEmpty ? [trimmed] : tokens
    }

    private static func normalizeChronology(_ words: [TranscriptWord], maxDuration: Double) -> [TranscriptWord] {
        guard !words.isEmpty else { return [] }
        let sorted = words.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }
        let upper = maxDuration > 0 ? maxDuration : (sorted.last?.end ?? 0)
        var result: [TranscriptWord] = []
        result.reserveCapacity(sorted.count)

        for var w in sorted {
            w.start = min(max(0, w.start), upper)
            w.end = min(max(w.start + 0.01, w.end), max(w.start + 0.01, upper))
            result.append(w)
        }
        return result
    }
}

private final class ProgressCancelBox: @unchecked Sendable {
    private let progress: Progress
    init(progress: Progress) { self.progress = progress }
    func cancel() { progress.cancel() }
}
