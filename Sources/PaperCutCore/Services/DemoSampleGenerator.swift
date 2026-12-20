import Foundation

/// 一键在本地生成一段带真实停顿与重录口误的 14 秒中文口播测试视频（方便零素材秒测完整粗剪链路）
public enum DemoSampleGenerator {
    private static let demoFolderName = "PaperCutDemoSample"

    public static func demoTempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(demoFolderName, isDirectory: true)
    }

    public static func cleanupDemoDirectory() {
        try? FileManager.default.removeItem(at: demoTempDirectory())
    }

    public static func generateSampleVideo() async throws -> URL {
        let ffmpegCandidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        guard let ffmpegPath = ffmpegCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw PaperCutDomainError.exportFailed(reason: "未检测到本机 FFmpeg，请直接拖入你自己的 MP4/MOV 视频体验。")
        }

        let rootDir = demoTempDirectory()
        let dir = rootDir.appendingPathComponent("run_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let voice = detectChineseSayVoice()
        let lines = [
            "大家好，今天用三十秒分享一个剪辑提效技巧。",
            "平时剪口播，呃不对重说一遍。",
            "平时剪口播最费时间的，其实是反复听气口和改错别字。"
        ]

        var partFiles: [URL] = []
        for (idx, line) in lines.enumerated() {
            let wavURL = dir.appendingPathComponent("part_\(idx).wav")
            try synthesizeWAVLine(text: line, voice: voice, outputWAV: wavURL)
            partFiles.append(wavURL)
        }

        let outputMP4 = dir.appendingPathComponent("口播演示_AI剪辑提效.mp4")

        // 统一采样率拼接三段人声 + 两段真实静音（1.15s 与 1.25s），并配 yuv420p 焦炭褐画布输出 H.264 MP4
        let filterComplex = [
            "anullsrc=r=22050:cl=mono:d=0.45[s0]",
            "anullsrc=r=22050:cl=mono:d=1.15[s1]",
            "anullsrc=r=22050:cl=mono:d=1.25[s2]",
            "anullsrc=r=22050:cl=mono:d=0.45[s3]",
            "[1:a]aresample=22050,aformat=sample_fmts=fltp:channel_layouts=mono[a1]",
            "[2:a]aresample=22050,aformat=sample_fmts=fltp:channel_layouts=mono[a2]",
            "[3:a]aresample=22050,aformat=sample_fmts=fltp:channel_layouts=mono[a3]",
            "[s0][a1][s1][a2][s2][a3][s3]concat=n=7:v=0:a=1[outa]"
        ].joined(separator: ";")

        let ffProc = Process()
        ffProc.executableURL = URL(fileURLWithPath: ffmpegPath)
        ffProc.arguments = [
            "-y",
            "-f", "lavfi", "-i", "color=c=0x2E231D:s=1280x720:r=30,format=yuv420p",
            "-i", partFiles[0].path,
            "-i", partFiles[1].path,
            "-i", partFiles[2].path,
            "-filter_complex", filterComplex,
            "-map", "0:v",
            "-map", "[outa]",
            "-shortest",
            "-c:v", "h264_videotoolbox",
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", "160k",
            outputMP4.path
        ]
        let errPipe = Pipe()
        ffProc.standardOutput = FileHandle.nullDevice
        ffProc.standardError = errPipe
        try ffProc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        ffProc.waitUntilExit()

        for p in partFiles {
            try? FileManager.default.removeItem(at: p)
        }

        guard ffProc.terminationStatus == 0,
              FileManager.default.fileExists(atPath: outputMP4.path) else {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            throw PaperCutDomainError.exportFailed(reason: "测试口播视频合成失败: \(String(errText.suffix(300)))")
        }

        return outputMP4
    }

    private static func synthesizeWAVLine(text: String, voice: String?, outputWAV: URL) throws {
        let sayProc = Process()
        sayProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        var args: [String] = []
        if let voice {
            args += ["-v", voice]
        }
        args += ["--file-format=WAVE", "--data-format=LEI16@22050", "-o", outputWAV.path, text]
        sayProc.arguments = args
        let errPipe = Pipe()
        sayProc.standardOutput = FileHandle.nullDevice
        sayProc.standardError = errPipe
        try sayProc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        sayProc.waitUntilExit()

        if sayProc.terminationStatus == 0, FileManager.default.fileExists(atPath: outputWAV.path) {
            return
        }

        // 若指定语音失败，使用默认系统语音重试一次
        if voice != nil {
            let retryProc = Process()
            retryProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            retryProc.arguments = ["--file-format=WAVE", "--data-format=LEI16@22050", "-o", outputWAV.path, text]
            retryProc.standardOutput = FileHandle.nullDevice
            retryProc.standardError = FileHandle.nullDevice
            try retryProc.run()
            retryProc.waitUntilExit()
            if retryProc.terminationStatus == 0, FileManager.default.fileExists(atPath: outputWAV.path) {
                return
            }
        }

        let errMsg = String(data: errData, encoding: .utf8) ?? "exit \(sayProc.terminationStatus)"
        throw PaperCutDomainError.exportFailed(reason: "系统语音合成测试素材失败 (\(errMsg.trimmingCharacters(in: .whitespacesAndNewlines)))")
    }

    private static func detectChineseSayVoice() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = ["-v", "?"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        // 必须先读完管道再 waitUntilExit，避免 >64KB 语音列表撑满管道死锁
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else { return nil }

        var candidates: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            if let range = line.range(of: "zh_CN") ?? line.range(of: "zh-CN") {
                let name = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    candidates.append(name)
                }
            }
        }
        if let tingting = candidates.first(where: { $0 == "Tingting" }) {
            return tingting
        }
        return candidates.first
    }
}
