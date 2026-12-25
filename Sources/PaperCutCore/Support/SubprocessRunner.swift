import Foundation
import os

/// 统一、线程安全、支持取消与 SIGKILL 兜底的外部子进程执行器（绝不阻塞 Swift 协作线程池，绝不泄漏孤儿/僵尸进程）
public enum SubprocessRunner {
    public struct Result: Sendable {
        public let terminationStatus: Int32
        public let stdout: Data
        public let stderr: Data
    }

    /// 定位本机 FFmpeg 可执行路径
    public static func locateFFmpeg() -> String? {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 定位本机 FFprobe 可执行路径
    public static func locateFFprobe() -> String? {
        let candidates = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe", "/usr/bin/ffprobe"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 线程安全的取消状态机：彻底杜绝 onCancel 早于 proc.run() 导致的孤儿进程竞态
    public final class CancelGuard: Sendable {
        private struct State {
            var cancelled: Bool = false
            var process: Process?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        public init() {}

        /// 原子检查取消并启动子进程；若启动前已取消则抛出 CancellationError 且绝不 spawn
        public func launch(_ process: Process) throws {
            let shouldAbort = state.withLock { st -> Bool in
                if st.cancelled { return true }
                st.process = process
                return false
            }
            if shouldAbort {
                throw CancellationError()
            }
            do {
                try process.run()
            } catch {
                state.withLock { $0.process = nil }
                throw error
            }
            // 启动瞬间若并发触发了取消，立刻补发终止信号
            let cancelledAfterLaunch = state.withLock { $0.cancelled }
            if cancelledAfterLaunch {
                terminateProcessWithEscalation(process)
                throw CancellationError()
            }
        }

        public func markFinished() {
            state.withLock { $0.process = nil }
        }

        public func cancel() {
            let target = state.withLock { st -> Process? in
                st.cancelled = true
                return st.process
            }
            if let target {
                terminateProcessWithEscalation(target)
            }
        }

        private func terminateProcessWithEscalation(_ process: Process) {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if process.isRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }

    /// 异步等待子进程退出（基于 terminationHandler，零阻塞 Swift 并发线程池）
    public static func waitUntilExitAsync(_ process: Process) async -> Int32 {
        if !process.isRunning {
            return process.terminationStatus
        }
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            process.terminationHandler = { proc in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: proc.terminationStatus)
                }
            }
            // 防极端竞态：设置 terminationHandler 前进程刚好退出
            if !process.isRunning {
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: process.terminationStatus)
                }
            }
        }
    }

    /// 运行子进程并并发排空 stdout/stderr，全链路响应 Task 取消
    public static func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        captureStdout: Bool = false,
        captureStderr: Bool = true
    ) async throws -> Result {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let outPipe: Pipe? = captureStdout ? Pipe() : nil
        let errPipe: Pipe? = captureStderr ? Pipe() : nil
        process.standardOutput = outPipe ?? FileHandle.nullDevice
        process.standardError = errPipe ?? FileHandle.nullDevice

        let guardBox = CancelGuard()

        return try await withTaskCancellationHandler {
            try guardBox.launch(process)
            defer { guardBox.markFinished() }

            let outTask = Task.detached(priority: .utility) { () -> Data in
                guard let outPipe else { return Data() }
                return outPipe.fileHandleForReading.readDataToEndOfFile()
            }
            let errTask = Task.detached(priority: .utility) { () -> Data in
                guard let errPipe else { return Data() }
                return errPipe.fileHandleForReading.readDataToEndOfFile()
            }

            let status = await waitUntilExitAsync(process)
            let stdoutData = await outTask.value
            let stderrData = await errTask.value

            if Task.isCancelled {
                throw CancellationError()
            }
            return Result(terminationStatus: status, stdout: stdoutData, stderr: stderrData)
        } onCancel: {
            guardBox.cancel()
        }
    }
}
