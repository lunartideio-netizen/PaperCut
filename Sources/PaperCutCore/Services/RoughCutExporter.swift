import Foundation
@preconcurrency import AVFoundation
import CoreMedia

/// M2 VideoToolbox 硬件帧级精准导出引擎（支持任务取消清理半成品、横/竖屏旋转保持、同目录防冲突）
public enum RoughCutExporter {
    /// 计算不覆盖原片的导出目标路径（同时检查 .mp4/.m4a 与 .srt 是否均未占用）
    public static func makeOutputPaths(
        for sourceURL: URL,
        customDirectory: URL? = nil,
        hasVideoTrack: Bool
    ) -> (mediaURL: URL, srtURL: URL) {
        let folder = customDirectory ?? sourceURL.deletingLastPathComponent()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let ext = hasVideoTrack ? "mp4" : "m4a"
        let fm = FileManager.default

        var candidateBase = "\(baseName)_roughcut"
        var index = 2
        while fm.fileExists(atPath: folder.appendingPathComponent("\(candidateBase).\(ext)").path)
            || fm.fileExists(atPath: folder.appendingPathComponent("\(candidateBase).srt").path) {
            candidateBase = "\(baseName)_roughcut_\(index)"
            index += 1
        }

        let mediaURL = folder.appendingPathComponent("\(candidateBase).\(ext)")
        let srtURL = folder.appendingPathComponent("\(candidateBase).srt")
        return (mediaURL, srtURL)
    }

    /// 执行硬件加速帧级切片拼接与 SRT 导出（附带切点 15ms 微型音频淡化防爆音，中途失败或取消自动清理半成品文件）
    public static func export(
        sourceURL: URL,
        metadata: MediaMetadata,
        keepRanges: [TimeIntervalRange],
        cues: [SubtitleCue],
        customOutputDirectory: URL? = nil,
        audioCrossfadeMs: Double = 15.0,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> ExportArtifacts {
        let validRanges = keepRanges.filter { $0.duration >= 0.02 }
        let keptDuration = TimelineSplicer.totalKeptDuration(validRanges)
        guard !validRanges.isEmpty, keptDuration >= 0.04 else {
            throw PaperCutDomainError.nothingLeftToExport
        }
        try Task.checkCancellation()

        let (outputMediaURL, outputSRTURL) = makeOutputPaths(
            for: sourceURL,
            customDirectory: customOutputDirectory,
            hasVideoTrack: metadata.hasVideoTrack
        )

        onProgress(0.03)

        do {
            // 1. 先写出 UTF-8 SRT 字幕（同时顺带验证目标目录可写性，若目录只读立刻抛权限错误）
            let srtContent = SubtitleFormatter.serializeSRT(cues)
            try srtContent.write(to: outputSRTURL, atomically: true, encoding: .utf8)

            // 2. 优先走原生 AVMutableComposition + VideoToolbox 硬件编码导出
            do {
                try await exportViaAVFoundation(
                    sourceURL: sourceURL,
                    hasVideoTrack: metadata.hasVideoTrack,
                    keepRanges: validRanges,
                    outputURL: outputMediaURL,
                    audioCrossfadeMs: audioCrossfadeMs,
                    onProgress: onProgress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // 源封装特殊（如 MKV / FLV）时无缝切换本地 FFmpeg + h264_videotoolbox
                try await exportViaFFmpegVideoToolbox(
                    sourceURL: sourceURL,
                    hasVideoTrack: metadata.hasVideoTrack,
                    keepRanges: validRanges,
                    outputURL: outputMediaURL,
                    audioCrossfadeMs: audioCrossfadeMs,
                    onProgress: onProgress
                )
            }

            try Task.checkCancellation()
            onProgress(1.0)
            return ExportArtifacts(
                videoURL: outputMediaURL,
                srtURL: outputSRTURL,
                originalDuration: metadata.duration,
                exportedDuration: keptDuration
            )
        } catch {
            // 任何失败或用户取消都彻底清除半成品，绝不在用户目录留残损文件
            try? FileManager.default.removeItem(at: outputMediaURL)
            try? FileManager.default.removeItem(at: outputSRTURL)
            throw error
        }
    }

    // MARK: - 原生 AVMutableComposition + VideoToolbox（保持竖屏 preferredTransform 与负平移归一化）

    private static func exportViaAVFoundation(
        sourceURL: URL,
        hasVideoTrack: Bool,
        keepRanges: [TimeIntervalRange],
        outputURL: URL,
        audioCrossfadeMs: Double,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let composition = AVMutableComposition()

        let srcAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let srcAudio = srcAudioTracks.first,
              let compAudio = composition.addMutableTrack(
                  withMediaType: .audio,
                  preferredTrackID: kCMPersistentTrackID_Invalid
              ) else {
            throw PaperCutDomainError.noAudioTrack
        }

        var srcVideo: AVAssetTrack?
        var compVideo: AVMutableCompositionTrack?
        if hasVideoTrack, let firstVideo = try await asset.loadTracks(withMediaType: .video).first {
            srcVideo = firstVideo
            let track = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            )
            let rawSize = try await firstVideo.load(.naturalSize)
            let rawTransform = try await firstVideo.load(.preferredTransform)
            track?.preferredTransform = normalizedVideoTransform(rawTransform, naturalSize: rawSize)
            compVideo = track
        }

        var insertCursor = CMTime.zero
        let timescale: CMTimeScale = 600
        let fadeSec = max(0, min(0.05, audioCrossfadeMs / 1000.0))
        let audioParams = AVMutableAudioMixInputParameters(track: compAudio)
        var appliedAudioRamps = false

        for (segIdx, range) in keepRanges.enumerated() {
            try Task.checkCancellation()
            let start = CMTime(seconds: range.start, preferredTimescale: timescale)
            let duration = CMTime(seconds: range.duration, preferredTimescale: timescale)
            guard duration.seconds >= 0.02 else { continue }
            let cmRange = CMTimeRange(start: start, duration: duration)

            try compAudio.insertTimeRange(cmRange, of: srcAudio, at: insertCursor)
            if let srcVideo, let compVideo {
                try compVideo.insertTimeRange(cmRange, of: srcVideo, at: insertCursor)
            }

            if fadeSec >= 0.004, duration.seconds >= fadeSec * 4 {
                let fadeCM = CMTime(seconds: fadeSec, preferredTimescale: timescale)
                if segIdx > 0 {
                    audioParams.setVolumeRamp(
                        fromStartVolume: 0.0,
                        toEndVolume: 1.0,
                        timeRange: CMTimeRange(start: insertCursor, duration: fadeCM)
                    )
                    appliedAudioRamps = true
                }
                if segIdx + 1 < keepRanges.count {
                    let fadeOutStart = CMTimeSubtract(CMTimeAdd(insertCursor, duration), fadeCM)
                    audioParams.setVolumeRamp(
                        fromStartVolume: 1.0,
                        toEndVolume: 0.0,
                        timeRange: CMTimeRange(start: fadeOutStart, duration: fadeCM)
                    )
                    appliedAudioRamps = true
                }
            }
            insertCursor = CMTimeAdd(insertCursor, duration)
        }

        try? FileManager.default.removeItem(at: outputURL)

        let preset = hasVideoTrack ? AVAssetExportPresetHighestQuality : AVAssetExportPresetAppleM4A
        let fileType: AVFileType = hasVideoTrack ? .mp4 : .m4a

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw PaperCutDomainError.exportFailed(reason: "无法创建 AVAssetExportSession")
        }
        exportSession.shouldOptimizeForNetworkUse = true
        if appliedAudioRamps {
            let mix = AVMutableAudioMix()
            mix.inputParameters = [audioParams]
            exportSession.audioMix = mix
        }

        let cancelBox = ExportSessionCancelBox(session: exportSession)
        let states = exportSession.states(updateInterval: 0.1)
        let pollTask = Task {
            for await state in states {
                if case .exporting(let progress) = state {
                    onProgress(min(0.98, max(0.05, progress.fractionCompleted)))
                }
            }
        }
        defer { pollTask.cancel() }

        try await withTaskCancellationHandler {
            try await exportSession.export(to: outputURL, as: fileType)
        } onCancel: {
            cancelBox.cancel()
        }
    }

    /// 归一化带 90°/180°/270° 旋转矩阵的平移分量，确保变换后包围盒原点位于 (0,0)，防止导出黑屏或画面裁偏
    internal static func normalizedVideoTransform(_ transform: CGAffineTransform, naturalSize: CGSize) -> CGAffineTransform {
        guard naturalSize.width > 0, naturalSize.height > 0 else { return transform }
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        if abs(rect.origin.x) < 0.5 && abs(rect.origin.y) < 0.5 {
            return transform
        }
        var fixed = transform
        fixed.tx -= rect.origin.x
        fixed.ty -= rect.origin.y
        return fixed
    }

    // MARK: - FFmpeg + h264_videotoolbox 硬件加速兜底（支持任务取消杀进程）

    private static func exportViaFFmpegVideoToolbox(
        sourceURL: URL,
        hasVideoTrack: Bool,
        keepRanges: [TimeIntervalRange],
        outputURL: URL,
        audioCrossfadeMs: Double,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        guard let ffmpegPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw PaperCutDomainError.exportFailed(reason: "AVFoundation 导出未通过且未检测到本地 FFmpeg")
        }

        try? FileManager.default.removeItem(at: outputURL)

        var filterParts: [String] = []
        var concatInputs = ""

        let fadeSec = max(0, min(0.05, audioCrossfadeMs / 1000.0))

        for (idx, r) in keepRanges.enumerated() {
            let s = String(format: "%.4f", r.start)
            let e = String(format: "%.4f", r.end)
            var aFilter = "[0:a]atrim=start=\(s):end=\(e),asetpts=PTS-STARTPTS"
            if fadeSec >= 0.004, r.duration >= fadeSec * 4 {
                let fStr = String(format: "%.4f", fadeSec)
                if idx > 0 {
                    aFilter += ",afade=t=in:st=0:d=\(fStr)"
                }
                if idx + 1 < keepRanges.count {
                    let outSt = String(format: "%.4f", max(0, r.duration - fadeSec))
                    aFilter += ",afade=t=out:st=\(outSt):d=\(fStr)"
                }
            }
            aFilter += "[a\(idx)]"

            if hasVideoTrack {
                filterParts.append("[0:v]trim=start=\(s):end=\(e),setpts=PTS-STARTPTS[v\(idx)]")
                filterParts.append(aFilter)
                concatInputs += "[v\(idx)][a\(idx)]"
            } else {
                filterParts.append(aFilter)
                concatInputs += "[a\(idx)]"
            }
        }

        if hasVideoTrack {
            filterParts.append("\(concatInputs)concat=n=\(keepRanges.count):v=1:a=1[outv][outa]")
        } else {
            filterParts.append("\(concatInputs)concat=n=\(keepRanges.count):v=0:a=1[outa]")
        }

        let filterGraph = filterParts.joined(separator: ";")
        var args: [String] = ["-y", "-i", sourceURL.path, "-filter_complex", filterGraph]
        if hasVideoTrack {
            args += [
                "-map", "[outv]",
                "-map", "[outa]",
                "-c:v", "h264_videotoolbox",
                "-pix_fmt", "yuv420p",
                "-q:v", "68",
                "-c:a", "aac",
                "-b:a", "192k",
                "-movflags", "+faststart",
                outputURL.path
            ]
        } else {
            args += ["-map", "[outa]", "-c:a", "aac", "-b:a", "192k", outputURL.path]
        }

        onProgress(0.35)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = args
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        let procBox = ProcessCancelBox(process: process)
        return try await withTaskCancellationHandler {
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            if Task.isCancelled {
                throw CancellationError()
            }
            guard process.terminationStatus == 0,
                  FileManager.default.fileExists(atPath: outputURL.path) else {
                let errLog = String(data: errData, encoding: .utf8) ?? "FFmpeg exit \(process.terminationStatus)"
                throw PaperCutDomainError.exportFailed(reason: String(errLog.suffix(400)))
            }
            onProgress(0.99)
        } onCancel: {
            procBox.terminate()
        }
    }
}

private final class ExportSessionCancelBox: @unchecked Sendable {
    private let session: AVAssetExportSession
    init(session: AVAssetExportSession) { self.session = session }
    func cancel() { session.cancelExport() }
}

private final class ProcessCancelBox: @unchecked Sendable {
    private let process: Process
    init(process: Process) { self.process = process }
    func terminate() {
        if process.isRunning { process.terminate() }
    }
}
