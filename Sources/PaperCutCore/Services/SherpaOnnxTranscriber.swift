@preconcurrency import AVFoundation
import Foundation
import NaturalLanguage

/// 基于 `sherpa-onnx` 原生 `osx-arm64` 二进制的高精度离线语音转写器（统一驱动 SenseVoice 与 Whisper Large-v3-Turbo）
/// - 利用停顿谷底做 <=20s 人声分块（剔除纯静音死区、保留 200ms 前置余量防吞首字、彻底杜绝 Whisper 静音幻觉）
/// - 单进程批量传入分块 WAV，模型仅加载进内存 1 次，逐行读取 stdout JSON 实时回报进度并映射真实声学字级时间戳
public struct SherpaOnnxTranscriber: TranscriberProtocol {
    public let engineKind: SpeechEngineKind
    public let customModelsRoot: URL?

    public init(engineKind: SpeechEngineKind, customModelsRoot: URL? = nil) {
        self.engineKind = engineKind
        self.customModelsRoot = customModelsRoot
    }

    public func checkModelStatus() async -> ModelAvailabilityState {
        if ExternalModelManager.isEngineReady(engineKind, customRoot: customModelsRoot) {
            return .ready(localeIdentifier: engineKind.rawValue)
        }
        return .needsDownload(localeIdentifier: engineKind.rawValue)
    }

    public func downloadModel(onProgress: @Sendable @escaping (Double, String) -> Void) async throws {
        guard let authorizedRoot = ExternalModelManager.authorizedModelsRootDirectory(customOverride: customModelsRoot) else {
            throw PaperCutDomainError.externalModelNotInstalled(engineKind)
        }
        try await ExternalModelManager.downloadAndInstall(
            engine: engineKind,
            into: authorizedRoot,
            onProgress: onProgress
        )
    }

    public func transcribe(
        audioURL: URL,
        totalDuration: Double,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> [TranscriptWord] {
        guard let root = ExternalModelManager.authorizedModelsRootDirectory(customOverride: customModelsRoot),
              let runtime = ExternalModelManager.resolveRuntime(in: root),
              ExternalModelManager.isEngineReady(engineKind, customRoot: root) else {
            throw PaperCutDomainError.externalModelNotInstalled(engineKind)
        }

        try Task.checkCancellation()
        onProgress(0.03)

        let chunksDir = AudioWaveformExtractor.sessionTempDirectory()
            .appendingPathComponent("chunks_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: chunksDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: chunksDir)
        }

        // 1. 读取 16kHz 单声道 WAV，在自然停顿谷底切分为 <= 20s 连续语音块（跳过纯静音，保留 0.20s 前导余量防 CTC 吞首音）
        let chunks = try prepareSpeechChunks(from16kMonoWAV: audioURL, outputDirectory: chunksDir)
        guard !chunks.isEmpty else {
            throw PaperCutDomainError.emptyTranscriptionResult
        }

        onProgress(0.08)

        let threadCount = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))
        let baseArgs = try buildEngineArguments(rootURL: root, numThreads: threadCount)

        // 2. 单进程多文件流式批处理（每批最多 24 个分块，模型仅加载一次，stdout 每完成一块立即吐出一行 JSON）
        let batchSize = 24
        var allWords: [TranscriptWord] = []
        var completedChunks = 0

        var batchStart = 0
        while batchStart < chunks.count {
            try Task.checkCancellation()
            let batchEnd = min(chunks.count, batchStart + batchSize)
            let batchSlice = Array(chunks[batchStart..<batchEnd])
            let baseCompleted = completedChunks
            let totalChunkCount = chunks.count

            let batchWords = try await runSingleSherpaBatch(
                runtime: runtime,
                baseArgs: baseArgs,
                chunks: batchSlice
            ) { finishedInBatch in
                let currentTotal = baseCompleted + finishedInBatch
                let frac = 0.08 + 0.90 * (Double(currentTotal) / Double(totalChunkCount))
                onProgress(min(0.98, max(0.08, frac)))
            }
            allWords.append(contentsOf: batchWords)
            completedChunks += batchSlice.count
            batchStart = batchEnd
        }

        onProgress(1.0)
        let normalized = Self.normalizeChronology(allWords, maxDuration: totalDuration)
        if normalized.isEmpty {
            throw PaperCutDomainError.emptyTranscriptionResult
        }
        return normalized
    }

    // MARK: - 1. 声学静音引导的人声分块（零静音幻觉 + 防吞首字前导垫音）

    private struct AudioChunkSpec: Sendable {
        let wavURL: URL
        /// 该分块 WAV 第 0 帧（若含人工静音前垫则为负偏移修正后）对应的原片基准时间
        let timelineOriginSec: Double
        /// 分块内真实发声起点（相对于 WAV 开头）
        let speechOnsetInChunkSec: Double
        /// 分块内真实发声终点（相对于 WAV 开头）
        let speechOffsetInChunkSec: Double
        let chunkDurationSec: Double
    }

    private func prepareSpeechChunks(from16kMonoWAV wavURL: URL, outputDirectory: URL) throws -> [AudioChunkSpec] {
        let inFile = try AVAudioFile(forReading: wavURL)
        let format = inFile.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = Int(inFile.length)
        guard totalFrames > 320, sampleRate > 8_000 else { return [] }

        // 流式按 20ms 桶扫描声学能量（仅需固定 ~64KB 缓冲，避免 2 小时音频一次申请 460MB 内存）
        let binSamples = max(1, Int(sampleRate * 0.02))
        let expectedBins = (totalFrames + binSamples - 1) / binSamples
        var binRMSDB: [Float] = []
        binRMSDB.reserveCapacity(expectedBins)

        let readChunkCapacity: AVAudioFrameCount = 16_000
        guard let readBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readChunkCapacity) else {
            throw PaperCutDomainError.emptyOrCorruptedMedia
        }

        var actualFrames = 0
        var curBinSumSq: Double = 0
        var curBinCount = 0

        inFile.framePosition = 0
        while inFile.framePosition < inFile.length {
            try Task.checkCancellation()
            readBuf.frameLength = 0
            try inFile.read(into: readBuf, frameCount: readChunkCapacity)
            let count = Int(readBuf.frameLength)
            guard count > 0, let ptr = readBuf.floatChannelData?[0] else { break }
            actualFrames += count

            for i in 0..<count {
                let v = Double(ptr[i])
                curBinSumSq += v * v
                curBinCount += 1
                if curBinCount == binSamples {
                    let rms = sqrt(curBinSumSq / Double(binSamples))
                    binRMSDB.append(Float(20.0 * log10(max(rms, 1.0e-5))))
                    curBinSumSq = 0
                    curBinCount = 0
                }
            }
        }
        if curBinCount > 0 {
            let rms = sqrt(curBinSumSq / Double(curBinCount))
            binRMSDB.append(Float(20.0 * log10(max(rms, 1.0e-5))))
        }

        let binCount = binRMSDB.count
        guard actualFrames > 320, binCount > 0 else { return [] }

        // 动态底噪阈值：兼容小音量口播录音
        let sortedDB = binRMSDB.sorted()
        let peak90 = sortedDB[min(sortedDB.count - 1, Int(Double(sortedDB.count) * 0.90))]
        let voiceThreshold: Float = max(-46.0, min(-33.0, peak90 - 20.0))

        // 合并间隔 <= 0.36s（18 个桶）的连续发声段
        var activeSpans: [(startBin: Int, endBin: Int)] = []
        var bIdx = 0
        while bIdx < binCount {
            guard binRMSDB[bIdx] >= voiceThreshold else {
                bIdx += 1
                continue
            }
            let startB = bIdx
            var lastVoiceB = bIdx
            bIdx += 1
            while bIdx < binCount {
                if binRMSDB[bIdx] >= voiceThreshold {
                    lastVoiceB = bIdx
                } else if bIdx - lastVoiceB > 18 {
                    break
                }
                bIdx += 1
            }
            activeSpans.append((startB, lastVoiceB + 1))
        }

        if activeSpans.isEmpty {
            activeSpans = [(0, binCount)]
        }

        // 将相邻短语拼成 <= 16.5s 的最佳推理块；若单段连续无停顿超过 20s，在该段后半区局部最低分贝谷底软切分
        let maxChunkBins = Int(16.5 / 0.02)
        let hardSplitBins = Int(20.0 / 0.02)
        var finalSpans: [(startBin: Int, endBin: Int)] = []

        for span in activeSpans {
            var curStart = span.startBin
            while span.endBin - curStart > hardSplitBins {
                let searchLow = curStart + Int(11.0 / 0.02)
                let searchHigh = min(span.endBin - 10, curStart + Int(19.0 / 0.02))
                var bestValley = searchHigh
                var minDB: Float = 999
                if searchLow < searchHigh {
                    for k in searchLow...searchHigh where binRMSDB[k] < minDB {
                        minDB = binRMSDB[k]
                        bestValley = k
                    }
                }
                finalSpans.append((curStart, bestValley))
                curStart = bestValley
            }
            if let last = finalSpans.last,
               span.endBin - last.startBin <= maxChunkBins,
               span.startBin - last.endBin <= Int(0.85 / 0.02) {
                finalSpans[finalSpans.count - 1].endBin = span.endBin
            } else {
                finalSpans.append((curStart, span.endBin))
            }
        }

        // 写出带 220ms 前置静音保护的临时分块 WAV（若原片在 0.00s 立即开口，自动补 200ms 零采样防 CTC 首字丢失）
        let prePadFrames = Int(sampleRate * 0.22)
        let postPadFrames = Int(sampleRate * 0.22)
        var specs: [AudioChunkSpec] = []
        specs.reserveCapacity(finalSpans.count)

        for (idx, span) in finalSpans.enumerated() {
            let voiceStartFrame = max(0, span.startBin * binSamples)
            let voiceEndFrame = min(actualFrames, span.endBin * binSamples)
            guard voiceEndFrame > voiceStartFrame else { continue }

            let rawStartFrame = max(0, voiceStartFrame - prePadFrames)
            let rawEndFrame = min(actualFrames, voiceEndFrame + postPadFrames)
            let syntheticLeadZeros = max(0, prePadFrames - (voiceStartFrame - rawStartFrame))
            let copiedCount = rawEndFrame - rawStartFrame
            let totalOutFrames = syntheticLeadZeros + copiedCount

            guard let outBuf = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(totalOutFrames)
            ), let outPtr = outBuf.floatChannelData?[0] else {
                continue
            }
            outBuf.frameLength = AVAudioFrameCount(totalOutFrames)

            if syntheticLeadZeros > 0 {
                outPtr.initialize(repeating: 0, count: syntheticLeadZeros)
            }
            inFile.framePosition = AVAudioFramePosition(rawStartFrame)
            var remainingToCopy = copiedCount
            var writeOffset = syntheticLeadZeros
            while remainingToCopy > 0 {
                let step = min(Int(readChunkCapacity), remainingToCopy)
                readBuf.frameLength = 0
                try inFile.read(into: readBuf, frameCount: AVAudioFrameCount(step))
                let got = Int(readBuf.frameLength)
                guard got > 0, let srcPtr = readBuf.floatChannelData?[0] else { break }
                outPtr.advanced(by: writeOffset).update(from: srcPtr, count: got)
                writeOffset += got
                remainingToCopy -= got
            }
            if writeOffset < totalOutFrames {
                outPtr.advanced(by: writeOffset).initialize(repeating: 0, count: totalOutFrames - writeOffset)
            }

            let chunkURL = outputDirectory.appendingPathComponent(String(format: "chunk_%04d.wav", idx))
            let outFile = try AVAudioFile(
                forWriting: chunkURL,
                settings: format.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try outFile.write(from: outBuf)

            let timelineOrigin = (Double(rawStartFrame) - Double(syntheticLeadZeros)) / sampleRate
            let speechOnset = Double(syntheticLeadZeros + (voiceStartFrame - rawStartFrame)) / sampleRate
            let speechOffset = Double(syntheticLeadZeros + (voiceEndFrame - rawStartFrame)) / sampleRate
            let chunkDur = Double(totalOutFrames) / sampleRate

            specs.append(
                AudioChunkSpec(
                    wavURL: chunkURL,
                    timelineOriginSec: timelineOrigin,
                    speechOnsetInChunkSec: speechOnset,
                    speechOffsetInChunkSec: speechOffset,
                    chunkDurationSec: chunkDur
                )
            )
        }

        return specs
    }

    // MARK: - 2. 进程调用与流式 JSON 解析

    private func buildEngineArguments(rootURL: URL, numThreads: Int) throws -> [String] {
        switch engineKind {
        case .senseVoice:
            let dir = rootURL.appendingPathComponent(ExternalModelManager.senseVoiceFolderName, isDirectory: true)
            return [
                "--sense-voice-model=\(dir.appendingPathComponent("model.int8.onnx").path)",
                "--sense-voice-use-itn=1",
                "--sense-voice-language=auto",
                "--tokens=\(dir.appendingPathComponent("tokens.txt").path)",
                "--num-threads=\(numThreads)"
            ]
        case .whisperTurbo:
            let dir = rootURL.appendingPathComponent(ExternalModelManager.whisperTurboFolderName, isDirectory: true)
            return [
                "--model-type=whisper",
                "--whisper-encoder=\(dir.appendingPathComponent("turbo-encoder.int8.onnx").path)",
                "--whisper-decoder=\(dir.appendingPathComponent("turbo-decoder.int8.onnx").path)",
                "--whisper-language=zh",
                "--whisper-enable-segment-timestamps=1",
                "--tokens=\(dir.appendingPathComponent("turbo-tokens.txt").path)",
                "--num-threads=\(numThreads)"
            ]
        case .appleNative:
            throw PaperCutDomainError.externalModelInferenceFailed(reason: "内部路由错误：原生引擎不应进入 SherpaOnnx")
        }
    }

    private struct SherpaJSONLine: Decodable {
        let text: String?
        let tokens: [String]?
        let timestamps: [Double]?
        let segment_timestamps: [Double]?
        let segment_durations: [Double]?
    }

    private func runSingleSherpaBatch(
        runtime: ExternalModelManager.RuntimePaths,
        baseArgs: [String],
        chunks: [AudioChunkSpec],
        onChunkFinished: @Sendable @escaping (Int) -> Void
    ) async throws -> [TranscriptWord] {
        let proc = Process()
        proc.executableURL = runtime.cliBinaryURL
        proc.arguments = baseArgs + chunks.map(\.wavURL.path)

        var env = ProcessInfo.processInfo.environment
        let libPath = runtime.dylibDirectoryURL.path
        if let existing = env["DYLD_LIBRARY_PATH"], !existing.isEmpty {
            env["DYLD_LIBRARY_PATH"] = "\(libPath):\(existing)"
        } else {
            env["DYLD_LIBRARY_PATH"] = libPath
        }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let guardBox = SubprocessRunner.CancelGuard()

        return try await withTaskCancellationHandler {
            try guardBox.launch(proc)
            defer { guardBox.markFinished() }

            // 后台排空 stderr 防止长批次日志撑满 64KB 管道缓冲引起死锁
            let stderrTask = Task.detached(priority: .utility) {
                errPipe.fileHandleForReading.readDataToEndOfFile()
            }

            var parsedLines: [SherpaJSONLine] = []
            parsedLines.reserveCapacity(chunks.count)
            var wasCancelled = false

            do {
                for try await rawLine in outPipe.fileHandleForReading.bytes.lines {
                    if Task.isCancelled {
                        wasCancelled = true
                        guardBox.cancel()
                        break
                    }
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.first == "{", trimmed.last == "}",
                          let data = trimmed.data(using: .utf8),
                          let decoded = try? JSONDecoder().decode(SherpaJSONLine.self, from: data) else {
                        continue
                    }
                    parsedLines.append(decoded)
                    onChunkFinished(parsedLines.count)
                }
            } catch is CancellationError {
                wasCancelled = true
                guardBox.cancel()
            }

            let status = await SubprocessRunner.waitUntilExitAsync(proc)
            let errData = await stderrTask.value

            if wasCancelled || Task.isCancelled {
                throw CancellationError()
            }
            guard status == 0 else {
                let errLog = String(data: errData, encoding: .utf8) ?? "exit \(status)"
                throw PaperCutDomainError.externalModelInferenceFailed(reason: String(errLog.suffix(400)))
            }

            var batchWords: [TranscriptWord] = []
            for (idx, line) in parsedLines.enumerated() where idx < chunks.count {
                let chunkWords = Self.convertDecodedLineToWords(line: line, chunk: chunks[idx])
                batchWords.append(contentsOf: chunkWords)
            }
            return batchWords
        } onCancel: {
            guardBox.cancel()
        }
    }

    // MARK: - 3. 真实逐字声学时间戳 -> 自然词汇聚合（首尾严格绑定真实声学边界）

    private static func convertDecodedLineToWords(
        line: SherpaJSONLine,
        chunk: AudioChunkSpec
    ) -> [TranscriptWord] {
        let fullText = (line.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTokens = (line.tokens ?? []).map { $0.trimmingCharacters(in: .newlines) }
        guard !fullText.isEmpty || !rawTokens.isEmpty else { return [] }

        // 路径 A：SenseVoice 返回了与 tokens 一一对应的逐字声学起始时间戳 timestamps
        if let ts = line.timestamps, !ts.isEmpty, ts.count == rawTokens.count {
            return buildWordsFromTimedTokens(tokens: rawTokens, timestamps: ts, chunk: chunk)
        }

        // 路径 B：Whisper Turbo（利用 segment_timestamps / segment_durations 与 RMS 发声区间双重夹紧）
        let segStartLocal: Double = {
            if let segStarts = line.segment_timestamps, let first = segStarts.first {
                return max(chunk.speechOnsetInChunkSec, first)
            }
            return chunk.speechOnsetInChunkSec
        }()
        let segEndLocal: Double = {
            if let segStarts = line.segment_timestamps,
               let segDurs = line.segment_durations,
               !segStarts.isEmpty,
               segStarts.count == segDurs.count {
                let rawEnd = segStarts.last! + segDurs.last!
                return min(chunk.speechOffsetInChunkSec + 0.08, max(segStartLocal + 0.08, rawEnd))
            }
            return max(segStartLocal + 0.08, chunk.speechOffsetInChunkSec)
        }()

        let naturalTokens = AppleSpeechTranscriber.splitIntoNaturalTokens(
            fullText.isEmpty ? rawTokens.joined() : fullText
        )
        guard !naturalTokens.isEmpty else { return [] }

        let absStart = max(0, chunk.timelineOriginSec + segStartLocal)
        let absEnd = max(absStart + 0.04, chunk.timelineOriginSec + segEndLocal)
        let totalWeight = max(1, naturalTokens.reduce(0) { $0 + max(1, $1.count) })
        let span = absEnd - absStart

        var words: [TranscriptWord] = []
        var cursor = absStart
        for (i, tok) in naturalTokens.enumerated() {
            if AppleSpeechTranscriber.isPurePunctuation(tok), !words.isEmpty {
                words[words.count - 1].text += tok
                continue
            }
            let w = Double(max(1, tok.count))
            let dur = (i == naturalTokens.count - 1)
                ? max(0.02, absEnd - cursor)
                : span * (w / Double(totalWeight))
            let next = min(absEnd, cursor + dur)
            words.append(TranscriptWord(text: tok, start: cursor, end: max(cursor + 0.02, next)))
            cursor = next
        }
        return words
    }

    /// 将 SenseVoice 逐字 CTC 声学时间戳聚合成自然中英词组，保留每个词组的首字声学起点与末字真实声学终点
    private static func buildWordsFromTimedTokens(
        tokens: [String],
        timestamps: [Double],
        chunk: AudioChunkSpec
    ) -> [TranscriptWord] {
        struct CharTiming {
            let text: String
            let start: Double
            let end: Double
        }

        let maxSpeechEndAbs = max(0.04, chunk.timelineOriginSec + chunk.speechOffsetInChunkSec + 0.05)
        var charTimings: [CharTiming] = []
        charTimings.reserveCapacity(tokens.count)

        for idx in tokens.indices {
            let piece = tokens[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }

            let absStart = max(0, chunk.timelineOriginSec + timestamps[idx])
            let nextTokenStart: Double? = (idx + 1 < timestamps.count)
                ? max(absStart + 0.02, chunk.timelineOriginSec + timestamps[idx + 1])
                : nil
            // 单字发音自然跨度约 0.14~0.28s；若距下一字超过 0.32s 说明中间夹有气口停顿，立即截断绝不吞气口！
            let estimatedEnd: Double
            if let nextStart = nextTokenStart {
                estimatedEnd = min(nextStart, absStart + min(0.28, max(0.05, nextStart - absStart)))
            } else {
                estimatedEnd = min(maxSpeechEndAbs, absStart + 0.22)
            }
            charTimings.append(CharTiming(text: piece, start: absStart, end: max(absStart + 0.02, estimatedEnd)))
        }

        guard !charTimings.isEmpty else { return [] }

        // 先分离纯标点并吸附，再用 NLTokenizer 对连续汉字分组，同时精确映射回 charTimings 的起止声学时间
        var joinedChars: [Character] = []
        var charToTimingIndex: [Int] = []

        for (tIdx, ct) in charTimings.enumerated() {
            if let prevChar = joinedChars.last,
               let firstCurr = ct.text.first,
               SubtitleFormatter.needsSpaceBetween(String(prevChar), and: String(firstCurr)) {
                joinedChars.append(" ")
                charToTimingIndex.append(tIdx)
            }
            for ch in ct.text {
                joinedChars.append(ch)
                charToTimingIndex.append(tIdx)
            }
        }

        let reconstructed = String(joinedChars)
        let wordStrings = AppleSpeechTranscriber.splitIntoNaturalTokens(reconstructed)
        guard wordStrings.count > 1 else {
            return [
                TranscriptWord(
                    text: reconstructed,
                    start: charTimings.first!.start,
                    end: charTimings.last!.end
                )
            ]
        }

        var output: [TranscriptWord] = []
        var scanPos = 0

        for wordStr in wordStrings {
            while scanPos < joinedChars.count && joinedChars[scanPos].isWhitespace {
                scanPos += 1
            }
            guard scanPos < joinedChars.count else { break }

            if AppleSpeechTranscriber.isPurePunctuation(wordStr), !output.isEmpty {
                output[output.count - 1].text += wordStr
                scanPos = min(joinedChars.count, scanPos + wordStr.count)
                continue
            }

            let firstCharPos = scanPos
            var matchedLen = 0
            for ch in wordStr {
                if scanPos < joinedChars.count && joinedChars[scanPos] == ch {
                    scanPos += 1
                    matchedLen += 1
                } else if ch.isWhitespace {
                    continue
                }
            }
            let lastCharPos = min(charToTimingIndex.count - 1, max(firstCharPos, scanPos - 1))
            let startTiming = charTimings[charToTimingIndex[min(firstCharPos, charToTimingIndex.count - 1)]]
            let endTiming = charTimings[charToTimingIndex[lastCharPos]]

            // 若词尾带标点，终点取最后一个非标点发声字的 end，防止句末标点拉长吞掉后续静音切点
            var vocalLastPos = lastCharPos
            while vocalLastPos > firstCharPos,
                  AppleSpeechTranscriber.isPurePunctuation(String(joinedChars[vocalLastPos])) {
                vocalLastPos -= 1
            }
            let vocalEndTiming = charTimings[charToTimingIndex[vocalLastPos]]

            let wordStart = startTiming.start
            let wordEnd = max(wordStart + 0.02, min(endTiming.end, vocalEndTiming.end))
            output.append(TranscriptWord(text: wordStr, start: wordStart, end: wordEnd))
        }

        return output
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
            w.end = min(max(w.start + 0.015, w.end), max(w.start + 0.015, upper))
            result.append(w)
        }
        return result
    }
}
