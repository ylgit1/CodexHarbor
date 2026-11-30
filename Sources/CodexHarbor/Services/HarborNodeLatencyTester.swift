import CodexHarborCore
import Darwin
import Foundation
import Network

/// Shared cancellation for a bounded batch of end-to-end proxy probes.
final class HarborLatencyCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var callbacks: [UUID: @Sendable () -> Void] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let handlers = Array(callbacks.values)
        callbacks.removeAll()
        lock.unlock()
        handlers.forEach { $0() }
    }

    func observe(_ callback: @escaping @Sendable () -> Void) -> UUID? {
        lock.lock()
        if cancelled {
            lock.unlock()
            callback()
            return nil
        }
        let id = UUID()
        callbacks[id] = callback
        lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        callbacks.removeValue(forKey: id)
        lock.unlock()
    }
}

/// Bounded, user-safe evidence from a probe.
struct HarborNodeDelayReport: Sendable {
    let milliseconds: Int?
    let failure: String?
    var performed = true
    var coldStartMilliseconds: Int? = nil
    var vpnGateMeasurement: HarborVPNGateMeasurement? = nil
    var issue: HarborProxyProbeIssue? = nil
    static func failed(_ description: String) -> Self {
        Self(milliseconds: nil, failure: description)
    }
    static func skipped(_ description: String) -> Self {
        Self(milliseconds: nil, failure: description, performed: false)
    }
    static func succeeded(_ value: Int) -> Self {
        Self(milliseconds: value, failure: nil)
    }
}

/// Whether a node's isolated proxy actually started matters separately from
/// a remote IP/GeoIP failure. Never report a failed startup as a network test.
struct HarborNodeExitGeoReport: Sendable {
    let location: HarborProxyIPLocation?
    let failure: String?
    let started: Bool

    static func probed(_ location: HarborProxyIPLocation?) -> Self {
        Self(location: location,
             failure: location == nil ? "未能通过该节点获取出口 IP"
                : (location?.verifiedCountryCode == nil ? "已取得出口 IP，地区服务未返回结果" : nil),
             started: true)
    }

    static func notStarted(_ reason: String) -> Self {
        Self(location: nil, failure: reason, started: false)
    }
}


enum HarborProbeProcessReaper {
    static func requestStop(_ process: Process) {
        Task { await HarborProxyCommand.stop(process) }
    }

    static func stop(_ process: Process) {
        HarborProxyCommand.stopBlocking(process)
    }
}

enum HarborNodeLatencyTester {
    private static let portLock = NSLock()
    private nonisolated(unsafe) static var reservedPorts: Set<Int> = []
    static let openVPNVerificationURL = URL(string: "https://www.gstatic.com/generate_204")!

    static func measureTCP(_ node: HarborProxyNode, cancellation: HarborLatencyCancellation) async -> Int? {
        guard !cancellation.isCancelled, !Task.isCancelled, (1...65535).contains(node.port),
              let port = NWEndpoint.Port(rawValue: UInt16(node.port)) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(node.host), port: port, using: .tcp)
        let (states, result) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: result.yield(true); result.finish()
            case .failed, .cancelled: result.yield(false); result.finish()
            default: break
            }
        }
        let observer = cancellation.observe { connection.cancel(); result.finish() }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            connection.cancel()
            result.finish()
        }
        defer {
            deadline.cancel()
            connection.cancel()
            if let observer { cancellation.removeObserver(observer) }
        }
        let started = ContinuousClock.now
        connection.start(queue: .global(qos: .utility))
        for await ready in states where ready && !cancellation.isCancelled && !Task.isCancelled {
            let elapsed = started.duration(to: .now).components
            return max(1, Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
        }
        return nil
    }

    static let realPingURL: URL = {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/v2rayN/guiConfigs/guiNConfig.json")
        let data = (try? FileHandle(forReadingFrom: path)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 262_144)
        }
        return HarborProxyRealPingTarget.resolve(v2rayNConfigurationData: data)
    }()

    static func verificationURL(openVPN: Bool) -> URL {
        openVPN ? openVPNVerificationURL : realPingURL
    }

    static func checkActiveHTTP(port: Int, cancellation: HarborLatencyCancellation? = nil) async -> Bool {
        await measureHTTP(httpPort: port, cancellation: cancellation ?? HarborLatencyCancellation()).milliseconds != nil
    }

    static func measureHTTP(httpPort: Int, cancellation: HarborLatencyCancellation,
                            target: URL = realPingURL) async -> HarborNodeDelayReport {
        guard (1...65_535).contains(httpPort), !cancellation.isCancelled, !Task.isCancelled,
              let lease = await HarborProbeBudget.requests.acquire(cancellation) else {
            return .failed("测试已取消")
        }
        let report = await performHTTPMeasurement(port: httpPort, cancellation: cancellation, target: target)
        await HarborProbeBudget.requests.release(lease)
        return report
    }

    private final class MeasurementDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let usesHTTPS = task.originalRequest?.url?.scheme?.lowercased() == "https"
            completionHandler(!usesHTTPS || request.url?.scheme?.lowercased() == "https" ? request : nil)
        }
    }

    private static func performHTTPMeasurement(port: Int, cancellation: HarborLatencyCancellation,
                                               target: URL) async -> HarborNodeDelayReport {
        let seconds = HarborProxyLatencyPolicy.requestTimeoutSeconds
        let deadline = ContinuousClock.now + .seconds(seconds)
        let configuration = HarborProxyHTTP.configuration(httpPort: port)
        configuration.timeoutIntervalForResource = TimeInterval(seconds)
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: MeasurementDelegate(), delegateQueue: nil)
        let observer = cancellation.observe { session.invalidateAndCancel() }
        let timer = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            session.invalidateAndCancel()
        }
        defer {
            timer.cancel()
            if let observer { cancellation.removeObserver(observer) }
            session.invalidateAndCancel()
        }

        var fastest: Int?
        var failure = "真实测速超时"
        for index in 0..<HarborProxyLatencyPolicy.realPingRequestCount {
            guard !cancellation.isCancelled, !Task.isCancelled else { return .failed("测试已取消") }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            let parts = remaining.components
            let timeout = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = timeout
            let started = ContinuousClock.now
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      target.path != "/generate_204" || http.statusCode == 204 else {
                    throw HarborProxyError.invalid("测速站点响应无效")
                }
                let limit = 16_384
                guard response.expectedContentLength <= Int64(limit) else {
                    throw HarborProxyError.invalid("测速响应超过大小限制")
                }
                var received = 0
                for try await _ in bytes {
                    received += 1
                    guard received <= limit else { throw HarborProxyError.invalid("测速响应超过大小限制") }
                }
                let elapsed = started.duration(to: .now).components
                let measured = max(1, Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000))
                fastest = min(fastest ?? measured, measured)
            } catch {
                if cancellation.isCancelled || Task.isCancelled { return .failed("测试已取消") }
                if (error as? URLError)?.code == .timedOut || ContinuousClock.now >= deadline {
                    failure = "真实测速超时"
                } else if error is HarborProxyError {
                    failure = error.localizedDescription
                } else {
                    failure = "测速地址连接、TLS 或 HTTP 请求失败"
                }
                // An exhausted socket or invalid response does not erase a
                // previously successful sample from the same bounded test.
                break
            }
            if index + 1 < HarborProxyLatencyPolicy.realPingRequestCount {
                do { try await Task.sleep(for: .milliseconds(HarborProxyLatencyPolicy.realPingPauseMilliseconds)) }
                catch { return .failed("测试已取消") }
            }
        }
        guard !cancellation.isCancelled, !Task.isCancelled else { return .failed("测试已取消") }
        return fastest.map(HarborNodeDelayReport.succeeded) ?? .failed(failure)
    }

    static func reservePortRange(_ count: Int) -> Int? {
        guard (1...HarborProxyLatencyPolicy.realPingBatchSize).contains(count) else { return nil }
        portLock.lock()
        defer { portLock.unlock() }
        for base in 18200...(19400 - count) {
            let range = base..<(base + count)
            if range.allSatisfy({ !reservedPorts.contains($0) && isAvailable($0) }) {
                reservedPorts.formUnion(range)
                return base
            }
        }
        return nil
    }

    static func releasePortRange(_ base: Int, count: Int) {
        portLock.lock()
        reservedPorts.subtract(base..<(base + count))
        portLock.unlock()
    }

    static func reservePortPair() -> Int? { reservePortRange(2) }

    /// A resident engine may be temporarily down during recovery, but its
    /// assigned ports must not be reused by a background probe.
    static func retainResidentPortPair(_ port: Int) {
        guard (18200...19398).contains(port) else { return }
        portLock.lock()
        reservedPorts.formUnion(port..<(port + 2))
        portLock.unlock()
    }

    static func releasePortPair(_ port: Int) { releasePortRange(port, count: 2) }

    static func awaitListening(port: Int, process: Process, cancellation: HarborLatencyCancellation) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(HarborProxyLatencyPolicy.listenerStartupTimeoutMilliseconds)
        while process.isRunning, !cancellation.isCancelled, !Task.isCancelled, ContinuousClock.now < deadline {
            if canConnect(port) { return true }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
        return false
    }

    static func waitUntilListening(port: Int, process: Process, cancellation: HarborLatencyCancellation) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(HarborProxyLatencyPolicy.listenerStartupTimeoutMilliseconds)
        while process.isRunning, !cancellation.isCancelled, ContinuousClock.now < deadline {
            if canConnect(port) { return true }
            Thread.sleep(forTimeInterval: 0.04)
        }
        return false
    }

    static func canConnect(_ port: Int) -> Bool { HarborLoopbackTCP.isListening(port) }

    /// Runtime startup and preflight check both listeners against one bounded
    /// deadline rather than a fixed number of scheduling-dependent iterations.
    static func awaitListeningPair(port: Int, process: Process,
                                   cancellation: HarborLatencyCancellation?) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(
            HarborProxyLatencyPolicy.runtimeListenerStartupTimeoutMilliseconds)
        while process.isRunning, cancellation?.isCancelled != true,
              !Task.isCancelled, ContinuousClock.now < deadline {
            if canConnect(port), canConnect(port + 1), process.isRunning { return true }
            do { try await Task.sleep(for: .milliseconds(75)) } catch { return false }
        }
        return false
    }

    private static func isAvailable(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                return Darwin.bind(descriptor, pointer, length) == 0
            }
        }
    }
}

enum HarborMihomoLatencyTester {
    static func checkActiveSOCKS(port: Int, cancellation: HarborLatencyCancellation? = nil) async -> Bool {
        await warmupAndMeasure(socksPort: port, cancellation: cancellation ?? HarborLatencyCancellation(),
                               diagnostics: nil, seconds: 28).milliseconds != nil
    }

    static func underlayReady(socksPort: Int, cancellation: HarborLatencyCancellation) async -> Bool {
        let target = HarborNodeLatencyTester.openVPNVerificationURL.absoluteString
        if let result = await curlRequest(url: target, socksPort: socksPort,
                                         timeout: 4, cancellation: cancellation),
           result.exitCode == 0, result.status == 204 { return true }
        let fallback = await curlRequest(url: "https://example.com", socksPort: socksPort,
                                         timeout: 4, cancellation: cancellation)
        return fallback?.succeeded == true
    }

    static func measure(node: HarborProxyNode, root: URL,
                        cancellation: HarborLatencyCancellation, underlaySocksPort: Int? = nil,
                        warpProfile: HarborWARPProfile? = nil, seconds: Int = 28) async -> HarborNodeDelayReport {
        await withProxy(node: node, root: root, cancellation: cancellation,
                        underlaySocksPort: underlaySocksPort, warpProfile: warpProfile) { socksPort, diagnostics in
            await warmupAndMeasure(socksPort: socksPort, cancellation: cancellation, diagnostics: diagnostics, seconds: seconds)
        } ?? .failed(cancellation.isCancelled ? "测试已取消" : "Mihomo/OpenVPN 未能启动")
    }

    static func exitLocationReport(
        node: HarborProxyNode, root: URL, cancellation: HarborLatencyCancellation,
        underlaySocksPort: Int? = nil, warpProfile: HarborWARPProfile? = nil,
        nativeUnderlay: HarborProxyNode? = nil
    ) async -> HarborNodeExitGeoReport {
        let report = await withProxy(node: node, root: root, cancellation: cancellation,
                                     underlaySocksPort: underlaySocksPort, warpProfile: warpProfile,
                                     nativeUnderlay: nativeUnderlay) { port, _ in
            HarborNodeExitGeoReport.probed(await HarborNodeGeoIPResolver.exitLocation(
                socksPort: port, cancellation: cancellation))
        }
        return report ?? .notStarted("Mihomo/OpenVPN 检测内核未启动")
    }

    private static func withProxy<T: Sendable>(
        node: HarborProxyNode, root: URL, cancellation: HarborLatencyCancellation,
        underlaySocksPort: Int?, warpProfile: HarborWARPProfile?, nativeUnderlay: HarborProxyNode? = nil,
        action: @escaping @Sendable (Int, HarborProbeDiagnostics?) async -> T
    ) async -> T? {
        guard let lease = await HarborProbeBudget.engines.acquire(cancellation) else { return nil }
        guard !cancellation.isCancelled, let port = HarborNodeLatencyTester.reservePortPair() else {
            await HarborProbeBudget.engines.release(lease)
            return nil
        }
        let config = root.appendingPathComponent("probe-\(UUID().uuidString).json")
        let diagnostics = HarborProbeDiagnostics()
        let engine = Process()
        var result: T?
        do {
            try HarborProbeFiles.write(HarborMihomoConfig.make(
                node: node, httpPort: port, underlaySocksPort: underlaySocksPort,
                warpProfile: warpProfile, nativeUnderlay: nativeUnderlay
            ), to: config)
            engine.executableURL = root.appendingPathComponent("mihomo")
            engine.currentDirectoryURL = root
            engine.arguments = ["-d", root.path, "-f", config.path]
            engine.standardInput = FileHandle.nullDevice
            engine.standardOutput = FileHandle.nullDevice
            if let diagnostics { engine.standardError = diagnostics.pipe }
            else { engine.standardError = FileHandle.nullDevice }
            guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
            try engine.run()
            HarborProbeFiles.record(engine, config: config)
            if await HarborNodeLatencyTester.awaitListening(port: port, process: engine, cancellation: cancellation),
               await HarborNodeLatencyTester.awaitListening(port: port + 1, process: engine, cancellation: cancellation) {
                result = await action(port + 1, diagnostics)
            }
        } catch {}
        await HarborProbeRetirementQueue.shared.retire(.init(
            process: engine, config: config, port: port, lease: lease))
        return result
    }

    private struct CurlResult: Sendable {
        let exitCode: Int32
        let status: Int
        let milliseconds: Int?
        var succeeded: Bool { exitCode == 0 && (200..<300).contains(status) }
    }

    private static func warmupAndMeasure(socksPort: Int, cancellation: HarborLatencyCancellation,
                                         diagnostics: HarborProbeDiagnostics?, seconds: Int) async -> HarborNodeDelayReport {
        let deadline = ContinuousClock.now + .seconds(seconds)
        let url = HarborNodeLatencyTester.openVPNVerificationURL.absoluteString
        while ContinuousClock.now < deadline, !cancellation.isCancelled, !Task.isCancelled {
            let remaining = ContinuousClock.now.duration(to: deadline).components.seconds
            if let result = await curlRequest(url: url, socksPort: socksPort,
                                              timeout: max(1, min(5, Int(remaining))),
                                              cancellation: cancellation),
               result.exitCode == 0, result.status == 204, let milliseconds = result.milliseconds {
                return .succeeded(milliseconds)
            }
            if diagnostics?.indicatesAuthenticationFailure() == true {
                return .failed("OpenVPN 认证被入口拒绝")
            }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return .failed("测试已取消") }
        }
        return .failed(cancellation.isCancelled || Task.isCancelled
                       ? "测试已取消" : "OpenVPN 握手或 HTTPS 出口验证超时")
    }

    private static func curlRequest(url: String, socksPort: Int, timeout: Int,
                                    cancellation: HarborLatencyCancellation) async -> CurlResult? {
        guard !cancellation.isCancelled, !Task.isCancelled,
              let lease = await HarborProbeBudget.requests.acquire(cancellation) else { return nil }
        var arguments = [
            "--disable", "--silent", "--max-time", String(timeout),
            "--proxy", "socks5h://127.0.0.1:\(socksPort)", "--noproxy", "",
            "--output", "/dev/null", "--write-out", "%{http_code} %{time_total}"
        ]
        arguments += ["--url", url]
        let output = try? await HarborProxyCommand.run(
            URL(fileURLWithPath: "/usr/bin/curl"), arguments: arguments,
            timeout: TimeInterval(timeout) + 1, outputLimit: 128, cancelled: { cancellation.isCancelled }
        )
        await HarborProbeBudget.requests.release(lease)
        guard let output, !cancellation.isCancelled else { return nil }
        let parts = String(decoding: output.data, as: UTF8.self).split(separator: " ")
        let status = parts.first.flatMap { Int($0) } ?? 0
        let milliseconds = parts.dropFirst().first.flatMap { Double($0) }.map { max(1, Int(($0 * 1_000).rounded())) }
        return CurlResult(exitCode: output.status, status: status, milliseconds: milliseconds)
    }
}
