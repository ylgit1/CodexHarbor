import CryptoKit
@testable import HarborProxyRuntime
import Foundation
import Testing
@testable import CodexHarborCore

@Suite("Independent VPN Gate bootstrap")
struct HarborWARPTests {
    private func account() -> HarborWARPAccount {
        let key = P256.Signing.PrivateKey()
        return HarborWARPAccount(
            id: UUID().uuidString,
            privateKey: HarborWARPRegistration.sec1(key).base64EncodedString(),
            peerPublicKey: P256.Signing.PrivateKey().publicKey.derRepresentation.base64EncodedString(),
            ipv4: "172.16.0.2", ipv6: "2606:4700:110::1234")
    }

    private func node() -> HarborProxyNode {
        let profile = """
        client
        dev tun
        proto tcp
        remote 219.100.37.7 443
        <ca>
        -----BEGIN CERTIFICATE-----
        fixture
        -----END CERTIFICATE-----
        </ca>
        <cert>
        -----BEGIN CERTIFICATE-----
        fixture
        -----END CERTIFICATE-----
        </cert>
        <key>
        -----BEGIN PRIVATE KEY-----
        fixture
        -----END PRIVATE KEY-----
        </key>
        """
        return HarborProxyNode(
            name: "volunteer", protocolName: "openvpn", host: "219.100.37.7",
            port: 443, credential: Data(profile.utf8).base64EncodedString(),
            network: "tcp", security: "vpngate-unverified", path: "JP")
    }

    @Test("WARP discovery preserves preferred path and retries QUIC endpoints")
    func discoveryRetries() {
        let preferred = HarborWARPEndpoint(host: "162.159.198.1", transport: .h3)
        let primary = HarborWARPEndpoint.candidates(preferred: preferred)
        let attempts = HarborWARPEndpoint.discoveryAttempts(preferred: preferred)
        #expect(attempts.first == preferred)
        #expect(Array(attempts.prefix(primary.count)) == primary)
        for endpoint in primary {
            #expect(attempts.filter { $0 == endpoint }.count == (endpoint.transport == .h3 ? 3 : 1))
        }
        #expect(HarborWARPEndpoint.discoveryDeadlineSeconds >= 120)
    }

    @Test("A fresh machine has a stable subscription-free WARP node")
    func builtInNode() {
        let node = HarborIndependentWARP.node
        #expect(node.id == HarborIndependentWARP.nodeID)
        #expect(node.subscriptionID.isEmpty)
        #expect(node.protocolName == "warp")
        #expect(HarborIndependentWARP.isBuiltIn(node))
        var imported = node
        imported.id = UUID().uuidString
        #expect(!HarborIndependentWARP.isBuiltIn(imported))
    }

    @Test("Manual WireGuard endpoints are bounded, normalized, and preserve identity")
    func wireGuardEndpointCandidates() throws {
        let profile = try HarborWARPWireGuardProfile(importing: """
        [Interface]
        PrivateKey = \(Data(repeating: 17, count: 32).base64EncodedString())
        Address = 10.0.0.2/32, fd00::2/128
        DNS = 1.1.1.1
        MTU = 1400
        [Peer]
        PublicKey = \(Data(repeating: 23, count: 32).base64EncodedString())
        PresharedKey = \(Data(repeating: 29, count: 32).base64EncodedString())
        Endpoint = 192.0.2.1:2408
        AllowedIPs = 0.0.0.0/0, ::/0
        PersistentKeepalive = 25
        Reserved = 1, 2, 3
        """)
        let candidates = try profile.endpointCandidates("192.0.2.1:2408, [2001:db8::1]:443; EXAMPLE.COM:500\nexample.com:500")
        #expect(candidates.map(\.endpointText) == ["192.0.2.1:2408", "[2001:db8::1]:443", "example.com:500"])
        for candidate in candidates {
            #expect(try candidate.replacingEndpoint(profile.endpointText) == profile)
            #expect(try HarborWARPWireGuardProfile.decode(node: candidate.node()) == candidate)
        }
        for invalid in ["https://example.com:443", "user@example.com:443", "example.com:0",
                        "example.com:443/path", "example.com:443?query=1", "[2001:db8::1]",
                        "192.0.2.2:1,192.0.2.3:1,192.0.2.4:1,192.0.2.5:1,192.0.2.6:1"] {
            #expect(throws: HarborProxyError.self) { try profile.endpointCandidates(invalid) }
        }
        var nodes: [HarborProxyNode] = []
        var mapping: [String: HarborWARPWireGuardProfile] = [:]
        for (index, candidate) in candidates.enumerated() {
            var node = try candidate.node()
            node.id = "harbor-warp-probe-\(index)"
            nodes.append(node)
            mapping[node.id] = candidate
            // These ephemeral nodes may not enter the production catalog.
            #expect(throws: HarborProxyError.self) { try HarborMihomoCatalog.outbound(for: node) }
        }
        let secret = String(repeating: "s", count: 32)
        let data = try HarborMihomoProbeConfiguration.make(nodes: nodes, controllerPort: 19999,
            secret: secret, wireGuardCandidates: mapping)
        let config = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outbounds = try #require(config["proxies"] as? [[String: Any]])
        #expect(outbounds.count == candidates.count)
        #expect(config["port"] == nil && config["socks-port"] == nil)
        for (index, candidate) in candidates.enumerated() {
            #expect(outbounds[index]["type"] as? String == "wireguard")
            #expect(outbounds[index]["server"] as? String == candidate.server)
            #expect(outbounds[index]["port"] as? Int == candidate.port)
            #expect(outbounds[index]["private-key"] as? String == profile.privateKey)
        }
        var mismatch = mapping
        mismatch[nodes[0].id] = candidates[1]
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoProbeConfiguration.make(nodes: nodes, controllerPort: 19999,
                secret: secret, wireGuardCandidates: mismatch)
        }
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoProbeConfiguration.make(nodes: nodes, controllerPort: 19999,
                secret: secret, wireGuardCandidates: [:])
        }
    }

    @Test("Standalone MASQUE uses an authenticated isolated Mihomo and releases it on native selection")
    @MainActor
    func residentMASQUE() async throws {
        let fm = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let executable = repo.appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        try #require(fm.isExecutableFile(atPath: executable.path))
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-masque-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let port = try #require(stride(from: 37000, through: 37990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1) &&
                !HarborLoopbackTCP.isListening($0 + 2)
        })
        let fixture = HarborIndependentWARP.node
        // Synthetic keys, no enrollment or traffic to the remote endpoint.
        let credentials = account()
        let route = HarborVPNGateResidentRoute.masque(account: credentials,
            endpoint: HarborWARPEndpoint(host: "162.159.198.2"))
        let native = HarborProxyNode(id: "ordinary", name: "ordinary", protocolName: "vless",
            host: "127.0.0.1", port: 9, credential: UUID().uuidString)
        let plan = try HarborVPNGateAuxiliaryConfiguration.make(node: fixture, route: route,
            port: 19601, protectedPorts: [port, port + 1, port + 2])
        let cfg = try #require(JSONSerialization.jsonObject(with: plan.configuration) as? [String: Any])
        let proxies = try #require(cfg["proxies"] as? [[String: Any]])
        #expect(proxies.count == 1 && proxies.first?["type"] as? String == "masque")
        #expect(proxies.first?["private-key"] as? String == credentials.privateKey)
        #expect(cfg["port"] == nil && cfg["external-controller"] == nil)
        #expect(cfg["socks-port"] as? Int == plan.port)
        #expect((cfg["rules"] as? [String])?.last == "MATCH,selected")
        #expect(throws: HarborProxyError.self) {
            try HarborVPNGateAuxiliaryConfiguration.make(node: fixture, route: .direct,
                port: 19601, protectedPorts: [])
        }
        let core = HarborMihomoResidentCore(executable: executable, root: root)
        func auxiliaryPort() throws -> Int {
            let doc = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
                root.appendingPathComponent("mihomo-resident.json"))) as? [String: Any])
            let aux = try #require(doc["auxiliary"] as? [String: Any])
            return try #require(aux["port"] as? Int)
        }
        do {
            try await core.start(nodes: [native, fixture], selectedID: fixture.id, httpPort: port,
                controllerPort: port + 2, ruleMode: false, forcedDomains: [], relayRoute: route)
            let pid = try #require(core.snapshot?.pid)
            let first = try auxiliaryPort()
            #expect(core.snapshot?.auxiliaryRouteID == route.routeID)
            #expect(HarborLoopbackTCP.isListening(first))
            #expect(try await core.select(id: native.id) == .selected(HarborMihomoCatalog.internalName(for: native)))
            await core.maintainAuxiliary()
            #expect(!HarborLoopbackTCP.isListening(first))
            #expect(core.snapshot?.pid == pid)
            #expect(try await core.selectCompatibility(node: fixture, relayRoute: route) == .selected(HarborMihomoCatalog.internalName(for: fixture)))
            let second = try auxiliaryPort()
            #expect(HarborLoopbackTCP.isListening(second) && core.snapshot?.pid == pid)
            try await core.stop()
            #expect(!HarborLoopbackTCP.isListening(second) && !HarborLoopbackTCP.isListening(port))
            try fm.removeItem(at: root)
        } catch {
            try? await core.stop()
            if !core.hasState { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("WARP-only config has a local listener and fails identity mismatch")
    func standaloneConfig() throws {
        let value = account()
        let profile = HarborWARPProfile(account: value, endpoint: .init(host: "162.159.198.2"))
        let data = try HarborWARPConfig.make(profile: profile, httpPort: 18080)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let proxies = try #require(object["proxies"] as? [[String: Any]])
        #expect(proxies.count == 1)
        #expect(proxies[0]["type"] as? String == "masque")
        #expect(object["port"] as? Int == 18080)
        #expect(object["socks-port"] as? Int == 18081)
        #expect(object["allow-lan"] as? Bool == false)
        #expect(object["rules"] as? [String] == ["MATCH,warp"])
        #expect(HarborWARPConfig.matches(configuration: data, profile: profile, httpPort: 18080))
        #expect(!HarborWARPConfig.matches(configuration: data, profile: profile, httpPort: 18082))
        let other = HarborWARPProfile(account: value, endpoint: .init(host: "162.159.198.1"))
        #expect(!HarborWARPConfig.matches(configuration: data, profile: other, httpPort: 18080))
    }

    @Test("Trace parsing uses only the dedicated IP field")
    func traceIP() {
        #expect(HarborWARPConnectivity.exitIP(from: Data("ip=1.2.3.4\nwarp=on\n".utf8)) == "1.2.3.4")
        #expect(HarborWARPConnectivity.exitIP(from: Data("other=ip=2.2.2.2\n".utf8)) == nil)
    }

    @Test("Fresh registration switches from WireGuard enrollment to a unique MASQUE public key")
    func registration() async throws {
        let recorder = WARPEnrollmentRecorder()
        let value = try await HarborWARPRegistration.register { try await recorder.respond($0) }
        try value.validate()
        let requests = await recorder.requests
        #expect(requests.count == 2)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[1].httpMethod == "PATCH")
        #expect(requests[0].url?.host == "api.cloudflareclient.com")
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        let first = try #require(try JSONSerialization.jsonObject(with: requests[0].httpBody!) as? [String: Any])
        let second = try #require(try JSONSerialization.jsonObject(with: requests[1].httpBody!) as? [String: Any])
        #expect(first["tunnel_type"] as? String == "wireguard")
        #expect(second["tunnel_type"] as? String == "masque")
        #expect(second["key_type"] as? String == "secp256r1")
        #expect(first["key"] as? String != second["key"] as? String)
        #expect(second["key"] as? String != value.privateKey)
        #expect(second["warp_enabled"] as? Bool == true)
        let serialized = try JSONEncoder().encode(value)
        #expect(!String(decoding: serialized, as: UTF8.self).contains("fixture-token"))
        let otherRecorder = WARPEnrollmentRecorder()
        let other = try await HarborWARPRegistration.register { try await otherRecorder.respond($0) }
        #expect(value.privateKey != other.privateKey)
    }

    @Test("Enrollment failures never echo a provider response containing secrets")
    func registrationFailure() async throws {
        do {
            _ = try await HarborWARPRegistration.register { request in
                (Data(#"{"token":"do-not-display-this"}"#.utf8),
                 HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            Issue.record("Expected a denied registration to fail")
        } catch {
            #expect(error.localizedDescription.contains("403"))
            #expect(!error.localizedDescription.contains("do-not-display-this"))
        }
    }

    @Test("Incomplete or mismatched enrollment cannot create a usable tunnel")
    func badEnrollment() async throws {
        for mode in [WARPEnrollmentRecorder.Failure.missingToken, .wrongID, .missingPeer, .invalidAddress] {
            let recorder = WARPEnrollmentRecorder(failure: mode)
            await #expect(throws: (any Error).self) {
                _ = try await HarborWARPRegistration.register { try await recorder.respond($0) }
            }
        }
    }

    @Test("TCP and QUIC discovery is bounded and keeps the previous success first")
    func endpoints() {
        let preferred = HarborWARPEndpoint(host: "162.159.198.1", transport: .h3)
        let values = HarborWARPEndpoint.candidates(preferred: preferred)
        #expect(values.first == preferred)
        #expect(values.count <= 9)
        #expect(Set(values).count == values.count)
        #expect(values.contains { $0.transport == .h2 })
        #expect(values.contains { $0.transport == .h3 })
        #expect(values.allSatisfy { $0.isValid })
        #expect(!HarborWARPEndpoint(host: "127.0.0.1").isValid)
        #expect(!HarborWARPEndpoint(host: "example.com").isValid)
        #expect(!HarborWARPEndpoint(host: "162.159.198.1", port: 1).isValid)
    }

    @Test("Enrollment and independent HTTP sessions disable implicit system proxies and PAC")
    func proxyIsolation() {
        let direct = HarborProxyHTTP.configuration().connectionProxyDictionary!
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            #expect(direct[key] as? Int == 0)
        }
        let proxied = HarborProxyHTTP.configuration(httpPort: 19080).connectionProxyDictionary!
        #expect(proxied["HTTPSProxy"] as? String == "127.0.0.1")
        #expect(proxied["HTTPSPort"] as? Int == 19080)
        #expect(proxied["ProxyAutoConfigEnable"] as? Int == 0)
        #expect(proxied["SOCKSEnable"] as? Int == 0)
    }

    @Test("A listening port or an ordinary Cloudflare exit is not verified WARP")
    func traceVerification() {
        #expect(HarborProxyHTTP.verifiesWARPTrace(Data("ip=1.2.3.4\nwarp=on\n".utf8)))
        #expect(HarborProxyHTTP.verifiesWARPTrace(Data("warp=plus\n".utf8)))
        #expect(!HarborProxyHTTP.verifiesWARPTrace(Data("warp=off\n".utf8)))
        #expect(!HarborProxyHTTP.verifiesWARPTrace(Data("prefix-warp=on\n".utf8)))
        #expect(!HarborProxyHTTP.verifiesWARPTrace(Data("warp=on-not-really\n".utf8)))
    }

    @Test("OpenVPN embeds WARP without a subscription or a temporary SOCKS dependency")
    func embeddedRoute() throws {
        let value = account(), relay = node()
        let profile = HarborWARPProfile(account: value, endpoint: .init(host: "162.159.198.2"))
        let config = try HarborMihomoConfig.make(node: relay, httpPort: 19080, warpProfile: profile)
        let object = try #require(try JSONSerialization.jsonObject(with: config) as? [String: Any])
        let proxies = try #require(object["proxies"] as? [[String: Any]])
        #expect(proxies.count == 2)
        #expect(proxies[0]["dialer-proxy"] as? String == "warp")
        #expect(proxies[1]["type"] as? String == "masque")
        #expect(proxies[1]["skip-cert-verify"] as? Bool == false)
        #expect(proxies[1]["public-key"] as? String == value.peerPublicKey)
        #expect(proxies.allSatisfy { $0["type"] as? String != "socks5" })
        #expect(HarborMihomoConfig.matches(configuration: config, node: relay, warpProfile: profile))
        #expect(!HarborMihomoConfig.matches(configuration: config, node: relay))
        let other = HarborWARPProfile(account: value, endpoint: .init(host: "162.159.198.1"))
        #expect(!HarborMihomoConfig.matches(configuration: config, node: relay, warpProfile: other))
        #expect(profile.routeID != other.routeID)
        #expect(throws: (any Error).self) {
            try HarborMihomoConfig.make(node: relay, httpPort: 19080, underlaySocksPort: 19083, warpProfile: profile)
        }
    }

    @Test("Bundled Mihomo accepts the generated EC private key and both transports")
    func bundledCoreAcceptsConfig() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let binary = root.appendingPathComponent("Resources/Mihomo/\(arch)/mihomo")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-warp-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = account()
        for transport in [HarborWARPEndpoint.Transport.h2, .h3] {
            let profile = HarborWARPProfile(account: value, endpoint: .init(host: "162.159.198.2", transport: transport))
            let raw = try HarborWARPConfig.make(profile: profile, httpPort: 19080)
            let data = try HarborGatewayConfiguration.protectMihomo(raw,
                ports: [18080, 18081, 19080, 19081], verificationOutbound: "warp")
            let config = directory.appendingPathComponent("config.json")
            try data.write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
            let process = Process()
            process.executableURL = binary
            process.arguments = ["-t", "-d", directory.path, "-f", config.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }
}

private actor WARPEnrollmentRecorder {
    enum Failure: Sendable { case missingToken, wrongID, missingPeer, invalidAddress }
    var requests: [URLRequest] = []
    let failure: Failure?
    let id = UUID().uuidString
    let peer = P256.Signing.PrivateKey().publicKey.pemRepresentation

    init(failure: Failure? = nil) { self.failure = failure }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let payload: [String: Any]
        if request.httpMethod == "POST" {
            payload = failure == .missingToken ? ["id": id] : ["id": id, "token": "fixture-token"]
        } else {
            payload = [
                "id": failure == .wrongID ? UUID().uuidString : id,
                "config": [
                    "peers": failure == .missingPeer ? [] : [["public_key": peer]],
                    "interface": ["addresses": ["v4": failure == .invalidAddress ? "example.com" : "172.16.0.2"]]
                ]
            ]
        }
        return (try JSONSerialization.data(withJSONObject: payload),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
