import CodexHarborCore
import Darwin
import Foundation
import HarborProxyRuntime
@testable import CodexHarbor

@main
struct VPNGateLiveProbe {
    private struct Route {
        let name: String
        let base: HarborProxyNode?
        var underlay: HarborMihomoProbeConfiguration.Underlay { base.map { .native($0) } ?? .direct }
    }

    @MainActor
    static func main() async {
        do {
            if try await run() == false { exit(EXIT_FAILURE) }
        } catch {
            log("Live probe failed: \(String(reflecting: type(of: error)))")
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run() async throws -> Bool {
        let args = CommandLine.arguments
        guard args.count == 11, let limit = Int(args[6]), limit >= 0 else { return false }
        let verifyRelayDownload = args[10] != "latency-only"
        let root = URL(fileURLWithPath: args[1], isDirectory: true)
        let binary = root.appendingPathComponent("mihomo")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: args[2]), to: binary)
        let nodes = HarborVPNGate.parse(try String(contentsOfFile: args[3], encoding: .utf8),
                                        subscriptionID: "live-test")
        let candidates = nodes.filter { args[5] == "both" || $0.network == args[5] }
        log("Feed entries: \(nodes.count), UDP: \(nodes.filter { $0.network == "udp" }.count), countries: \(Set(nodes.map(\.path)).count)")
        guard !candidates.isEmpty else { return false }

        var routes = args[4] == "native" ? [] : [Route(name: "direct", base: nil)]
        if args[4] != "direct", !args[7].isEmpty {
            let text = try String(contentsOfFile: args[7], encoding: .utf8)
            let base: HarborProxyNode
            if args[8] == "wireguard" {
                base = try HarborWARPWireGuardProfile(importing: text).node()
            } else {
                let parsed = HarborProxyLinks.parseReport(text).nodes
                guard parsed.count == 1, let node = parsed.first, node.protocolName != "openvpn",
                      (try? HarborMihomoCatalog.outbound(for: node)) != nil else {
                    log("Native path needs exactly one supported profile")
                    return false
                }
                base = node
            }
            routes.append(Route(name: "native", base: base))
        }

        var usable = 0
        var cleanupOK = true
        for route in routes {
            let started = ContinuousClock.now
            let supported = candidates.filter { node in
                guard HarborVPNGateProbePolicy.candidateKind(for: node) != nil,
                      (try? HarborNativeOpenVPN.outbound(for: node, name: "check", allowLegacyDefaults: true)) != nil
                else { return false }
                guard let base = route.base, node.network == "udp" else { return true }
                return HarborMihomoCatalog.supportsUDP(through: base)
            }
            let eligible = limit == 0 ? supported : Array(supported.prefix(limit))
            guard !eligible.isEmpty else { continue }
            let limits = HarborProxyProbeLimits()
            let parallelism = min(limits.vpnGateParallelism, HarborProxyLatencyPolicy.openVPNParallelCount(
                processors: ProcessInfo.processInfo.activeProcessorCount, physicalMemory: ProcessInfo.processInfo.physicalMemory))
            let cancellation = HarborLatencyCancellation()
            let timeout = HarborProxyLatencyPolicy.vpnGateBatchDeadlineSeconds(nodeCount: eligible.count, parallelCount: parallelism)
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(timeout)) }
                catch { return }
                cancellation.cancel()
            }
            var passed: [(HarborProxyNode, Int)] = []
            var tested = 0
            var closed = true
            let batchSize = HarborMihomoProbeConfiguration.batchLimit
            for start in stride(from: 0, to: eligible.count, by: batchSize) {
                guard !cancellation.isCancelled else { break }
                let wave = Array(eligible[start..<min(start + batchSize, eligible.count)])
                guard let batch = await HarborMihomoProbeBatch.start(nodes: wave, root: root,
                        cancellation: cancellation, underlay: route.underlay) else {
                    if !cancellation.isCancelled { closed = false }
                    break
                }
                await withTaskGroup(of: (HarborProxyNode, HarborNodeDelayReport).self) { group in
                    var queue = HarborProxyLatencyQueue(count: wave.count, limit: parallelism)
                    func submit(_ index: Int) {
                        let node = wave[index]
                        group.addTask {
                            (node, await batch.measure(node, timeoutMilliseconds: limits.vpnGateTimeout * 1_000,
                                                       verifyRelayDownload: verifyRelayDownload))
                        }
                    }
                    for index in queue.initialIndices() { submit(index) }
                    while let (node, report) = await group.next(), !cancellation.isCancelled {
                        if report.performed { tested += 1 }
                        let sample = report.vpnGateMeasurement
                        let first = sample?.firstResponseMilliseconds.map(String.init) ?? "-"
                        let warm = sample?.successfulSamples.map(String.init).joined(separator: ",") ?? "-"
                        let issue = report.issue?.rawValue ?? (report.performed ? "-" : "skipped")
                        let download = sample?.downloadCheck?.bytesPerSecond.map(String.init) ?? "-"
                        let screening = sample.map { String(describing: $0.status) } ?? "-"
                        log("\(route.name) \(node.path) \(node.network) first=\(first) warm=[\(warm)] attempts=\(sample?.warmRequestCount ?? 0) reused=\(sample?.reusedTunnel == true) download_Bps=\(download) screening=\(screening) issue=\(issue)")
                        if let delay = report.milliseconds, let sample,
                           sample.status == .stable || sample.status == .intermittent {
                            passed.append((node, delay))
                        }
                        if let next = queue.nextIndex() { submit(next) }
                    }
                }
                if !(await batch.close()) {
                    closed = false
                    break
                }
            }
            deadline.cancel()
            passed.sort { $0.1 < $1.1 }
            let successful = passed.map(\.0)
            cleanupOK = cleanupOK && closed
            let unique = Set(successful.map { "\($0.host):\($0.port)" })
            usable += unique.count
            log("\(route.name) probe resources released: \(closed)")
            log("\(route.name) tested=\(tested) scheduled=\(eligible.count) usable=\(unique.count) fastest_ms=\(passed.first.map { String($0.1) } ?? "-") deadline_reached=\(cancellation.isCancelled)")
            log("\(route.name) latency test elapsed: \(started.duration(to: .now))")
            if closed, args[9] == "download", let node = successful.first {
                let observation = await verifyDownload(node, path: route, root: root)
                cleanupOK = cleanupOK && observation
            }
            if closed, let base = route.base, base.protocolName != "wireguard", !successful.isEmpty {
                let verified = await verifySelection(base: base, successful: successful, binary: binary, root: root)
                cleanupOK = cleanupOK && verified
            }
        }
        log("Usable samples: \(usable), verification and cleanup checks passed: \(cleanupOK)")
        return usable > 0 && cleanupOK
    }

    private static func verifyDownload(_ node: HarborProxyNode, path: Route, root: URL) async -> Bool {
        guard let batch = await HarborMihomoProbeBatch.start(nodes: [node], root: root,
            cancellation: HarborLatencyCancellation(), underlay: path.underlay, exposeProxy: true) else {
            log("\(path.name) \(node.path) download probe unavailable")
            return false
        }
        var downloaded = false
        if let port = batch.proxyPort, await verifyHTTPS(through: port) {
            do {
                let sample = try await HarborProxyDownload.measure(port: port, seconds: 45, cancelled: { false })
                downloaded = true
                let rate = String(format: "%.2f", sample.mebibytesPerSecond)
                log("\(path.name) \(node.path) download \(sample.bytes) bytes at \(rate) MiB/s")
            } catch {
                log("\(path.name) \(node.path) download failed: \(error.localizedDescription)")
            }
        } else {
            log("\(path.name) \(node.path) download prewarm failed")
        }
        let released = await batch.close()
        return downloaded && released
    }

    @MainActor
    private static func verifySelection(base: HarborProxyNode, successful: [HarborProxyNode],
                                        binary: URL, root: URL) async -> Bool {
        guard let port = HarborNodeLatencyTester.reservePortRange(3) else { return false }
        defer { HarborNodeLatencyTester.releasePortRange(port, count: 3) }
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        var verified = false
        do {
            try await core.start(nodes: [base], selectedID: base.id, httpPort: port,
                                 controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            let pid = core.snapshot?.pid
            var usable = 0
            for node in successful.prefix(2) {
                _ = try await core.selectCompatibility(node: node, closeOld: true, relayRoute: .native(base))
                let selected = pid != nil && core.snapshot?.pid == pid && core.snapshot?.selectedID == node.id
                guard selected, await verifyHTTPS(through: port) else { continue }
                usable += 1
                let location = await HarborNodeGeoIPResolver.exitLocation(socksPort: port + 1,
                    cancellation: HarborLatencyCancellation())
                log("Resident \(node.path) \(node.network) verified, exit country=\(location?.verifiedCountryCode ?? "-")")
            }
            _ = try await core.select(id: base.id)
            verified = usable > 0 && core.snapshot?.selectedID == base.id && core.snapshot?.pid == pid
            try await core.stop()
        } catch {
            try? await core.stop()
            log("Resident verification failed: \(String(reflecting: type(of: error)))")
        }
        let released = !HarborLoopbackTCP.isListening(port) && !HarborLoopbackTCP.isListening(port + 1) && !core.hasState
        log("Resident returned to native selection: \(verified), resources released: \(released)")
        return verified && released
    }

    private static func verifyHTTPS(through port: Int) async -> Bool {
        for (target, expected) in [("https://www.gstatic.com/generate_204", "204"),
                                   ("https://www.cloudflare.com/cdn-cgi/trace", "200")] {
            let outcome = try? await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"), arguments: [
                "--disable", "--silent", "--output", "/dev/null", "--noproxy", "", "--max-time", "32",
                "--proxy", "http://127.0.0.1:\(port)", "--proto", "=https", "--write-out", "%{http_code}",
                "--url", target], timeout: 33, outputLimit: 12)
            if let outcome, outcome.status == 0, String(decoding: outcome.data, as: UTF8.self) == expected { return true }
        }
        return false
    }

    private static func log(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
}
