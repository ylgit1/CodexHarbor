import Darwin
import Foundation

package enum HarborProxyPrivateFile {
    package static func read(_ file: URL, limit: Int) throws -> Data {
        // Opening a replaced file must not wait for a writer on a FIFO.
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw HarborProxyError.invalid("无法读取私有代理配置") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_size >= 0, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw HarborProxyError.invalid("私有代理配置权限或大小无效")
        }
        return data
    }

    package static func write(_ data: Data, to file: URL) throws {
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HarborProxyError.invalid("无法创建私有代理配置") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    package static func replace(_ data: Data, at destination: URL) throws {
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".proxy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try write(data, to: staged)
        guard Darwin.rename(staged.path, destination.path) == 0 else {
            throw HarborProxyError.invalid("无法保存代理进程状态")
        }
    }
}

public enum HarborProxyCommand {
    public struct Output: Sendable {
        public let status: Int32
        public let data: Data
    }

    private static let queue = DispatchQueue(
        label: "com.codexharbor.proxy.commands", qos: .utility, attributes: .concurrent
    )

    public static func run(
        _ executable: URL, arguments: [String], timeout: TimeInterval,
        outputLimit: Int = 4_096, cancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> Output {
        let state = CommandCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        try runBlocking(executable, arguments: arguments, timeout: timeout, outputLimit: outputLimit,
                                        cancelled: { state.isCancelled || cancelled() })
                    })
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private final class CommandCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isCancelled: Bool { lock.withLock { value } }
        func cancel() { lock.withLock { value = true } }
    }

    public static func runBlocking(
        _ executable: URL, arguments: [String], timeout: TimeInterval,
        outputLimit: Int = 4_096, captureDiagnostics: Bool = false,
        environment: [String: String]? = nil, cancelled: () -> Bool = { false }
    ) throws -> Output {
        if cancelled() { throw CancellationError() }
        let process = Process()
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let descriptor = reader.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw HarborProxyError.invalid("无法初始化子进程输出")
        }
        defer { try? reader.close() }
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputLimit > 0 ? pipe : FileHandle.nullDevice
        process.standardError = captureDiagnostics && outputLimit > 0 ? pipe : FileHandle.nullDevice
        try process.run()
        let deadline = ContinuousClock.now + .seconds(timeout)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            if cancelled() || ContinuousClock.now >= deadline {
                _ = stopBlocking(process)
                if cancelled() { throw CancellationError() }
                throw HarborProxyError.invalid("子进程执行超时")
            }
            let running = process.isRunning
            let count = outputLimit > 0 ? buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            } : 0
            if count > 0 {
                guard count <= outputLimit - result.count else {
                    _ = stopBlocking(process)
                    throw HarborProxyError.invalid("子进程输出超过限制")
                }
                result.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if !running { return Output(status: process.terminationStatus, data: result) }
            Thread.sleep(forTimeInterval: 0.015)
        }
    }

    @discardableResult
    public static func stop(_ process: Process) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: stopBlocking(process)) }
        }
    }

    @discardableResult
    public static func stopBlocking(_ process: Process) -> Bool {
        guard process.processIdentifier > 0, process.isRunning else { return true }
        guard let identity = HarborProcessIdentity.capture(pid: process.processIdentifier),
              identity.isCurrent else { return !process.isRunning }
        process.terminate()
        let graceful = ContinuousClock.now + .milliseconds(750)
        while process.isRunning, ContinuousClock.now < graceful {
            Thread.sleep(forTimeInterval: 0.025)
        }
        if process.isRunning {
            guard identity.isCurrent else { return !process.isRunning }
            _ = Darwin.kill(identity.pid, SIGKILL)
        }
        let forced = ContinuousClock.now + .seconds(1)
        while process.isRunning, ContinuousClock.now < forced {
            Thread.sleep(forTimeInterval: 0.025)
        }
        return !process.isRunning
    }
}

package enum HarborProxyDownload {
    package static let maximumBytes = 4 * 1_048_576
    private static let minimumSampleBytes = 256 * 1024

    package struct Sample: Sendable {
        package let bytes: Int
        package let mebibytesPerSecond: Double
        package let isComplete: Bool
    }

    package static func measure(port: Int, seconds: Int, bytes: Int = maximumBytes,
                                cancelled: @escaping @Sendable () -> Bool) async throws -> Sample {
        guard (1024...65535).contains(port), (5...45).contains(seconds), (1...maximumBytes).contains(bytes) else {
            throw HarborProxyError.invalid("下载测试参数无效")
        }
        let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"), arguments: [
            "--disable", "--silent", "--max-time", String(seconds), "--max-filesize", String(bytes),
            "--proto", "=https", "--proxy", "http://127.0.0.1:\(port)", "--noproxy", "",
            "--header", "Cache-Control: no-cache", "--output", "/dev/null",
            "--write-out", "%{http_code} %{size_download} %{time_starttransfer} %{time_total}",
            "--url", "https://speed.cloudflare.com/__down?bytes=\(bytes)"
        ], timeout: Double(seconds) + (bytes == maximumBytes ? 2 : 1), outputLimit: 128, cancelled: cancelled)
        return try sample(status: result.status, metrics: String(decoding: result.data, as: UTF8.self), requestedBytes: bytes)
    }

    package static func sample(status: Int32, metrics: String, requestedBytes: Int = maximumBytes) throws -> Sample {
        let fields = metrics.split(whereSeparator: \.isWhitespace)
        let code = fields.first.flatMap { Int($0) } ?? 0
        guard code == 200 else {
            let failure = status == 28 ? "下载请求超时" : "下载请求失败"
            throw HarborProxyError.invalid(code == 0 ? failure : "下载目标返回 HTTP \(code)")
        }
        let bytes = fields.dropFirst().first.flatMap { Int($0) } ?? 0
        let start = fields.dropFirst(2).first.flatMap(Double.init) ?? 0
        let total = fields.dropFirst(3).first.flatMap(Double.init) ?? 0
        let transferTime = total - start
        guard (status == 0 && bytes == requestedBytes) ||
              (requestedBytes == maximumBytes && status == 28 && (minimumSampleBytes...maximumBytes).contains(bytes)),
              start > 0, transferTime.isFinite, transferTime >= 0.001 else {
            throw HarborProxyError.invalid("下载数据不足，无法计算速度")
        }
        return Sample(bytes: bytes, mebibytesPerSecond: Double(bytes) / 1_048_576 / transferTime,
                      isComplete: bytes == requestedBytes)
    }
}

public enum HarborProxyHTTPBody {
    public static func data(
        for request: URLRequest, configuration: URLSessionConfiguration,
        limit: Int, timeout: TimeInterval, status: Range<Int> = 200..<300, allowRedirects: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        let loader = Loader(limit: limit, status: status,
                            requireHTTPS: request.url?.scheme?.lowercased() == "https", allowRedirects: allowRedirects)
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            loader.cancel(with: URLError(.timedOut))
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.start(request, configuration: configuration, continuation: continuation)
            }
        } onCancel: {
            loader.cancel(with: CancellationError())
        }
    }

    private final class Loader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        typealias ResultContinuation = CheckedContinuation<(Data, HTTPURLResponse), any Error>
        private let lock = NSLock()
        private let limit: Int
        private let status: Range<Int>
        private let requireHTTPS: Bool
        private let allowRedirects: Bool
        private var data = Data()
        private var response: HTTPURLResponse?
        private var session: URLSession?
        private var continuation: ResultContinuation?
        private var failure: (any Error)?

        init(limit: Int, status: Range<Int>, requireHTTPS: Bool, allowRedirects: Bool) {
            self.limit = limit
            self.status = status
            self.requireHTTPS = requireHTTPS
            self.allowRedirects = allowRedirects
        }

        func start(_ request: URLRequest, configuration: URLSessionConfiguration,
                   continuation: ResultContinuation) {
            lock.lock()
            if let failure {
                lock.unlock()
                continuation.resume(throwing: failure)
                return
            }
            self.continuation = continuation
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: request).resume()
            lock.unlock()
        }

        func cancel(with error: any Error) {
            lock.lock()
            guard failure == nil else { lock.unlock(); return }
            failure = error
            let continuation = self.continuation
            let session = self.session
            self.continuation = nil
            self.session = nil
            lock.unlock()
            session?.invalidateAndCancel()
            continuation?.resume(throwing: error)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let secure = !requireHTTPS || request.url?.scheme?.lowercased() == "https"
            completionHandler(allowRedirects && secure ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, status.contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                cancel(with: HarborProxyError.invalid("服务器返回无效响应（HTTP \(code)）"))
                completionHandler(.cancel)
                return
            }
            guard response.expectedContentLength <= Int64(limit) else {
                cancel(with: HarborProxyError.invalid("响应内容超过大小限制"))
                completionHandler(.cancel)
                return
            }
            self.response = http
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard data.count <= limit - self.data.count else {
                cancel(with: HarborProxyError.invalid("响应内容超过大小限制"))
                return
            }
            self.data.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            self.session = nil
            lock.unlock()
            session.finishTasksAndInvalidate()
            guard let continuation else { return }
            if let error { continuation.resume(throwing: error) }
            else if let response { continuation.resume(returning: (data, response)) }
            else { continuation.resume(throwing: URLError(.badServerResponse)) }
        }
    }
}
