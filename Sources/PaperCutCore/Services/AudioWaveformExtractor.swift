import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import UniformTypeIdentifiers

/// 提取好的音频与波形产物（零常驻缓存：统一落在临时会话目录，随切随删）
public struct ExtractedAudioPayload: Sendable {
    public let metadata: MediaMetadata
    public let mono16kWAVURL: URL
    public let waveform: WaveformEnvelope

    public init(metadata: MediaMetadata, mono16kWAVURL: URL, waveform: WaveformEnvelope) {
        self.metadata = metadata
        self.mono16kWAVURL = mono16kWAVURL
        self.waveform = waveform
    }
}

public enum AudioWaveformExtractor {
    private static let tempFolderName = "PaperCutSessionTemp"
    private static let targetSampleRate: Double = 16_000
    /// 50 Hz 波形采样桶（每 20ms 一个点，兼顾高精度静音检测与 120fps Canvas 绘制）
    private static let binDuration: Double = 0.02
    private static let samplesPerBin: Int = Int(targetSampleRate * binDuration) // 320

    private static let allowedExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "flv", "avi", "webm", "ts",
        "m4a", "wav", "mp3", "aac", "aiff", "aif", "caf", "flac"
    ]

    /// 校验拖入或选择的 URL 是否为合法单个音视频文件（拦截文件夹与图片/文档）
    public static func validateMediaFileURL(_ url: URL) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw PaperCutDomainError.emptyOrCorruptedMedia
        }
        if isDir.boolValue {
            throw PaperCutDomainError.cannotImportDirectory
        }

        let ext = url.pathExtension.lowercased()
        if allowedExtensions.contains(ext) {
            return
        }
        if let utType = UTType(filenameExtension: ext),
           utType.conforms(to: .audiovisualContent) || utType.conforms(to: .audio) || utType.conforms(to: .movie) {
            return
        }
        throw PaperCutDomainError.unsupportedFileType(ext)
    }

    /// 清理当前会话的临时抽音轨目录（导入新素材前调用；保留正在被读取的内置演示片直到退出）
    public static func cleanupSessionTempDirectory() {
        try? FileManager.default.removeItem(at: sessionTempDirectory())
    }

    /// 彻底清理所有临时文件（含抽音轨缓存与内置 14 秒测试片目录，退出 App 与测试结束时调用）
    public static func cleanupTemporaryFiles() {
        cleanupSessionTempDirectory()
        DemoSampleGenerator.cleanupDemoDirectory()
    }

    public static func sessionTempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(tempFolderName, isDirectory: true)
    }

    /// 按会话隔离清理单个临时 WAV 所在子目录（避免并发取消误删新导入会话的音轨）
    public static func cleanupSessionDirectory(containing wavURL: URL?) {
        guard let wavURL else { return }
        let parent = wavURL.deletingLastPathComponent()
        let rootPath = sessionTempDirectory().standardizedFileURL.path
        let parentPath = parent.standardizedFileURL.path
        if parentPath.hasPrefix(rootPath + "/") {
            try? FileManager.default.removeItem(at: parent)
        } else {
            try? FileManager.default.removeItem(at: wavURL)
        }
    }

    /// 解析媒体元数据、流式抽取 16kHz 单声道 WAV 并单遍生成 50Hz 波形与分贝包络
    public static func extract(from sourceURL: URL) async throws -> ExtractedAudioPayload {
        try validateMediaFileURL(sourceURL)
        try Task.checkCancellation()

        // 每次导入使用独立会话子目录，杜绝取消旧任务时误删新任务的 WAV
        let sessionDir = sessionTempDirectory().appendingPathComponent("session_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let wavURL = sessionDir.appendingPathComponent("extracted.wav")

        do {
            let asset = AVURLAsset(url: sourceURL)
            let cmDuration = try await asset.load(.duration)
            let duration = cmDuration.seconds
            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []

            // 若原生 AVFoundation 未识别出音轨或容器不支持（如 MKV / FLV / WebM），走 FFmpeg + FFprobe 完整探测兜底
            if audioTracks.isEmpty || !duration.isFinite || duration <= 0.05 {
                do {
                    return try await extractViaFFmpegFallback(
                        sourceURL: sourceURL,
                        wavURL: wavURL,
                        fallbackDuration: duration.isFinite ? duration : 0
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw audioTracks.isEmpty ? PaperCutDomainError.noAudioTrack : PaperCutDomainError.emptyOrCorruptedMedia
                }
            }

            var naturalSize: CGSize = .zero
            var frameRate: Double = 30.0
            if let videoTrack = videoTracks.first {
                let rawSize = try await videoTrack.load(.naturalSize)
                let transform = try await videoTrack.load(.preferredTransform)
                let transformed = rawSize.applying(transform)
                naturalSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                let nominalFPS = try await videoTrack.load(.nominalFrameRate)
                if nominalFPS.isFinite && nominalFPS > 0 && nominalFPS <= 240 {
                    frameRate = Double(nominalFPS)
                }
            }

            let audioTrackStartOffset = (try? await audioTracks[0].load(.timeRange).start.seconds) ?? 0
            let safeStartOffset = (audioTrackStartOffset.isFinite && audioTrackStartOffset > 0.01 && audioTrackStartOffset < duration)
                ? audioTrackStartOffset
                : 0

            let metadata = MediaMetadata(
                url: sourceURL,
                duration: duration,
                naturalSize: naturalSize,
                frameRate: frameRate,
                hasVideoTrack: !videoTracks.isEmpty,
                hasAudioTrack: true
            )

            do {
                let waveform = try streamDecodeToWAVAndEnvelope(
                    asset: asset,
                    audioTrack: audioTracks[0],
                    outputWAVURL: wavURL,
                    totalDuration: duration,
                    leadingSilenceSeconds: safeStartOffset
                )
                return ExtractedAudioPayload(metadata: metadata, mono16kWAVURL: wavURL, waveform: waveform)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return try await extractViaFFmpegFallback(
                    sourceURL: sourceURL,
                    wavURL: wavURL,
                    fallbackDuration: duration,
                    knownMetadata: metadata
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: sessionDir)
            throw error
        }
    }

    // MARK: - AVAssetReader 单遍流式抽取 + 包络计算（内存越界安全 + 低占用）

    private static func streamDecodeToWAVAndEnvelope(
        asset: AVAsset,
        audioTrack: AVAssetTrack,
        outputWAVURL: URL?,
        totalDuration: Double,
        leadingSilenceSeconds: Double = 0
    ) throws -> WaveformEnvelope {
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw PaperCutDomainError.emptyOrCorruptedMedia
        }
        reader.add(trackOutput)

        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw PaperCutDomainError.emptyOrCorruptedMedia
        }
        let outFile: AVAudioFile? = try outputWAVURL.mapIfNonEmpty(format: outFormat)

        guard reader.startReading() else {
            throw reader.error ?? PaperCutDomainError.emptyOrCorruptedMedia
        }

        var peaks: [Float] = []
        var rmsDB: [Float] = []
        let expectedBins = max(16, Int(ceil(totalDuration / binDuration)) + 4)
        peaks.reserveCapacity(expectedBins)
        rmsDB.reserveCapacity(expectedBins)

        var binPeak: Float = 0
        var binSumSquares: Double = 0
        var binCount: Int = 0
        var globalMaxPeak: Float = 0.001

        // 补偿非零音轨起点（Edit-List / 延迟音轨）：补齐前导静音样本，保证词时间戳与画面 0 秒严格对齐
        if leadingSilenceSeconds > 0.01 {
            let padSamples = Int((leadingSilenceSeconds * targetSampleRate).rounded())
            var remaining = padSamples
            let chunkFrames = 4096
            if let zeroBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(chunkFrames)) {
                while remaining > 0 {
                    let count = min(chunkFrames, remaining)
                    zeroBuf.frameLength = AVAudioFrameCount(count)
                    if let ch = zeroBuf.floatChannelData?[0] {
                        ch.initialize(repeating: 0, count: count)
                    }
                    if let outFile {
                        try outFile.write(from: zeroBuf)
                    }
                    for _ in 0..<count {
                        binCount += 1
                        if binCount == samplesPerBin {
                            peaks.append(0)
                            rmsDB.append(-100)
                            binCount = 0
                        }
                    }
                    remaining -= count
                }
            }
        }

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else { break }
            defer { CMSampleBufferInvalidate(sampleBuffer) }

            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0,
                  let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
            }

            let byteLength = CMBlockBufferGetDataLength(blockBuffer)
            let floatCount = byteLength / MemoryLayout<Float>.size
            guard floatCount > 0,
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(floatCount)),
                  let channelData = pcmBuffer.floatChannelData?[0] else {
                continue
            }
            pcmBuffer.frameLength = AVAudioFrameCount(floatCount)

            var lengthAtOffset: Int = 0
            var totalLength: Int = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let ptrStatus = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )

            if ptrStatus == kCMBlockBufferNoErr,
               let rawPtr = dataPointer,
               lengthAtOffset >= byteLength {
                // 单块连续内存快路径
                rawPtr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                    channelData.update(from: floatPtr, count: floatCount)
                }
            } else {
                // 多段非连续 CMBlockBuffer 安全拷贝路径，彻底杜绝指针越界读
                let copyStatus = CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: byteLength,
                    destination: channelData
                )
                guard copyStatus == kCMBlockBufferNoErr else { continue }
            }

            for i in 0..<floatCount {
                let sample = abs(channelData[i])
                if sample > binPeak { binPeak = sample }
                binSumSquares += Double(sample * sample)
                binCount += 1

                if binCount == samplesPerBin {
                    if binPeak > globalMaxPeak { globalMaxPeak = binPeak }
                    peaks.append(binPeak)
                    let rms = sqrt(binSumSquares / Double(samplesPerBin))
                    let db = Float(20.0 * log10(max(rms, 1.0e-5)))
                    rmsDB.append(db)
                    binPeak = 0
                    binSumSquares = 0
                    binCount = 0
                }
            }

            if let outFile {
                try outFile.write(from: pcmBuffer)
            }
        }

        if binCount > 0 {
            if binPeak > globalMaxPeak { globalMaxPeak = binPeak }
            peaks.append(binPeak)
            let rms = sqrt(binSumSquares / Double(binCount))
            let db = Float(20.0 * log10(max(rms, 1.0e-5)))
            rmsDB.append(db)
        }

        if reader.status == .failed {
            throw reader.error ?? PaperCutDomainError.emptyOrCorruptedMedia
        }

        let normalizedPeaks = peaks.map { min(1.0, $0 / globalMaxPeak) }
        return WaveformEnvelope(
            binDuration: binDuration,
            peaks: normalizedPeaks,
            rmsDB: rmsDB,
            totalDuration: totalDuration
        )
    }

    // MARK: - FFmpeg + FFprobe 兜底（处理非常规封装如 MKV / FLV，完整保留视频元数据且支持任务取消）

    private static func extractViaFFmpegFallback(
        sourceURL: URL,
        wavURL: URL,
        fallbackDuration: Double,
        knownMetadata: MediaMetadata? = nil
    ) async throws -> ExtractedAudioPayload {
        guard let ffmpegPath = SubprocessRunner.locateFFmpeg() else {
            throw PaperCutDomainError.noAudioTrack
        }

        let ffRes = try await SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: ffmpegPath),
            arguments: [
                "-y",
                "-i", sourceURL.path,
                "-vn",
                "-ac", "1",
                "-ar", "16000",
                "-c:a", "pcm_f32le",
                wavURL.path
            ],
            captureStdout: false,
            captureStderr: true
        )

        guard ffRes.terminationStatus == 0,
              FileManager.default.fileExists(atPath: wavURL.path) else {
            throw PaperCutDomainError.noAudioTrack
        }

        let wavAsset = AVURLAsset(url: wavURL)
        let wavTracks = try await wavAsset.loadTracks(withMediaType: .audio)
        guard let wavTrack = wavTracks.first else {
            throw PaperCutDomainError.noAudioTrack
        }
        let wavDuration = (try? await wavAsset.load(.duration).seconds) ?? 0
        let realDuration = max(0.1, wavDuration.isFinite && wavDuration > 0.05 ? wavDuration : fallbackDuration)
        let envelope = try streamDecodeToWAVAndEnvelope(
            asset: wavAsset,
            audioTrack: wavTrack,
            outputWAVURL: nil,
            totalDuration: realDuration
        )

        let metadata: MediaMetadata
        if let knownMetadata {
            metadata = knownMetadata
        } else {
            let probed = await probeVideoMetadataViaFFprobe(sourceURL: sourceURL)
            metadata = MediaMetadata(
                url: sourceURL,
                duration: realDuration,
                naturalSize: probed.naturalSize,
                frameRate: probed.frameRate,
                hasVideoTrack: probed.hasVideoTrack,
                hasAudioTrack: true
            )
        }
        return ExtractedAudioPayload(metadata: metadata, mono16kWAVURL: wavURL, waveform: envelope)
    }

    private struct ProbedVideoInfo: Sendable {
        let hasVideoTrack: Bool
        let naturalSize: CGSize
        let frameRate: Double
    }

    private static func probeVideoMetadataViaFFprobe(sourceURL: URL) async -> ProbedVideoInfo {
        guard let ffprobePath = SubprocessRunner.locateFFprobe() else {
            return ProbedVideoInfo(hasVideoTrack: false, naturalSize: .zero, frameRate: 30)
        }
        guard let res = try? await SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: ffprobePath),
            arguments: [
                "-v", "error",
                "-select_streams", "v:0",
                "-show_entries", "stream=width,height,avg_frame_rate,r_frame_rate:stream_tags=rotate:stream_side_data=rotation",
                "-of", "json",
                sourceURL.path
            ],
            captureStdout: true,
            captureStderr: false
        ), res.terminationStatus == 0,
              let json = (try? JSONSerialization.jsonObject(with: res.stdout)) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let vStream = streams.first else {
            return ProbedVideoInfo(hasVideoTrack: false, naturalSize: .zero, frameRate: 30)
        }

        var w = Double((vStream["width"] as? Int) ?? 0)
        var h = Double((vStream["height"] as? Int) ?? 0)
        var rotation = 0
        if let tags = vStream["tags"] as? [String: Any],
           let rotStr = tags["rotate"] as? String,
           let rotInt = Int(rotStr) {
            rotation = abs(rotInt) % 360
        } else if let sideList = vStream["side_data_list"] as? [[String: Any]] {
            for sd in sideList {
                if let rotNum = sd["rotation"] as? Int {
                    rotation = abs(rotNum) % 360
                }
            }
        }
        if rotation == 90 || rotation == 270 {
            swap(&w, &h)
        }

        let fps = parseFFprobeRate(vStream["avg_frame_rate"] as? String)
            ?? parseFFprobeRate(vStream["r_frame_rate"] as? String)
            ?? 30.0
        let hasVideo = (w >= 2 && h >= 2)
        return ProbedVideoInfo(
            hasVideoTrack: hasVideo,
            naturalSize: hasVideo ? CGSize(width: w, height: h) : .zero,
            frameRate: fps
        )
    }

    private static func parseFFprobeRate(_ raw: String?) -> Double? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/")
        if parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den > 0 {
            let val = num / den
            return (val.isFinite && val > 1 && val <= 240) ? val : nil
        }
        if let val = Double(raw), val.isFinite, val > 1, val <= 240 {
            return val
        }
        return nil
    }
}

private extension Optional where Wrapped == URL {
    func mapIfNonEmpty(format: AVAudioFormat) throws -> AVAudioFile? {
        guard let url = self else { return nil }
        return try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }
}
