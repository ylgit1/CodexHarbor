import CodexHarborCore
import Foundation

/// One short-lived native controller per bounded wave, without a data-plane
/// listener or an independent process per node. Uses the existing engine
/// budget and retirement queue; cleanup must finish before the next wave.
final class HarborMihomoProbeBatch: @unchecked Sendable {
    private let controller: HarborMihomoController
    private let resource: HarborProbeRetirementQueue.Resource
    private let signatures: [String: String]
    private let cancellation: HarborLatencyCancellation
    let proxyPort: Int?
    private let relayPorts: [String: Int]
    private let diagnostics: HarborProbeDiagnostics?
    private let lock = NSLock()
    private var closed = false

    private init(controller: HarborMihomoController, resource: HarborProbeRetirementQueue.Resource,
                 nodes: [HarborProxyNode], cancellation: HarborLatencyCancellation, proxyPort: Int?,
                 relayPorts: [String: Int], diagnostics: HarborProbeDiagnostics?) {
        self.controller = controller
        self.resource = resource
        self.signatures = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.endpointSignature) })
        self.cancellation = cancellation
        self.proxyPort = proxyPort
        self.relayPorts = relayPorts
        self.diagnostics = diagnostics
    }

    static func start(nodes: [HarborProxyNode], root: URL, cancellation: HarborLatencyCancellation,
                      underlay: HarborMihomoProbeConfiguration.Underlay = .direct,
                      legacyWARP: HarborWARPProfile? = nil,
                      wireGuardCandidates: [String: HarborWARPWireGuardProfile] = [:],
                      exposeProxy: Bool = false) async -> HarborMihomoProbeBatch? {
        let relayNodes = exposeProxy ? [] : nodes.filter { $0.protocolName == "openvpn" }
        let portCount = max(2, relayNodes.count + 1)
        guard !nodes.isEmpty, !cancellation.isCancelled, !Task.isCancelled,
              let lease = await HarborProbeBudget.engines.acquire(cancellation) else { return nil }
        guard !cancellation.isCancelled, !Task.isCancelled,
              let port = HarborNodeLatencyTester.reservePortRange(portCount) else {
            await HarborProbeBudget.engines.release(lease)
            return nil
        }
        let file = root.appendingPathComponent("probe-special-\(UUID().uuidString).json")
        let directory = file.deletingPathExtension().appendingPathExtension("data")
        let engine = Process()
        let resource = HarborProbeRetirementQueue.Resource(process: engine, config: file,
                                                            port: port, portCount: portCount, lease: lease)
        let relayPorts = Dictionary(relayNodes.enumerated().map { ($0.element.id, port + $0.offset + 1) },
                                    uniquingKeysWith: { first, _ in first })
        let diagnostics = relayNodes.isEmpty ? nil :
            HarborProbeDiagnostics(relayNames: relayNodes.map(HarborMihomoCatalog.internalName))
        var controller: HarborMihomoController?
        do {
            let secret = UUID().uuidString + UUID().uuidString
            let config = try HarborMihomoProbeConfiguration.make(nodes: nodes, controllerPort: port,
                secret: secret, underlay: underlay, legacyWARP: legacyWARP,
                wireGuardCandidates: wireGuardCandidates, exposeProxy: exposeProxy, relayHTTPPorts: relayPorts)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try HarborProbeFiles.write(config, to: file)
            let api = try HarborMihomoController(port: port, secret: secret)
            controller = api
            engine.executableURL = root.appendingPathComponent("mihomo")
            engine.currentDirectoryURL = directory
            engine.arguments = ["-d", directory.path, "-f", file.path]
            engine.standardInput = FileHandle.nullDevice
            if let diagnostics {
                engine.standardOutput = diagnostics.pipe
                engine.standardError = diagnostics.pipe
            } else {
                engine.standardOutput = FileHandle.nullDevice
                engine.standardError = FileHandle.nullDevice
            }
            guard !cancellation.isCancelled, !Task.isCancelled else { throw CancellationError() }
            try engine.run()
            HarborProbeFiles.record(engine, config: file)
            guard await HarborNodeLatencyTester.awaitListening(port: port, process: engine, cancellation: cancellation)
            else { throw HarborProxyError.invalid("隔离测速控制接口未就绪") }
            let members = try await api.selectorMembers()
            guard members == Set(nodes.map(HarborMihomoCatalog.internalName) + ["REJECT"]),
                  !cancellation.isCancelled, !Task.isCancelled, engine.isRunning else {
                throw HarborProxyError.invalid("隔离测速节点未就绪")
            }
            let dataPorts = exposeProxy ? [port + 1] : Array(relayPorts.values)
            if !dataPorts.isEmpty {
                for listener in dataPorts {
                    guard await HarborNodeLatencyTester.awaitListening(port: listener, process: engine, cancellation: cancellation)
                    else { throw HarborProxyError.invalid("隔离代理入口未就绪") }
                }
                let pid = engine.processIdentifier
                let listeners = try await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/sbin/lsof"),
                    arguments: ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"],
                    timeout: 2, outputLimit: 4_096, cancelled: { cancellation.isCancelled })
                let fields = Set(String(decoding: listeners.data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init))
                guard listeners.status == 0, engine.isRunning,
                      dataPorts.allSatisfy({ fields.contains("n127.0.0.1:\($0)") })
                else { throw HarborProxyError.invalid("隔离代理入口未归属于当前测试进程") }
            }
            return HarborMihomoProbeBatch(controller: api, resource: resource, nodes: nodes, cancellation: cancellation,
                proxyPort: exposeProxy ? port + 1 : nil, relayPorts: relayPorts, diagnostics: diagnostics)
        } catch {
            await controller?.close()
            await HarborProbeRetirementQueue.shared.retire(resource)
            return nil
        }
    }

    func measure(_ node: HarborProxyNode, timeoutMilliseconds: Int = 20_000,
                 target: URL = HarborNodeLatencyTester.realPingURL,
                 verifyRelayDownload: Bool = true) async -> HarborNodeDelayReport {
        guard lock.withLock({ !closed }), signatures[node.id] == node.endpointSignature,
              !cancellation.isCancelled, !Task.isCancelled, resource.process.isRunning,
              let lease = await HarborProbeBudget.requests.acquire(cancellation) else {
            return .skipped("隔离测速未启动或已取消")
        }
        let task = Task { () -> HarborNodeDelayReport in
            if node.protocolName == "openvpn" {
                guard let port = relayPorts[node.id] else { return .skipped("VPN Gate 测速入口未就绪") }
                return await measureRelay(node, port: port, timeoutMilliseconds: timeoutMilliseconds,
                                          verifyDownload: verifyRelayDownload)
            }
            let name = HarborMihomoCatalog.internalName(for: node)
            do {
                let delay = try await controller.delay(name: name, provider: false, url: target,
                    timeoutMilliseconds: timeoutMilliseconds, expectedStatus: target.path == "/generate_204" ? 204 : nil)
                return .succeeded(delay)
            } catch let error as HarborMihomoController.ControllerError where error.status == 504 || error.status == 503 {
                return .failed("测速地址或代理请求未完成")
            } catch HarborMihomoController.DelayError.unexpectedStatus {
                var report = HarborNodeDelayReport.failed(HarborProxyProbeIssue.unexpectedStatus.title)
                report.issue = .unexpectedStatus
                return report
            } catch {
                return .skipped("隔离测速接口未响应")
            }
        }
        let observer = cancellation.observe { task.cancel() }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if let observer { cancellation.removeObserver(observer) }
        await HarborProbeBudget.requests.release(lease)
        guard !cancellation.isCancelled, !Task.isCancelled else { return .skipped("测试已取消") }
        return result
    }

    private struct RelayRequest {
        let milliseconds: Int?
        let issue: HarborProxyProbeIssue?
        let proxyConnected: Bool
        let receivedHTTPResponse: Bool
    }

    private func measureRelay(_ node: HarborProxyNode, port: Int,
                              timeoutMilliseconds: Int, verifyDownload: Bool) async -> HarborNodeDelayReport {
        let name = HarborMihomoCatalog.internalName(for: node)
        let before = diagnostics?.tunnel(named: name).handshakes ?? 0
        var target = HarborNodeLatencyTester.openVPNVerificationURL
        var expected = 204
        // The inbound may reject its first dial before OpenVPN has finished
        // the handshake. A per-request timeout is not the full tunnel budget.
        let started = ContinuousClock.now
        let deadline = started + .milliseconds(max(1_000, timeoutMilliseconds))
        var first = RelayRequest(milliseconds: nil, issue: nil, proxyConnected: false, receivedHTTPResponse: false)
        var alternate = false
        var handshakeCompleted = false
        while ContinuousClock.now < deadline, diagnostics?.tunnel(named: name).authenticationRejected != true {
            guard !cancellation.isCancelled, !Task.isCancelled else { return .skipped("测试已取消") }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let timeout = min(12, max(1, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18))
            first = await requestRelay(port: port, url: target, expected: expected, timeout: timeout)
            let tunnel = diagnostics?.tunnel(named: name)
            handshakeCompleted = (tunnel?.handshakes ?? 0) > before
            if first.milliseconds != nil || tunnel?.authenticationRejected == true { break }
            // A rejected attempt is evidence, not permanent proof that the
            // volunteer relay cannot connect. Try the independent target
            // within the same bounded window even without handshake logs.
            if ContinuousClock.now < deadline {
                let backup = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!
                let left = ContinuousClock.now.duration(to: deadline).components
                let result = await requestRelay(port: port, url: backup, expected: 200,
                    timeout: min(12, max(1, Double(left.seconds) + Double(left.attoseconds) / 1e18)))
                let tunnel = diagnostics?.tunnel(named: name)
                handshakeCompleted = handshakeCompleted || (tunnel?.handshakes ?? 0) > before
                if result.milliseconds != nil {
                    target = backup
                    expected = 200
                    first = result
                    alternate = true
                    break
                }
                if tunnel?.authenticationRejected == true { break }
            }
            guard ContinuousClock.now < deadline else { break }
            do { try await Task.sleep(for: .seconds(1)) } catch { return .skipped("测试已取消") }
        }
        let elapsed = started.duration(to: .now).components
        let coldStart = first.milliseconds.map { _ in
            max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
        }
        var failure = first.issue
        var attempts = 0
        var samples: [Int] = []
        let followUpCount = node.security.hasPrefix("vpngate-") ? 2 : 3
        if first.milliseconds != nil {
            for _ in 0..<followUpCount {
                guard !cancellation.isCancelled, !Task.isCancelled else { return .skipped("测试已取消") }
                let result = await requestRelay(port: port, url: target, expected: expected, timeout: 5)
                attempts += 1
                if let milliseconds = result.milliseconds { samples.append(milliseconds) }
                else { failure = result.issue ?? .unknown }
            }
        }
        guard !cancellation.isCancelled, !Task.isCancelled else { return .skipped("测试已取消") }
        // Measure only warm VPN Gate tunnels. Bound each candidate to 128 KiB
        // and twelve seconds including fresh TLS setup. Ordinary OpenVPN
        // profiles keep latency-only tests. Transfer rate excludes setup.
        var download: HarborVPNGateMeasurement.DownloadCheck?
        if verifyDownload, node.security.hasPrefix("vpngate-"), !samples.isEmpty,
           before == 0, let tunnel = diagnostics?.tunnel(named: name),
           tunnel.handshakes == 1, !tunnel.interrupted {
            do {
                let sample = try await HarborProxyDownload.measure(port: port, seconds: 12,
                    bytes: HarborVPNGateProbePolicy.downloadSampleBytes,
                    cancelled: { self.cancellation.isCancelled })
                let bytesPerSecond = sample.mebibytesPerSecond * 1_048_576
                if bytesPerSecond.isFinite, bytesPerSecond > 0, bytesPerSecond < Double(Int.max) {
                    let rate = Int(bytesPerSecond)
                    download = .measured(bytesPerSecond: rate)
                    if rate < HarborVPNGateProbePolicy.minimumBytesPerSecond { failure = .downloadTooSlow }
                } else {
                    download = .failed
                    failure = .downloadFailed
                }
            } catch {
                download = .failed
                failure = .downloadFailed
            }
        }
        guard !cancellation.isCancelled, !Task.isCancelled else { return .skipped("测试已取消") }
        let tunnel = diagnostics?.tunnel(named: name)
        let reused = !samples.isEmpty && before == 0 && tunnel?.handshakes == 1 && tunnel?.interrupted == false
        let evidence = HarborVPNGateMeasurement(firstResponseMilliseconds: coldStart,
            attempts: attempts, successfulSamples: samples, reusedTunnel: reused,
            usedAlternateTarget: alternate, downloadCheck: download)
        let issue: HarborProxyProbeIssue?
        if first.milliseconds == nil, tunnel?.authenticationRejected == true {
            issue = .authentication
        } else if first.milliseconds == nil && !handshakeCompleted && !first.receivedHTTPResponse {
            issue = tunnel?.issue ?? (failure == .requestTimeout ? .tunnelTimeout : failure)
        } else {
            issue = failure ?? (alternate ? .targetFailure : nil)
        }
        return HarborNodeDelayReport(milliseconds: evidence.medianMilliseconds, failure: issue?.title,
            coldStartMilliseconds: coldStart, vpnGateMeasurement: evidence, issue: issue)
    }

    private func requestRelay(port: Int, url: URL, expected: Int, timeout: Double) async -> RelayRequest {
        let result = try? await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: ["--disable", "--silent", "--max-time", String(timeout), "--max-filesize", "16384",
                        "--proto", "=https", "--proxy", "http://127.0.0.1:\(port)", "--noproxy", "",
                        "--output", "/dev/null", "--write-out", "%{http_connect} %{http_code} %{time_total}",
                        "--url", url.absoluteString],
            timeout: timeout + 1, outputLimit: 128, cancelled: { self.cancellation.isCancelled })
        let fields = result.map { String(decoding: $0.data, as: UTF8.self).split(whereSeparator: \.isWhitespace) } ?? []
        let connected = fields.first.flatMap { Int($0) } == 200
        let status = fields.dropFirst().first.flatMap { Int($0) } ?? 0
        let elapsed = fields.dropFirst(2).first.flatMap(Double.init)
        if result?.status == 0, status == expected, let elapsed, elapsed.isFinite, (0...40).contains(elapsed) {
            return RelayRequest(milliseconds: max(1, Int((elapsed * 1_000).rounded())),
                                issue: nil, proxyConnected: connected, receivedHTTPResponse: true)
        }
        let issue: HarborProxyProbeIssue = switch result?.status {
        case 0, 22, 63: .unexpectedStatus
        case 5, 6: .dns
        case 7: .portUnreachable
        case 28: .requestTimeout
        case 35 where connected: .targetTLS
        case 51, 60, 77, 83: .certificate
        default: .unknown
        }
        return RelayRequest(milliseconds: nil, issue: issue, proxyConnected: connected,
                            receivedHTTPResponse: (100...599).contains(status))
    }

    @discardableResult
    func close() async -> Bool {
        guard lock.withLock({ if closed { return false }; closed = true; return true }) else { return false }
        await controller.close()
        return await HarborProbeRetirementQueue.shared.retire(resource)
    }
}
