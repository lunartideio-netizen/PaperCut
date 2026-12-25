import Foundation

/// 外置高精度语音引擎资产定位与严格授权下载管理器
/// - 核心原则：未经用户在弹窗中明确选定目录并同意，绝不自动向任何默认目录偷写外置模型
/// - 下载临时包直接写入用户授权目录下的 `.downloads` 子目录，确保选择移动硬盘时主硬盘 0 字节写入
public enum ExternalModelManager {
    public static let authorizedRootDefaultsKey = "PaperCut.externalModelsRootPath"
    public static let predeployedExternalPath = "/Volumes/Files/PaperCut/Models"

    public static let runtimeFolderName = "sherpa-onnx-v2.0.4-osx-arm64-shared"
    public static let senseVoiceFolderName = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
    public static let whisperTurboFolderName = "sherpa-onnx-whisper-turbo"

    private static let runtimeDownloadURL = URL(
        string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared.tar.bz2"
    )!
    private static let senseVoiceDownloadURL = URL(
        string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2"
    )!
    private static let whisperTurboDownloadURL = URL(
        string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-whisper-turbo.tar.bz2"
    )!

    public struct RuntimePaths: Sendable {
        public let rootURL: URL
        public let cliBinaryURL: URL
        public let dylibDirectoryURL: URL
    }

    // MARK: - 1. 授权目录读取与设置

    /// 返回用户已授权的模型根目录；若尚未授权且检测到 `/Volumes/Files/PaperCut/Models` 已预部署就绪则自动关联
    public static func authorizedModelsRootDirectory(customOverride: URL? = nil) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false

        if let customOverride,
           fm.fileExists(atPath: customOverride.path, isDirectory: &isDir),
           isDir.boolValue {
            return customOverride
        }

        if let savedPath = UserDefaults.standard.string(forKey: authorizedRootDefaultsKey),
           !savedPath.isEmpty,
           fm.fileExists(atPath: savedPath, isDirectory: &isDir),
           isDir.boolValue {
            return URL(fileURLWithPath: savedPath, isDirectory: true)
        }

        let predeployedRuntime = URL(fileURLWithPath: predeployedExternalPath, isDirectory: true)
            .appendingPathComponent("\(runtimeFolderName)/bin/sherpa-onnx-offline")
        if fm.isExecutableFile(atPath: predeployedRuntime.path) {
            UserDefaults.standard.set(predeployedExternalPath, forKey: authorizedRootDefaultsKey)
            return URL(fileURLWithPath: predeployedExternalPath, isDirectory: true)
        }

        return nil
    }

    public static func setAuthorizedModelsRootDirectory(_ directoryURL: URL) {
        UserDefaults.standard.set(directoryURL.standardizedFileURL.path, forKey: authorizedRootDefaultsKey)
    }

    /// 首次引导用户选择模型存放目录时的推荐起始位置（优先外置 `/Volumes/Files`）
    public static func suggestedInitialPickerDirectory() -> URL {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: "/Volumes/Files", isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: "/Volumes/Files", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: - 2. 引擎与模型安装状态校验

    public static func resolveRuntime(in rootURL: URL) -> RuntimePaths? {
        let base = rootURL.appendingPathComponent(runtimeFolderName, isDirectory: true)
        let cli = base.appendingPathComponent("bin/sherpa-onnx-offline")
        let lib = base.appendingPathComponent("lib", isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: cli.path) else { return nil }
        return RuntimePaths(rootURL: rootURL, cliBinaryURL: cli, dylibDirectoryURL: lib)
    }

    private static func isValidNonEmptyFile(_ url: URL, minBytes: UInt64) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return false
        }
        return size >= minBytes
    }

    public static func isEngineReady(_ kind: SpeechEngineKind, customRoot: URL? = nil) -> Bool {
        guard kind.requiresExternalStorage else { return true }
        guard let root = authorizedModelsRootDirectory(customOverride: customRoot),
              resolveRuntime(in: root) != nil else {
            return false
        }
        switch kind {
        case .appleNative:
            return true
        case .senseVoice:
            let dir = root.appendingPathComponent(senseVoiceFolderName, isDirectory: true)
            // 校验 ONNX 模型体积下限（>10MB）与词表文件，避免半解压损坏文件被永久误判为就绪
            return isValidNonEmptyFile(dir.appendingPathComponent("model.int8.onnx"), minBytes: 10_000_000)
                && isValidNonEmptyFile(dir.appendingPathComponent("tokens.txt"), minBytes: 1_024)
        case .whisperTurbo:
            let dir = root.appendingPathComponent(whisperTurboFolderName, isDirectory: true)
            return isValidNonEmptyFile(dir.appendingPathComponent("turbo-encoder.int8.onnx"), minBytes: 10_000_000)
                && isValidNonEmptyFile(dir.appendingPathComponent("turbo-decoder.int8.onnx"), minBytes: 10_000_000)
                && isValidNonEmptyFile(dir.appendingPathComponent("turbo-tokens.txt"), minBytes: 1_024)
        }
    }

    /// 自动选择当前本机最优的默认引擎（若外置 SenseVoice 已就绪则默认作为主力，否则回退 macOS 原生）
    public static func preferredDefaultEngine() -> SpeechEngineKind {
        if isEngineReady(.senseVoice) {
            return .senseVoice
        }
        if isEngineReady(.whisperTurbo) {
            return .whisperTurbo
        }
        return .appleNative
    }

    // MARK: - 3. 经用户同意选定目录后的流式下载与解压

    public static func downloadAndInstall(
        engine kind: SpeechEngineKind,
        into authorizedRoot: URL,
        onProgress: @Sendable @escaping (Double, String) -> Void
    ) async throws {
        guard kind.requiresExternalStorage else { return }

        let fm = FileManager.default
        try fm.createDirectory(at: authorizedRoot, withIntermediateDirectories: true)
        setAuthorizedModelsRootDirectory(authorizedRoot)

        let stagingDir = authorizedRoot.appendingPathComponent(".downloads", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingDir)
        }

        let needsRuntime = (resolveRuntime(in: authorizedRoot) == nil)
        let runtimeWeight: Double = needsRuntime ? 0.16 : 0.0
        let modelWeight: Double = 1.0 - runtimeWeight

        if needsRuntime {
            let archiveURL = stagingDir.appendingPathComponent("runtime_\(UUID().uuidString.prefix(6)).tar.bz2")
            try await downloadFile(
                from: runtimeDownloadURL,
                to: archiveURL,
                label: "离线推理引擎"
            ) { frac, text in
                onProgress(frac * runtimeWeight, text)
            }
            onProgress(runtimeWeight * 0.95, "正在解压离线推理引擎…")
            try await extractTarBz2Atomically(
                archiveURL: archiveURL,
                expectedFolderName: runtimeFolderName,
                destinationDirectory: authorizedRoot
            )
            try? fm.removeItem(at: archiveURL)
        }

        if !isEngineReady(kind, customRoot: authorizedRoot) {
            let (modelURL, folderName, label): (URL, String, String) = switch kind {
            case .senseVoice:
                (senseVoiceDownloadURL, senseVoiceFolderName, "SenseVoice 极速口播模型")
            case .whisperTurbo:
                (whisperTurboDownloadURL, whisperTurboFolderName, "Whisper Large-v3-Turbo 模型")
            case .appleNative:
                (senseVoiceDownloadURL, senseVoiceFolderName, "")
            }

            let archiveURL = stagingDir.appendingPathComponent("model_\(UUID().uuidString.prefix(6)).tar.bz2")
            try await downloadFile(
                from: modelURL,
                to: archiveURL,
                label: label
            ) { frac, text in
                onProgress(runtimeWeight + frac * (modelWeight * 0.92), text)
            }

            onProgress(0.95, "正在解压 \(label) 至所选目录…")
            try await extractTarBz2Atomically(
                archiveURL: archiveURL,
                expectedFolderName: folderName,
                destinationDirectory: authorizedRoot
            )
            try? fm.removeItem(at: archiveURL)
        }

        guard isEngineReady(kind, customRoot: authorizedRoot) else {
            throw PaperCutDomainError.externalModelInferenceFailed(
                reason: "模型解压后文件校验不完整（目标目录：\(authorizedRoot.path)）"
            )
        }
        onProgress(1.0, "\(kind.toolbarShortName) 已部署就绪")
    }

    // MARK: - 高效分块流式下载（零主盘缓存 + 响应取消）与原子解压

    private static func downloadFile(
        from remoteURL: URL,
        to destinationURL: URL,
        label: String,
        onProgress: @Sendable @escaping (Double, String) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: destinationURL)
        var request = URLRequest(url: remoteURL)
        request.setValue("PaperCut/2.0 (macOS; AppleSilicon)", forHTTPHeaderField: "User-Agent")

        let delegate = ChunkedFileDownloadDelegate(
            destinationURL: destinationURL,
            label: label,
            onProgress: onProgress
        )
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let dataTask = session.dataTask(with: request)
        let cancelBox = DownloadCancelBox(task: dataTask, session: session)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.attach(continuation: continuation, session: session)
                dataTask.resume()
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    private static func extractTarBz2Atomically(
        archiveURL: URL,
        expectedFolderName: String,
        destinationDirectory: URL
    ) async throws {
        let fm = FileManager.default
        let extractStaging = destinationDirectory.appendingPathComponent(".extract_\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: extractStaging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractStaging) }

        let res = try await SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xjf", archiveURL.path, "-C", extractStaging.path],
            captureStdout: false,
            captureStderr: true
        )

        guard res.terminationStatus == 0 else {
            let errText = String(data: res.stderr, encoding: .utf8) ?? "tar exit \(res.terminationStatus)"
            throw PaperCutDomainError.externalModelInferenceFailed(reason: "解压模型包失败: \(errText)")
        }

        let extractedFolder = extractStaging.appendingPathComponent(expectedFolderName, isDirectory: true)
        let finalTarget = destinationDirectory.appendingPathComponent(expectedFolderName, isDirectory: true)
        guard fm.fileExists(atPath: extractedFolder.path) else {
            throw PaperCutDomainError.externalModelInferenceFailed(reason: "解压包结构异常，未找到目录 \(expectedFolderName)")
        }
        if fm.fileExists(atPath: finalTarget.path) {
            try fm.removeItem(at: finalTarget)
        }
        try fm.moveItem(at: extractedFolder, to: finalTarget)
    }
}

private final class DownloadCancelBox: @unchecked Sendable {
    private let task: URLSessionDataTask
    private let session: URLSession
    init(task: URLSessionDataTask, session: URLSession) {
        self.task = task
        self.session = session
    }
    func cancel() {
        task.cancel()
        session.invalidateAndCancel()
    }
}

private final class ChunkedFileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let label: String
    private let onProgress: @Sendable (Double, String) -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private var session: URLSession?
    private var fileHandle: FileHandle?
    private var expectedBytes: Int64 = 1
    private var receivedBytes: Int64 = 0
    private var lastReportedTime: TimeInterval = 0
    private var finished = false

    init(destinationURL: URL, label: String, onProgress: @Sendable @escaping (Double, String) -> Void) {
        self.destinationURL = destinationURL
        self.label = label
        self.onProgress = onProgress
    }

    func attach(continuation: CheckedContinuation<Void, any Error>, session: URLSession) {
        self.continuation = continuation
        self.session = session
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        expectedBytes = max(1, response.expectedContentLength)
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        do {
            fileHandle = try FileHandle(forWritingTo: destinationURL)
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel)
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished, let handle = fileHandle else { return }
        do {
            try handle.write(contentsOf: data)
            receivedBytes += Int64(data.count)
            let now = Date().timeIntervalSinceReferenceDate
            if now - lastReportedTime >= 0.12 {
                lastReportedTime = now
                let frac = min(0.99, max(0.01, Double(receivedBytes) / Double(expectedBytes)))
                let mbDone = Double(receivedBytes) / 1_048_576.0
                let mbTotal = Double(expectedBytes) / 1_048_576.0
                let desc = expectedBytes > 1024
                    ? String(format: "正在下载%@（%.0f / %.0f MB）…", label, mbDone, mbTotal)
                    : String(format: "正在下载%@（%.1f MB）…", label, mbDone)
                onProgress(frac, desc)
            }
        } catch {
            dataTask.cancel()
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
        } else {
            onProgress(1.0, "\(label)下载完成")
            finish(with: .success(()))
        }
    }

    private func finish(with result: Result<Void, any Error>) {
        guard !finished else { return }
        finished = true
        try? fileHandle?.close()
        fileHandle = nil
        if case .failure = result {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        session?.finishTasksAndInvalidate()
        session = nil
        let cont = continuation
        continuation = nil
        cont?.resume(with: result)
    }
}
