import CryptoKit
import Darwin
import Foundation
import Testing
@testable import CodexHarborCore

@Suite("Network proxy failure and recovery")
struct HarborProxyReliabilityTests {
    @Test("Download samples exclude setup time and preserve a bounded partial transfer")
    func downloadSamples() throws {
        let complete = try HarborProxyDownload.sample(status: 0, metrics: "200 4194304 6.0 8.0")
        #expect(complete.isComplete)
        #expect(complete.mebibytesPerSecond == 2)
        let partial = try HarborProxyDownload.sample(status: 28, metrics: "200 524288 30.0 45.0")
        #expect(!partial.isComplete)
        #expect(partial.bytes == 524288)
        #expect(abs(partial.mebibytesPerSecond - 0.5 / 15) < 0.0001)
        #expect(throws: HarborProxyError.self) {
            try HarborProxyDownload.sample(status: 28, metrics: "200 1000 30.0 45.0")
        }
        #expect(throws: HarborProxyError.self) {
            try HarborProxyDownload.sample(status: 0, metrics: "403 4194304 6.0 8.0")
        }
    }

    @Test("Screening accepts a complete 128 KiB download and rejects a truncated sample")
    func screeningDownloadSample() throws {
        let size = HarborVPNGateProbePolicy.downloadSampleBytes
        let sample = try HarborProxyDownload.sample(status: 0, metrics: "200 131072 1.0 3.0", requestedBytes: size)
        #expect(sample.isComplete)
        #expect(sample.mebibytesPerSecond * 1_048_576 == 65_536)
        #expect(throws: HarborProxyError.self) {
            try HarborProxyDownload.sample(status: 28, metrics: "200 65536 1.0 5.0", requestedBytes: size)
        }
    }

    @Test("Loopback readiness waits for asynchronous connects and rejects closed listeners")
    func loopbackReadiness() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length)
            }
        }
        try #require(bound == 0)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &length)
            }
        }
        try #require(named == 0)
        let port = Int(UInt16(bigEndian: address.sin_port))
        #expect(!HarborLoopbackTCP.isListening(port))
        try #require(Darwin.listen(fd, 128) == 0)
        let flags = Darwin.fcntl(fd, F_GETFL)
        try #require(flags >= 0)
        try #require(Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0)
        for _ in 0..<50 {
            let connected = HarborLoopbackTCP.isListening(port)
            #expect(connected)
            let client = Darwin.accept(fd, nil, nil)
            if client >= 0 { Darwin.close(client) }
        }
        #expect(!HarborLoopbackTCP.isListening(0))
        #expect(!HarborLoopbackTCP.isListening(65_536))
        #expect(HarborProxyLatencyPolicy.runtimeListenerStartupTimeoutMilliseconds >
                HarborProxyLatencyPolicy.listenerStartupTimeoutMilliseconds)
    }

    @Test("Child commands bound output, waiting time, and cancellation")
    func childProcessLimits() async throws {
        let yes = URL(fileURLWithPath: "/usr/bin/yes")
        let sleep = URL(fileURLWithPath: "/bin/sleep")
        let start = ContinuousClock.now
        await #expect(throws: HarborProxyError.self) {
            _ = try await HarborProxyCommand.run(yes, arguments: [], timeout: 3, outputLimit: 4_096)
        }
        await #expect(throws: HarborProxyError.self) {
            _ = try await HarborProxyCommand.run(sleep, arguments: ["10"], timeout: 0.1)
        }
        let command = Task { try await HarborProxyCommand.run(sleep, arguments: ["10"], timeout: 8) }
        try await Task.sleep(for: .milliseconds(100))
        command.cancel()
        await #expect(throws: CancellationError.self) { _ = try await command.value }
        // Contention from 261 concurrent Swift tests can delay process scheduling.
        // Timeout and cancellation errors are asserted individually above.
        #expect(start.duration(to: .now) < .seconds(12))
        let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/echo"),
                                                     arguments: ["ready"], timeout: 2)
        #expect(result.status == 0)
        #expect(String(decoding: result.data, as: UTF8.self) == "ready\n")
    }

    @Test("HTTP rejects oversized streams and unexpected HTTP responses")
    func boundedHTTP() async throws {
        let data = try await fixture("success")
        #expect(data == Data("ready".utf8))
        for path in ["oversize-header", "oversize-stream", "invalid-status"] {
            await #expect(throws: HarborProxyError.self) { _ = try await fixture(path) }
        }
    }

    @Test("A stalled HTTP request finishes on time or when canceled")
    func boundedHTTPWaiting() async throws {
        let start = ContinuousClock.now
        let timed = await #expect(throws: URLError.self) { _ = try await fixture("stall", timeout: 0.15) }
        #expect(timed?.code == .timedOut)
        let pending = Task { try await fixture("stall", timeout: 8) }
        try await Task.sleep(for: .milliseconds(100))
        pending.cancel()
        await #expect(throws: CancellationError.self) { _ = try await pending.value }
        // Shared macOS CI runners can be delayed by concurrent tests; preserve
        // a finite wall-clock bound without assuming sub-3-second scheduling.
        #expect(start.duration(to: .now) < .seconds(12))
    }

    @Test("Denied decryption cannot make a saved configuration writable")
    func unreadableConfigurationRemainsIntact() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("state.enc")
        let key = SymmetricKey(size: .bits256)
        let first = HarborProxyStateFile(url: path, emptyState: [String](), legacyState: { nil }, keyProvider: { _ in key })
        #expect(try await first.load().isEmpty)
        try await first.save(["saved subscription"], generation: 2)
        try await first.save(["stale write"], generation: 1)
        let original = try Data(contentsOf: path)
        let denied = HarborProxyStateFile(url: path, emptyState: [String](), legacyState: { ["legacy"] }, keyProvider: { _ in
            throw HarborProxyError.invalid("key denied")
        })
        await #expect(throws: HarborProxyError.self) { _ = try await denied.load() }
        await #expect(throws: HarborProxyError.self) { try await denied.save([], generation: 1) }
        #expect(try Data(contentsOf: path) == original)
        let restored = HarborProxyStateFile(url: path, emptyState: [String](), legacyState: { nil }, keyProvider: { _ in key })
        #expect(try await restored.load() == ["saved subscription"])
    }

    @Test("Proxy restore preserves third-party endpoints, bypass edits and PAC")
    func selectiveRestore() {
        let original: [String: Any] = ["ExceptionsList": ["localhost", "*.example.test"]]
        let managed: [String: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 18080,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 18080,
            "SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 18081,
            "ExceptionsList": ["localhost", "build.internal"]
        ]
        var current = managed
        current["HTTPProxy"] = "localhost"
        current["HTTPPort"] = 19080
        current["ProxyAutoConfigEnable"] = 1
        current["ProxyAutoConfigURLString"] = "https://settings.example.test/proxy.pac"
        current["ExceptionsList"] = ["build.internal", "new.internal"]
        let restored = HarborSystemProxyNetworkSetup.restoreValues(current: current, original: original, managed: managed)
        #expect(restored["HTTPPort"] as? Int == 19080)
        #expect(restored["HTTPSEnable"] == nil)
        #expect(restored["SOCKSEnable"] == nil)
        #expect(restored["ProxyAutoConfigEnable"] as? Int == 1)
        #expect(restored["ProxyAutoConfigURLString"] as? String == "https://settings.example.test/proxy.pac")
        #expect(restored["ExceptionsList"] as? [String] == ["new.internal", "*.example.test"])
        #expect(!HarborSystemProxyNetworkSetup.usesLoopback(restored, httpPort: 18080))
    }

    @Test("Hosts aliases only bypass private addresses and yield to forced proxy rules")
    func localAliases() {
        let hosts = """
            127.0.0.1 workspace.test # local site
            192.168.11.20 NAS.internal drive.home
            fd00::9 machine.internal
            ::1 localhost
            203.0.113.40 public.example.test
            10.1.1.8 api.example.test
            """
        let aliases = HarborProxyDomainRules.localHostAliases(in: hosts, forced: ["example.test"])
        #expect(Set(aliases) == ["workspace.test", "nas.internal", "drive.home", "machine.internal", "localhost"])
        let bypass = HarborSystemProxyNetworkSetup.desiredBypass(
            ["*", "*.example.test", "example.test", "private.test"], automatic: ["nas.internal", "NAS.internal"],
            forced: ["api.example.test"])
        #expect(bypass == ["example.test", "private.test", "nas.internal"])
        let nativeBypass = HarborSystemProxyNetworkSetup.desiredBypass(
            ["*.example.test", "private.test"], automatic: ["localhost"], forced: [])
        #expect(nativeBypass == ["*.example.test", "private.test", "localhost"])
        #expect(HarborSystemProxyNetworkSetup.forcedDomainConflicts(
            ["api.example.test", "other.test"], bypass: nativeBypass) == ["api.example.test"])
        #expect(HarborProxyDomainRules.localHostAddresses(in: "203.0.113.42 workspace.test",
            includePublicAddresses: true) == ["workspace.test": ["203.0.113.42"]])
    }

    @Test("Rotation preserves the running profile and transfers its favorite without reusing its ID")
    func rotatingCredentials() throws {
        var existing = HarborProxyNode(id: "active", name: "Old", protocolName: "trojan", host: "node.example.test",
                                       port: 443, credential: "old", security: "tls", subscriptionID: "source")
        existing.customName = "Main"
        var replacement = existing
        replacement.id = "incoming"
        replacement.credential = "new"
        replacement.customName = nil
        let result = HarborProxySubscriptionReconciler.replace(
            current: [existing], incoming: [replacement], subscriptionID: "source",
            selectedID: existing.id, keepActiveConnection: true, preferredNodeIDs: [existing.id])
        let updated = try #require(result.nodes.first { $0.subscriptionID == "source" })
        #expect(result.retainedActiveNode)
        #expect(result.selectedID == existing.id)
        #expect(result.nodes.first { $0.id == existing.id }?.credential == "old")
        #expect(updated.id != existing.id)
        #expect(updated.customName == existing.customName)
        #expect(result.rotatedFavoriteIDs[existing.id] == updated.id)
    }

    @Test("Packaged runtimes validate new proxy routing and hosts rules without opening listeners")
    func packagedRoutingConfig() throws {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        let geo = resources.appendingPathComponent("GeoData/\(architecture)")
        let mihomo = resources.appendingPathComponent("Mihomo/\(architecture)/mihomo")
        try #require(FileManager.default.isExecutableFile(atPath: mihomo.path))
        try #require(FileManager.default.fileExists(atPath: geo.appendingPathComponent("geoip.dat").path))
        try #require(FileManager.default.fileExists(atPath: geo.appendingPathComponent("geosite.dat").path))
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("harbor-routing-\(UUID().uuidString)")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        try fm.createSymbolicLink(at: directory.appendingPathComponent("GeoIP.dat"),
                                  withDestinationURL: geo.appendingPathComponent("geoip.dat"))
        try fm.createSymbolicLink(at: directory.appendingPathComponent("GeoSite.dat"),
                                  withDestinationURL: geo.appendingPathComponent("geosite.dat"))
        let file = directory.appendingPathComponent("dry-config.json")
        let certificate = directory.appendingPathComponent("fixture.crt")
        let privateKey = directory.appendingPathComponent("fixture.key")
        let openssl = try HarborProxyCommand.runBlocking(URL(fileURLWithPath: "/usr/bin/openssl"),
            arguments: ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=offline.test", "-out", certificate.path, "-keyout", privateKey.path],
            timeout: 6, outputLimit: 8_192, captureDiagnostics: true)
        try #require(openssl.status == 0)
        let pem = try String(contentsOf: certificate, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let key = try String(contentsOf: privateKey, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = """
        client
        dev tun
        proto tcp
        remote 192.0.2.1 443
        <ca>
        \(pem)
        </ca>
        <cert>
        \(pem)
        </cert>
        <key>
        \(key)
        </key>
        """
        let node = HarborProxyNode(name: "test", protocolName: "openvpn", host: "192.0.2.1", port: 443,
                                  credential: Data(profile.utf8).base64EncodedString(), network: "tcp")
        let config = try HarborMihomoConfig.make(node: node, httpPort: 19200, ruleMode: true,
            forcedProxyDomains: ["proxy.example.test"], localHosts: ["nas.internal"],
            verificationHost: "health.example.test", localHostAddresses: ["nas.internal": ["192.168.1.2"]])
        #expect(HarborMihomoConfig.matches(configuration: config, node: node))
        let protectedOpenVPN = try HarborGatewayConfiguration.protectMihomo(config,
            ports: [18080, 18081, 19200, 19201], aliases: ["nas.internal"])
        try protectedOpenVPN.write(to: file)
        let openVPN = try HarborProxyCommand.runBlocking(
            mihomo, arguments: ["-t", "-d", directory.path, "-f", file.path], timeout: 8,
            outputLimit: 16_384, captureDiagnostics: true)
        #expect(openVPN.status == 0, Comment(rawValue: String(decoding: openVPN.data.prefix(800), as: UTF8.self)))

        let ordinary = HarborProxyNode(name: "test", protocolName: "vless", host: "192.0.2.2", port: 443,
                                      credential: "00000000-0000-0000-0000-000000000001")
        var outbound = try HarborMihomoCatalog.outbound(for: ordinary)
        outbound["name"] = "selected"
        let ordinaryConfig = try JSONSerialization.data(withJSONObject: [
            "port": 19202, "socks-port": 19203, "bind-address": "127.0.0.1",
            "allow-lan": false, "mode": "rule", "proxies": [outbound],
            "rules": ["DOMAIN,proxy.example.test,selected", "MATCH,selected"]
        ] as [String: Any], options: [.withoutEscapingSlashes])
        try HarborGatewayConfiguration.protectMihomo(ordinaryConfig,
            ports: [18080, 18081, 19202, 19203], aliases: ["nas.internal"]).write(to: file)
        let check = try HarborProxyCommand.runBlocking(mihomo,
            arguments: ["-t", "-d", directory.path, "-f", file.path], timeout: 8, outputLimit: 16_384,
            captureDiagnostics: true)
        #expect(check.status == 0, Comment(rawValue: String(decoding: check.data.prefix(800), as: UTF8.self)))
    }

    @Test("A partial or stale observation retains the IP without claiming a verified country")
    func observeIPWithoutGeolocation() {
        let node = HarborProxyNode(name: "fixture", protocolName: "trojan", host: "node.example.test", port: 443,
                                  credential: "example")
        let observation = HarborProxyExitLocation(location: .init(ip: "203.0.113.1", countryCode: "ZZ"),
                                                   endpointSignature: node.endpointSignature,
                                                   resolvedServerIP: "192.0.2.1")
        #expect(observation.verifiedLocation(for: node) == nil)
        #expect(observation.observedLocation(for: node)?.ip == "203.0.113.1")
        #expect(observation.observedLocation(for: node, resolvedServerIP: "192.0.2.2") == nil)
        #expect(observation.needsRefresh(for: node))
    }

    private func fixture(_ path: String, timeout: TimeInterval = 2) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HarborHTTPFixture.self]
        config.connectionProxyDictionary = [:]
        let url = URL(string: "https://harbor-fixture.test/\(path)")!
        return try await HarborProxyHTTPBody.data(for: URLRequest(url: url), configuration: config,
                                                  limit: 64, timeout: timeout, status: 200..<201).0
    }
}

private final class HarborHTTPFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "harbor-fixture.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let scenario = url.lastPathComponent
        let headers = scenario == "oversize-header" ? ["Content-Length": "129"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: scenario == "invalid-status" ? 503 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch scenario {
        case "stall": return
        case "oversize-stream":
            client.urlProtocol(self, didLoad: Data(repeating: 65, count: 32))
            client.urlProtocol(self, didLoad: Data(repeating: 66, count: 33))
        case "oversize-header": break
        default: client.urlProtocol(self, didLoad: Data("ready".utf8))
        }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
