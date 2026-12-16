import CryptoKit
import Darwin
import Foundation
import Network
import Testing
import CodexHarborCore
@testable import HarborProxyRuntime

@Suite("Mihomo 3.0 resident core", .serialized)
@MainActor
struct HarborMihomoResidentCoreTests {
    private final class ReleaseEvidence {
        var ports: [Int] = []
    }

    private func node(_ id: String) -> HarborProxyNode {
        .init(id: id, name: id, protocolName: "vless", host: "127.0.0.1",
              port: 9, credential: "11111111-2222-4333-8444-555555555555")
    }

    @Test("Clash YAML and expanded share links preserve connection-affecting options")
    func importedOutbounds() async throws {
        let uuid = "11111111-2222-4333-8444-555555555555"
        let ss = Data("aes-128-gcm:fixture%20password".utf8).base64EncodedString()
        let content = """
        mixed-port: 7890
        proxies:
          - {name: Fixture, type: socks5, server: 127.0.0.1, port: 9, username: fixture, password: 0007}
          - {name: Unsafe, type: http, server: 127.0.0.1, port: 9, skip-cert-verify: true}
          - {name: Circular, type: http, server: 127.0.0.1, port: 9, dialer-proxy: HARBOR-PROXY}
        rules: [MATCH,DIRECT]
        """
        let yaml = HarborProxyLinks.parseReport(content)
        #expect(yaml.rejected == 2)
        let yamlNode = try #require(yaml.nodes.first)
        let yamlOutbound = try HarborMihomoCatalog.outbound(for: yamlNode)
        #expect(yamlOutbound["password"] as? String == "0007")
        #expect(yamlOutbound["type"] as? String == "socks5")
        let links = HarborProxyLinks.parseReport("""
        vless://\(uuid)@127.0.0.1:9?type=xhttp&path=%2Ffixture&mode=packet-up
        vless://\(uuid)@127.0.0.1:9?type=httpupgrade&path=%2Fupgrade
        ss://\(ss)@127.0.0.1:9/?plugin=v2ray-plugin%3Bmode%3Dwebsocket%3Btls%3Bhost%3Dfixture.invalid
        hysteria2://fixture@127.0.0.1:9?sni=fixture.invalid
        tuic://\(uuid):fixture@127.0.0.1:9?congestion_control=bbr&alpn=h3
        http://fixture:secret@127.0.0.1:9
        socks5://fixture:secret@127.0.0.1:9
        """)
        #expect(links.rejected == 0)
        try #require(links.nodes.count == 7)
        let values = try links.nodes.map(HarborMihomoCatalog.outbound)
        #expect((values[0]["xhttp-opts"] as? [String: Any])?["mode"] as? String == "packet-up")
        #expect((values[1]["ws-opts"] as? [String: Any])?["v2ray-http-upgrade"] as? Bool == true)
        #expect(values[2]["password"] as? String == "fixture%20password")
        #expect(values[2]["plugin"] as? String == "v2ray-plugin")
        #expect(HarborProxyLinks.parse("ss://\(ss)@127.0.0.1:9/?plugin=unknown%3Boption%3Dvalue").isEmpty)
        #expect(HarborProxyLinks.parse("vless://\(uuid)@127.0.0.1:9?foo=unsupported").isEmpty)
        let archived = try JSONDecoder().decode(HarborProxyNode.self, from: JSONEncoder().encode(links.nodes[2]))
        #expect(archived.endpointSignature == links.nodes[2].endpointSignature)
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        let data = try JSONSerialization.data(withJSONObject: ["proxies": values + [yamlOutbound], "rules": ["MATCH,REJECT"]],
                                              options: .withoutEscapingSlashes)
        try HarborProxyPrivateFile.write(data, to: config)
        let result = try await HarborProxyCommand.run(binary, arguments: ["-t", "-d", root.path, "-f", config.path],
                                                      timeout: 8, outputLimit: 2048)
        #expect(result.status == 0, "Fixture core configuration check: \(String(decoding: result.data, as: UTF8.self))")
    }

    @Test("Ordinary WireGuard and consented Hysteria2 imports reach the actual Mihomo configuration")
    func ordinaryWireGuardAndHysteria2() async throws {
        let key = Data(repeating: 11, count: 32).base64EncodedString()
        let peer = Data(repeating: 22, count: 32).base64EncodedString()
        let conf = """
        [Interface]
        PrivateKey = \(key)
        Address = 2001:db8::2/64
        [Peer]
        PublicKey = \(peer)
        AllowedIPs = ::/1, 8000::/1
        Endpoint = 127.0.0.1:25000
        PersistentKeepalive = 15
        """
        let report = HarborProxyLinks.detailedReport(conf)
        #expect(report.rejected == 0)
        let wg = try #require(report.nodes.first)
        #expect(wg.protocolName == "wireguard")
        #expect(!HarborIndependentWARP.isBuiltIn(wg))
        #expect(wg.network == "udp")
        let outbound = try HarborMihomoCatalog.outbound(for: wg)
        #expect(outbound["ipv6"] as? String == "2001:db8::2/64")
        #expect(outbound["allowed-ips"] as? [String] == ["::/0"])
        #expect(outbound["persistent-keepalive"] as? Int == 15)
        #expect(outbound["udp"] as? Bool == true)
        let yaml = """
        proxies:
          - name: YAML fixture
            type: wireguard
            server: 127.0.0.1
            port: 25000
            private-key: "\(key)"
            public-key: "\(peer)"
            ipv6: "2001:db8::2/64"
            allowed-ips: ["::/0"]
            persistent-keepalive: 15
        """
        let yamlNode = try #require(HarborProxyLinks.parse(yaml).first)
        #expect(yamlNode.endpointSignature == wg.endpointSignature)
        let encoded = Data(conf.utf8).base64EncodedString()
        let wrapped = stride(from: 0, to: encoded.count, by: 32).map { i in
            String(encoded.dropFirst(i).prefix(32))
        }.joined(separator: "\n")
        #expect(HarborProxyLinks.parse(wrapped).first?.endpointSignature == wg.endpointSignature)
        let second = try #require(HarborProxyLinks.parse(conf.replacingOccurrences(of: key,
            with: Data(repeating: 33, count: 32).base64EncodedString())).first)
        #expect(HarborProxyNodeDeduplication.newNodes([yamlNode, second], excluding: [wg]).map(\.id) == [second.id])
        #expect(HarborProxyNodeDeduplication.onePerAddress([wg, second]).count == 2)
        #expect(HarborProxyLinks.detailedReport(conf.replacingOccurrences(of: key, with: "bad")).issueSummary.contains("32 字节"))
        #expect(HarborProxyLinks.detailedReport(conf.replacingOccurrences(of: "::/1, 8000::/1", with: "::/1")).rejected == 1)
        #expect(HarborProxyLinks.detailedReport(conf + "\nPostUp = echo invalid").rejected == 1)
        let v4 = try #require(HarborProxyLinks.parse(conf.replacingOccurrences(of: "2001:db8::2/64", with: "10.0.0.2/24")
            .replacingOccurrences(of: "::/1, 8000::/1", with: "0.0.0.0/1, 128.0.0.0/1")).first)
        #expect(try HarborMihomoCatalog.outbound(for: v4)["allowed-ips"] as? [String] == ["0.0.0.0/0"])
        let hy = "hysteria2://fixture@127.0.0.1:25001/?sni=fixture.invalid&insecure=1&alpn=h3&obfs=none#Fixture"
        let strict = HarborProxyLinks.detailedReport(hy)
        #expect(strict.nodes.isEmpty)
        #expect(strict.issueSummary.contains("TLS"))
        let hyNode = try #require(HarborProxyLinks.detailedReport(hy, allowInsecureHysteria2: true).nodes.first)
        let hyOutbound = try HarborMihomoCatalog.outbound(for: hyNode)
        #expect(hyOutbound["skip-cert-verify"] as? Bool == true)
        #expect(hyOutbound["alpn"] as? [String] == ["h3"])
        #expect(hyOutbound["obfs"] == nil)
        #expect(hyNode.allowInsecureHysteria2 == true)
        var revoked = hyNode
        revoked.allowInsecureHysteria2 = nil
        #expect(throws: HarborProxyError.self) { try HarborMihomoCatalog.outbound(for: revoked) }
        let roundTrip = try JSONDecoder().decode(HarborProxyNode.self, from: JSONEncoder().encode(hyNode))
        #expect(roundTrip.endpointSignature == hyNode.endpointSignature)
        let secured = try #require(HarborProxyLinks.parse(hy.replacingOccurrences(of: "insecure=1", with: "insecure=0")).first)
        #expect(try HarborMihomoCatalog.outbound(for: secured)["skip-cert-verify"] as? Bool == false)

        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-wireguard-import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        let configData = try HarborMihomoProbeConfiguration.make(nodes: [wg, v4, hyNode],
            controllerPort: 29180, secret: String(repeating: "x", count: 32))
        try HarborProxyPrivateFile.write(configData, to: config)
        let checked = try await HarborProxyCommand.run(binary, arguments: ["-t", "-d", root.path, "-f", config.path],
                                                       timeout: 8, outputLimit: 2048)
        #expect(checked.status == 0, "Bundled Mihomo rejected the imported fixture configuration")
    }

    @Test("A slow old-connection cleanup leaves selector confirmations independent")
    func asynchronousSelectorCleanup() async throws {
        actor Controller {
            var selected = "A"
            var cleanup: String?
            var finished = false
            func select(_ name: String) { selected = name }
            func closeOld(excluding name: String, cutoff: Date) async throws {
                cleanup = name
                try await Task.sleep(for: .milliseconds(450))
                finished = true
            }
        }
        let controller = Controller()
        let queue = HarborMihomoSelectionQueue(read: { await controller.selected },
            write: { await controller.select($0) }, close: { try await controller.closeOld(excluding: $0, cutoff: $1) })
        #expect(await queue.submit("B") == .selected("B"))
        #expect(await queue.submit("A", closeOld: false) == .selected("A"))
        #expect(await controller.selected == "A")
        #expect(await controller.finished == false)
        try await Task.sleep(for: .milliseconds(550))
        #expect(await controller.cleanup == "B")
        #expect(await controller.finished)
    }

    @Test("Subscription quota handles unlimited totals, expiry, and exhausted traffic")
    func subscriptionQuota() {
        let parsed = HarborProxySubscriptionUsage.parse("upload=10; download=20; total=50; expire=1900000000")
        #expect(parsed?.remainingBytes == 20)
        #expect(parsed?.expiresAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(HarborProxySubscriptionUsage.parse("total=0; expire=0") == nil)
        #expect(HarborProxySubscriptionUsage.parse("upload=9223372036854775807;download=5;total=3")?.remainingBytes == 0)
    }

    @Test("Stable internal names and strict parameter conversion")
    func catalog() throws {
        var a = node("a")
        let name = HarborMihomoCatalog.internalName(for: a)
        a.customName = "Renamed"
        #expect(HarborMihomoCatalog.internalName(for: a) == name)
        #expect(HarborMihomoCatalog.internalName(for: node("b")) != name)
        a.network = "ws"
        a.security = "tls"
        a.path = "/fixture"
        a.headerHost = "example.test"
        let value = try HarborMihomoCatalog.outbound(for: a)
        #expect(value["tls"] as? Bool == true)
        #expect(value["skip-cert-verify"] as? Bool == false)
        #expect((value["ws-opts"] as? [String: Any])?["path"] as? String == "/fixture")
        a.network = "unsupported"
        #expect(throws: HarborProxyError.self) { try HarborMihomoCatalog.outbound(for: a) }
    }

    @Test("WireGuard import preserves keys, endpoint, addresses and refuses executable hooks")
    func wireGuardImport() throws {
        let privateKey = Data(repeating: 17, count: 32).base64EncodedString()
        let publicKey = Data(repeating: 23, count: 32).base64EncodedString()
        let profileText = """
        [Interface]
        PrivateKey = \(privateKey)
        Address = 10.10.0.2/32, fd00::2/128
        DNS = 1.1.1.1
        MTU = 1280
        [Peer]
        PublicKey = \(publicKey)
        Endpoint = [2001:db8::1]:2408
        AllowedIPs = 0.0.0.0/0, ::/0
        PersistentKeepalive = 25
        """
        let profile = try HarborWARPWireGuardProfile(importing: profileText, reserved: [1, 2, 3])
        let value = try profile.outbound(name: "fixture")
        #expect(value["type"] as? String == "wireguard")
        #expect(value["port"] as? Int == 2408)
        #expect(value["ip"] as? String == "10.10.0.2/32")
        #expect(value["private-key"] as? String == privateKey)
        #expect(value["reserved"] as? [UInt8] == [1, 2, 3])
        #expect(throws: HarborProxyError.self) {
            try HarborWARPWireGuardProfile(importing: profileText.replacingOccurrences(
                of: "MTU = 1280", with: "PostUp = echo invalid"))
        }
        #expect(throws: HarborProxyError.self) {
            try HarborWARPWireGuardProfile(importing: profileText.replacingOccurrences(
                of: "0.0.0.0/0", with: "10.0.0.0/8"))
        }
    }

    @Test("OpenVPN maps supported directives and refuses silent security downgrades")
    func strictOpenVPN() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-openvpn-config-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let certURL = root.appendingPathComponent("cert.pem")
        let keyURL = root.appendingPathComponent("key.pem")
        let generated = try await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/openssl"),
            arguments: ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=harbor-test", "-keyout", keyURL.path, "-out", certURL.path],
            timeout: 10, outputLimit: 1024)
        try #require(generated.status == 0)
        let cert = try String(contentsOf: certURL, encoding: .utf8)
        let key = try String(contentsOf: keyURL, encoding: .utf8)
        let raw = """
        client
        dev tun
        proto tcp-client
        remote 127.0.0.1 9
        nobind
        persist-key
        persist-tun
        resolv-retry infinite
        cipher AES-128-CBC
        data-ciphers AES-128-GCM:AES-128-CBC
        data-ciphers-fallback AES-128-CBC
        auth SHA256
        tun-mtu 1400
        ping 10
        ping-restart 60
        hand-window 20
        tran-window 30
        <ca>
        \(cert)
        </ca>
        <cert>
        \(cert)
        </cert>
        <key>
        \(key)
        </key>
        """
        func relay(_ profile: String, proto: String = "tcp") -> HarborProxyNode {
            .init(id: "relay", name: "fixture", protocolName: "openvpn", host: "127.0.0.1",
                port: 9, credential: Data(profile.utf8).base64EncodedString(), network: proto)
        }
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        for proto in ["tcp", "udp"] {
            let fixture = relay(proto == "udp" ? raw.replacingOccurrences(of: "tcp-client", with: "udp") : raw, proto: proto)
            let outbound = try HarborNativeOpenVPN.outbound(for: fixture, name: "fixture")
            #expect(outbound["proto"] as? String == proto)
            #expect(outbound["mtu"] as? Int == 1400)
            #expect(outbound["ping-restart"] as? Int == 60)
            #expect(outbound["handshake-timeout"] as? Int == 20)
            #expect(outbound["data-ciphers-fallback"] as? String == "AES-128-CBC")
            let config = try JSONSerialization.data(withJSONObject: [
                "allow-lan": false, "proxies": [outbound], "rules": ["MATCH,fixture"]
            ], options: [.sortedKeys, .withoutEscapingSlashes])
            let file = root.appendingPathComponent("fixture.json")
            try config.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            // Capture the parser diagnostic only for this synthetic, disposable fixture.
            let checked = try HarborProxyCommand.runBlocking(binary,
                arguments: ["-t", "-d", root.path, "-f", file.path], timeout: 10,
                outputLimit: 16_384, captureDiagnostics: true)
            if checked.status != 0 {
                print("Synthetic OpenVPN fixture diagnostic: \(String(decoding: checked.data, as: UTF8.self))")
            }
            #expect(checked.status == 0)
            // Validate the actual formal connection builder, not merely a
            // hand-written parser fixture. Native underlays are embedded in
            // the same engine, with an explicit non-recursive dialer.
            let wg = try HarborWARPWireGuardProfile(importing: """
            [Interface]
            PrivateKey = \(Data(repeating: 17, count: 32).base64EncodedString())
            Address = 10.0.0.2/32
            [Peer]
            PublicKey = \(Data(repeating: 23, count: 32).base64EncodedString())
            Endpoint = 127.0.0.1:9
            AllowedIPs = 0.0.0.0/0
            """).node()
            for base in [node("native-base"), wg] {
                let formal = try HarborMihomoConfig.make(node: fixture, httpPort: 18080,
                    nativeUnderlay: base, ruleMode: false)
                let doc = try #require(JSONSerialization.jsonObject(with: formal) as? [String: Any])
                let proxies = try #require(doc["proxies"] as? [[String: Any]])
                #expect(proxies.count == 2)
                #expect(proxies.first?["dialer-proxy"] as? String == "underlay")
                #expect(proxies.last?["name"] as? String == "underlay")
                #expect(proxies.last?["type"] as? String == (base.id == wg.id ? "wireguard" : "vless"))
                #expect(proxies.last?["dialer-proxy"] == nil)
                try HarborProxyPrivateFile.replace(formal, at: file)
                let validated = try HarborProxyCommand.runBlocking(binary,
                    arguments: ["-t", "-d", root.path, "-f", file.path], timeout: 10, outputLimit: 1024)
                #expect(validated.status == 0)
                #expect(throws: HarborProxyError.self) {
                    try HarborMihomoConfig.make(node: fixture, httpPort: 18080,
                        underlaySocksPort: 18081, nativeUnderlay: base)
                }
            }
            #expect(throws: HarborProxyError.self) {
                try HarborMihomoConfig.make(node: fixture, httpPort: 18080, nativeUnderlay: fixture)
            }
        }
        // Actual isolated resident with a disposable OpenVPN auxiliary.
        // No external network or real account is used.
        let port = try #require(stride(from: 36000, through: 36990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let ordinary = node("ordinary")
        let fixture = relay(raw)
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        do {
            try await core.start(nodes: [ordinary, fixture], selectedID: fixture.id,
                httpPort: port, controllerPort: port + 2, ruleMode: false, forcedDomains: [], relayRoute: .direct)
            let first = try #require(core.snapshot)
            #expect(first.auxiliaryRouteID == "direct")
            func helper() throws -> (HarborProcessIdentity, Int) {
                let doc = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:
                    root.appendingPathComponent("mihomo-resident.json"))) as? [String: Any])
                let aux = try #require(doc["auxiliary"] as? [String: Any])
                let data = try JSONSerialization.data(withJSONObject: try #require(aux["identity"]))
                return (try JSONDecoder().decode(HarborProcessIdentity.self, from: data),
                    try #require(aux["port"] as? Int))
            }
            let initial = try helper()
            #expect(initial.0.isCurrent && initial.0.matchesExecutable(at: binary))
            #expect(initial.0.pid != first.pid)
            #expect(HarborLoopbackTCP.isListening(initial.1))
            #expect(try await core.select(id: ordinary.id) == .selected(HarborMihomoCatalog.internalName(for: ordinary)))
            await core.maintainAuxiliary()
            #expect(!initial.0.isCurrent && !HarborLoopbackTCP.isListening(initial.1))
            #expect(core.snapshot?.pid == first.pid)
            let route = HarborVPNGateResidentRoute.native(node("explicit-underlay"))
            #expect(try await core.selectCompatibility(node: fixture, relayRoute: route) == .selected(HarborMihomoCatalog.internalName(for: fixture)))
            #expect(core.snapshot?.auxiliaryRouteID == route.routeID)
            let attached = try helper()
            #expect(attached.0.isCurrent && attached.0.pid != first.pid)
            #expect(core.snapshot?.pid == first.pid)
            var special = node("xray-only-base")
            special.security = "tls"
            special.sni = "fixture.invalid"
            special.flow = "xtls-rprx-vision-udp443"
            let chained = HarborVPNGateResidentRoute.xray(special)
            #expect(throws: HarborProxyError.self) {
                try HarborVPNGateAuxiliaryConfiguration.make(node: fixture, route: chained,
                    port: 19601, protectedPorts: [port, port + 1, port + 2])
            }
            await #expect(throws: HarborProxyError.self) {
                try await core.selectCompatibility(node: fixture, relayRoute: chained)
            }
            #expect(attached.0.isCurrent)
            #expect(core.snapshot?.auxiliaryRouteID == route.routeID)
            #expect(core.snapshot?.pid == first.pid)
            let adopted = HarborMihomoResidentCore(executable: binary, root: root)
            try await adopted.recover()
            #expect(adopted.snapshot?.pid == first.pid)
            #expect(adopted.snapshot?.auxiliaryRouteID == route.routeID)
            #expect(try helper().0 == attached.0)
            #expect(try await adopted.select(id: ordinary.id) == .selected(HarborMihomoCatalog.internalName(for: ordinary)))
            await adopted.maintainAuxiliary()
            #expect(!attached.0.isCurrent && !HarborLoopbackTCP.isListening(attached.1))
            try await adopted.stop()
            #expect(!HarborLoopbackTCP.isListening(port))
        } catch {
            try? await core.stop()
            throw error
        }
        for directive in ["remote-cert-tls server", "verify-x509-name expected name",
                          "auth-user-pass", "ca /tmp/cert.pem", "up /tmp/script",
                          "plugin /tmp/plugin", "route 10.0.0.0 255.0.0.0",
                          "remote 127.0.0.1 10", "tls-version-min 1.3"] {
            let invalid = relay(raw + "\n" + directive)
            #expect(throws: HarborProxyError.self) {
                try HarborNativeOpenVPN.outbound(for: invalid, name: "fixture")
            }
            #expect(throws: HarborProxyError.self) {
                try HarborMihomoConfig.make(node: invalid, httpPort: 18080)
            }
        }
    }

    @Test("Controller-only isolated probe validates real binary, rejects cycles, and releases its process")
    func isolatedProbe() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-probe-fixture-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let port = try #require(stride(from: 34000, through: 34990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
        })
        let secret = UUID().uuidString + UUID().uuidString
        let priv = Data(repeating: 17, count: 32).base64EncodedString()
        let pub = Data(repeating: 23, count: 32).base64EncodedString()
        let warp = try HarborWARPWireGuardProfile(importing: """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32
        [Peer]
        PublicKey = \(pub)
        Endpoint = 127.0.0.1:9
        AllowedIPs = 0.0.0.0/0
        PersistentKeepalive = 5
        """).node()
        let normal = node("fixture")
        let config = try HarborMihomoProbeConfiguration.make(nodes: [normal, warp], controllerPort: port, secret: secret)
        let parsed = try #require(JSONSerialization.jsonObject(with: config) as? [String: Any])
        #expect(parsed["port"] == nil && parsed["socks-port"] == nil && parsed["tun"] == nil)
        #expect(parsed["rules"] as? [String] == ["MATCH,REJECT"])
        let singleHTTP = try HarborMihomoProbeConfiguration.make(nodes: [normal], controllerPort: port,
                                                                 secret: secret, exposeProxy: true)
        let httpConfig = try #require(JSONSerialization.jsonObject(with: singleHTTP) as? [String: Any])
        #expect(httpConfig["mixed-port"] as? Int == port + 1)
        #expect(httpConfig["rules"] as? [String] == ["MATCH,\(HarborMihomoCatalog.internalName(for: normal))"])
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoProbeConfiguration.make(nodes: [normal, warp], controllerPort: port,
                                                   secret: secret, exposeProxy: true)
        }
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoProbeConfiguration.make(nodes: [normal], controllerPort: port, secret: secret, underlay: .native(normal))
        }
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoProbeConfiguration.make(nodes: [normal, normal], controllerPort: port, secret: secret)
        }
        let many = (0..<500).map { node("ordinary-\($0)") }
        let bulk = try HarborMihomoProbeConfiguration.make(nodes: many, controllerPort: port, secret: secret)
        let bulkObject = try #require(JSONSerialization.jsonObject(with: bulk) as? [String: Any])
        #expect((bulkObject["proxies"] as? [[String: Any]])?.count == 500)
        let file = root.appendingPathComponent("fixture.json")
        try HarborProxyPrivateFile.write(config, to: file)
        let engine = Process()
        engine.executableURL = binary
        engine.arguments = ["-d", root.path, "-f", file.path]
        engine.standardOutput = FileHandle.nullDevice
        engine.standardError = FileHandle.nullDevice
        try engine.run()
        defer { if engine.isRunning { _ = HarborProxyCommand.stopBlocking(engine) } }
        let api = try HarborMihomoController(port: port, secret: secret)
        let deadline = ContinuousClock.now + .seconds(5)
        while !HarborLoopbackTCP.isListening(port), engine.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(try await api.selected() == "REJECT")
        #expect(!HarborLoopbackTCP.isListening(port + 1))
        let url = try #require(URL(string: "http://192.0.2.1/"))
        // No real VPN endpoint; these are deliberately failing probes.
        do {
            _ = try await api.delay(name: HarborMihomoCatalog.internalName(for: warp), provider: false,
                url: url, timeoutMilliseconds: 1000)
            Issue.record("Synthetic WireGuard unexpectedly passed")
        } catch {}
        let task = Task {
            try await api.delay(name: HarborMihomoCatalog.internalName(for: warp), provider: false,
                url: url, timeoutMilliseconds: 20_000)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        switch await task.result {
        case .success: Issue.record("Cancelled synthetic probe unexpectedly passed")
        case .failure: break
        }
        #expect(try await api.selected() == "REJECT")
        await api.close()
        #expect(await HarborProxyCommand.stop(engine))
        #expect(!engine.isRunning)
        #expect(!HarborLoopbackTCP.isListening(port))
    }

    @Test("Imported WARP participates in the real resident Selector without MASQUE enrollment")
    func importedWARPResident() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-wg-selector-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let port = try #require(stride(from: 33000, through: 33990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let priv = Data(repeating: 17, count: 32).base64EncodedString()
        let pub = Data(repeating: 23, count: 32).base64EncodedString()
        let profile = try HarborWARPWireGuardProfile(importing: """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32
        [Peer]
        PublicKey = \(pub)
        Endpoint = 127.0.0.1:9
        AllowedIPs = 0.0.0.0/0
        Reserved = 1, 2, 3
        """)
        let warp = try profile.node()
        #expect(HarborIndependentWARP.isBuiltIn(warp))
        #expect(try HarborWARPWireGuardProfile.decode(node: warp) == profile)
        #expect(try HarborMihomoCatalog.outbound(for: warp)["type"] as? String == "wireguard")
        let encoded = try JSONEncoder().encode(warp)
        #expect(try JSONDecoder().decode(HarborProxyNode.self, from: encoded).endpointSignature == warp.endpointSignature)
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        do {
            let normal = node("normal")
            try await core.start(nodes: [normal, warp], selectedID: normal.id, httpPort: port,
                controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            let first = try #require(core.snapshot)
            #expect(try await core.select(id: warp.id) == .selected(HarborMihomoCatalog.internalName(for: warp)))
            #expect(core.snapshot?.selectedEndpointSignature == warp.endpointSignature)
            #expect(core.snapshot?.pid == first.pid)
            do {
                _ = try await core.delay(id: warp.id, url: URL(string: "http://192.0.2.1/")!,
                    timeoutMilliseconds: 100, endpointSignature: warp.endpointSignature)
                Issue.record("Special probe must not run on resident core")
            } catch {}
            #expect(try await core.select(id: normal.id) == .selected(HarborMihomoCatalog.internalName(for: normal)))
            #expect(core.snapshot?.pid == first.pid)
            try await core.stop()
            #expect(!HarborLoopbackTCP.isListening(port))
            #expect(!HarborLoopbackTCP.isListening(port + 1))
            try fm.removeItem(at: root)
        } catch {
            try? await core.stop()
            if core.snapshot == nil { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("An offline Agent starts, selects and restarts with safe background exit cleanup")
    func idleStartup() async throws {
        let fm = FileManager.default
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-idle-start-\(UUID())")
        let executable = root.appendingPathComponent("mihomo")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: binary, to: executable)
        let port = try #require(stride(from: 35000, through: 35990, by: 4).shuffled().first { port in
            (port...port + 2).allSatisfy { !HarborLoopbackTCP.isListening($0) }
        })
        let restoring = AsyncStream<Void>.makeStream()
        let restorePermission = AsyncStream<Void>.makeStream()
        defer { restorePermission.continuation.finish() }
        var restoreAttempts = 0
        let agent = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in true }, quitRestoration: {
            restoreAttempts += 1
            if restoreAttempts == 1 { throw CocoaError(.fileWriteNoPermission) }
            restoring.continuation.yield(())
            for await _ in restorePermission.stream {}
        })
        await agent.start()
        await agent.recoveryCycleForTesting(networkAvailable: false)
        let start = HarborProxyAgentRequest(.startMihomoResident(nodes: [], selectedID: nil,
            httpPort: port, controllerPort: port + 2, ruleMode: false, forcedDomains: [], localHostAddresses: [:]))
        let decoded = try JSONDecoder().decode(HarborProxyAgentRequest.self, from: JSONEncoder().encode(start))
        do {
            let started = await agent.handle(decoded, peerPID: getpid())
            #expect(started.errorCode == nil)
            #expect(started.snapshot?.supportsMihomoIdleStart == true)
            let idle = try #require(started.snapshot?.mihomoResident)
            let pid = try #require(idle.pid)
            #expect(idle.ready && idle.selectedID == nil)
            #expect((port...port + 2).allSatisfy(HarborLoopbackTCP.isListening))

            let added = node("first-node")
            let updated = await agent.handle(.init(.updateMihomoResident(nodes: [added])), peerPID: getpid())
            #expect(updated.errorCode == nil)
            #expect(updated.snapshot?.mihomoResident?.selectedID == nil)
            let selected = await agent.handle(.init(.selectMihomoResident(id: added.id, closeOld: true)), peerPID: getpid())
            #expect(selected.errorCode == nil)
            #expect(selected.snapshot?.mihomoResident?.selectedID == added.id)
            #expect(selected.snapshot?.mihomoResident?.pid == pid)

            let rejectedSession = UUID()
            let rejected = await agent.handle(.init(.finishApplicationQuit), peerPID: getpid(), sessionID: rejectedSession)
            #expect(rejected.errorCode == "APPLICATION_QUIT_CLEANUP_FAILED")
            #expect((port...port + 2).allSatisfy(HarborLoopbackTCP.isListening))
            agent.clientDisconnected(rejectedSession)

            let closingSession = UUID()
            let cleanup = Task {
                await agent.handle(.init(.finishApplicationQuit), peerPID: getpid(), sessionID: closingSession)
            }
            var entered = restoring.stream.makeAsyncIterator()
            _ = await entered.next()
            let pending = await agent.handle(.init(.inspect), peerPID: getpid())
            #expect(pending.errorCode == "AGENT_FINISHING_QUIT")
            #expect((port...port + 2).allSatisfy(HarborLoopbackTCP.isListening))
            agent.clientDisconnected(closingSession)
            restorePermission.continuation.finish()
            let stopped = await cleanup.value
            #expect(stopped.errorCode == nil)
            #expect(stopped.snapshot?.mihomoResident == nil)
            #expect((port...port + 2).allSatisfy { !HarborLoopbackTCP.isListening($0) })
            #expect(HarborProxyLoginPolicy.isQuiescent(root: root))

            let restarted = await agent.handle(decoded, peerPID: getpid(), sessionID: UUID())
            #expect(restarted.errorCode == nil)
            #expect(restarted.snapshot?.mihomoResident?.ready == true)
            #expect(restarted.snapshot?.mihomoResident?.selectedID == nil)
            let final = await agent.handle(.init(.stopMihomoResident), peerPID: getpid())
            #expect(final.errorCode == nil)
            try fm.removeItem(at: root)
        } catch {
            _ = await agent.handle(.init(.stopMihomoResident), peerPID: getpid())
            if HarborProxyLoginPolicy.isQuiescent(root: root) { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("Authenticated runtime commands adopt the same process and preserve the actual selector")
    func agentRuntimeRecovery() async throws {
        let fm = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = repo.appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        try #require(fm.isExecutableFile(atPath: binary.path))
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-agent-selector-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: binary, to: root.appendingPathComponent("mihomo"))
        let port = try #require(stride(from: 32000, through: 32990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let first = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in true })
        let evidence = ReleaseEvidence()
        let restored = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false },
            systemProxyRelease: { evidence.ports.append($0) })
        var identities: [HarborProcessIdentity] = []
        defer {
            for identity in identities where identity.isCurrent &&
                identity.matchesExecutable(at: root.appendingPathComponent("mihomo")) {
                _ = Darwin.kill(identity.pid, SIGTERM)
            }
            if !identities.contains(where: { $0.isCurrent }) { try? fm.removeItem(at: root) }
        }
        let a = node("a"), b = node("b"), c = node("c")
        await first.start()
        let start = await first.handle(.init(.startMihomoResident(nodes: [a, b], selectedID: a.id,
            httpPort: port, controllerPort: port + 2, ruleMode: false, forcedDomains: [],
            localHostAddresses: [:])), peerPID: getpid())
        let initial = try #require(start.snapshot?.mihomoResident)
        let pid = try #require(initial.pid)
        identities.append(try #require(HarborProcessIdentity.capture(pid: pid)))
        #expect(start.errorCode == nil)
        #expect(initial.ready && initial.selectedID == a.id)
        #expect(initial.selectedEndpointSignature == a.endpointSignature)
        #expect(initial.routingPolicy == .init(ruleMode: false, forcedDomains: [], localHostAddresses: [:]))
        let legacy = await first.handle(.init(.openGateway(port: port + 4)), peerPID: getpid())
        #expect(legacy.errorCode == "RESIDENT_RUNTIME_ACTIVE")
        let chosen = await first.handle(.init(.selectMihomoResident(id: b.id, closeOld: true)), peerPID: getpid())
        #expect(chosen.errorCode == nil)
        #expect(chosen.snapshot?.mihomoResident?.selectedID == b.id)
        #expect(chosen.snapshot?.mihomoResident?.pid == pid)
        var changedB = b
        changedB.port = 10
        // Exercise the same runtime dispatcher as the authenticated XPC
        // endpoint, using a payload bigger than the existing 1 MiB limit.
        let bulk = (0..<1000).map { index -> HarborProxyNode in
            var fixture = node("bulk-\(index)")
            fixture.name = String(repeating: "n", count: 1200)
            return fixture
        }
        let request = HarborProxyAgentRequest(.updateMihomoResident(nodes: [a, changedB, c] + bulk))
        let bytes = try JSONEncoder().encode(request)
        try #require(bytes.count > HarborProxyAgentConstants.messageLimit)
        let owner = UUID(), other = UUID(), upload = UUID()
        func rpc(_ command: HarborProxyAgentCommand, session: UUID = owner) async -> HarborProxyAgentReply {
            await first.handle(.init(command), peerPID: getpid(), sessionID: session)
        }
        let digest = Data(SHA256.hash(data: bytes))
        #expect(await rpc(.beginCatalogTransfer(id: upload, length: bytes.count, digest: digest)).errorCode == nil)
        #expect(await rpc(.appendCatalogTransfer(id: upload, offset: 0, chunk: Data([0])), session: other).errorCode != nil)
        #expect(await rpc(.finishCatalogTransfer(id: upload), session: other).errorCode != nil)
        #expect(await rpc(.updateMihomoResident(nodes: [c])).errorCode != nil)
        #expect(await rpc(.inspect).snapshot?.mihomoResident?.catalogRevision == initial.catalogRevision)
        for offset in stride(from: 0, to: bytes.count, by: HarborProxyCatalogTransfer.chunkLimit) {
            let chunk = bytes.subdata(in: offset..<min(offset + HarborProxyCatalogTransfer.chunkLimit, bytes.count))
            let command = HarborProxyAgentCommand.appendCatalogTransfer(id: upload, offset: offset, chunk: chunk)
            #expect(try JSONEncoder().encode(HarborProxyAgentRequest(command)).count <= HarborProxyAgentConstants.messageLimit)
            #expect(await rpc(command).errorCode == nil)
        }
        let updated = await rpc(.finishCatalogTransfer(id: upload))
        #expect(updated.errorCode == nil)
        // An abandoned upload must not modify the active catalog or leave
        // memory occupied for a subsequent authenticated session.
        let abandoned = UUID()
        #expect(await rpc(.beginCatalogTransfer(id: abandoned, length: bytes.count, digest: digest)).errorCode == nil)
        first.clientDisconnected(owner)
        #expect(await rpc(.finishCatalogTransfer(id: abandoned), session: other).errorCode != nil)
        let fresh = UUID()
        #expect(await rpc(.beginCatalogTransfer(id: fresh, length: bytes.count, digest: digest), session: other).errorCode == nil)
        #expect(await rpc(.abortCatalogTransfer(id: fresh), session: other).errorCode == nil)
        first.clientDisconnected(other)
        #expect(updated.snapshot?.mihomoResident?.selectedID == b.id)
        #expect(updated.snapshot?.mihomoResident?.selectedEndpointSignature == b.endpointSignature)
        #expect(updated.snapshot?.mihomoResident?.catalogRevision != initial.catalogRevision)
        // Reject a stale configuration before any outbound network probe.
        let stale = await first.handle(.init(.delayMihomoResident(id: b.id, timeoutMilliseconds: 100,
            endpointSignature: changedB.endpointSignature)), peerPID: getpid())
        #expect(stale.errorCode != nil && stale.count == nil)
        let rulePolicy = HarborMihomoResidentPolicy(ruleMode: false,
            forcedDomains: ["fixture.invalid"], localHostAddresses: [:])
        let routed = await rpc(.updateMihomoRouting(policy: rulePolicy))
        #expect(routed.errorCode == nil)
        #expect(routed.snapshot?.mihomoResident?.routingPolicy == rulePolicy)
        #expect(routed.snapshot?.mihomoResident?.selectedID == b.id)
        #expect(routed.snapshot?.mihomoResident?.pid == pid)
        #expect(routed.snapshot?.mihomoResident?.catalogRevision == updated.snapshot?.mihomoResident?.catalogRevision)
        let invalidPolicy = HarborMihomoResidentPolicy(ruleMode: false,
            forcedDomains: ["invalid,REJECT"], localHostAddresses: [:])
        #expect(await rpc(.updateMihomoRouting(policy: invalidPolicy)).errorCode != nil)
        #expect(await rpc(.inspect).snapshot?.mihomoResident?.routingPolicy == rulePolicy)

        // Simulate interruption after the new configuration was atomically
        // replaced but before the authenticated native reload was issued.
        let journalFile = root.appendingPathComponent("mihomo-resident.json")
        var journal = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journalFile)) as? [String: Any])
        let directoryID = try #require(journal["directoryID"] as? String)
        let configFile = root.appendingPathComponent("resident-" + directoryID).appendingPathComponent("config.json")
        let currentConfig = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any])
        let secret = try #require(currentConfig["secret"] as? String)
        let pendingPolicy = HarborMihomoResidentPolicy(ruleMode: false, forcedDomains: ["recovered.invalid"],
            localHostAddresses: [:])
        let pendingConfig = try HarborMihomoCatalog.configuration(httpPort: port, controllerPort: port + 2,
            secret: secret, ruleMode: false, forcedDomains: pendingPolicy.forcedDomains)
        journal["pendingRouting"] = [
            "digest": Data(SHA256.hash(data: pendingConfig)).base64EncodedString(),
            "policy": try JSONSerialization.jsonObject(with: JSONEncoder().encode(pendingPolicy))
        ]
        try HarborProxyPrivateFile.replace(JSONSerialization.data(withJSONObject: journal), at: journalFile)
        try HarborProxyPrivateFile.replace(pendingConfig, at: configFile)

        // Simulate a replacement Agent object. The running Mihomo process
        // is never stopped during the adoption.
        await restored.start()
        let adopted = await restored.handle(.init(.inspect), peerPID: getpid())
        #expect(adopted.errorCode == nil)
        #expect(adopted.snapshot?.mihomoResident?.selectedID == b.id)
        #expect(adopted.snapshot?.mihomoResident?.pid == pid)
        #expect(adopted.snapshot?.mihomoResident?.selectedEndpointSignature == b.endpointSignature)
        #expect(adopted.snapshot?.mihomoResident?.catalogRevision == updated.snapshot?.mihomoResident?.catalogRevision)
        #expect(adopted.snapshot?.mihomoResident?.routingPolicy == pendingPolicy)
        let recoveredJournal = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journalFile)) as? [String: Any])
        #expect(recoveredJournal["pendingRouting"] == nil)
        #expect(recoveredJournal["configurationDigest"] as? String == Data(SHA256.hash(data: pendingConfig)).base64EncodedString())
        // A ready resident core does not run detached WAN verification
        // or restore system proxy merely because a remote node is unavailable.
        await restored.recoveryCycleForTesting()
        await restored.recoveryCycleForTesting()
        await restored.recoveryCycleForTesting()
        #expect(evidence.ports.isEmpty)
        let afterFailure = await restored.handle(.init(.inspect), peerPID: getpid())
        #expect(afterFailure.snapshot?.mihomoResident?.pid == pid)
        #expect(afterFailure.snapshot?.mihomoResident?.selectedID == b.id)
        let next = await restored.handle(.init(.selectMihomoResident(id: c.id, closeOld: false)), peerPID: getpid())
        #expect(next.errorCode == nil)
        #expect(next.snapshot?.mihomoResident?.selectedID == c.id)
        #expect(next.snapshot?.mihomoResident?.pid == pid)
        let replaced = await restored.handle(.init(.updateMihomoResident(nodes: [changedB, c])), peerPID: getpid())
        #expect(replaced.errorCode == nil)
        let removed = await restored.handle(.init(.selectMihomoResident(id: a.id, closeOld: false)), peerPID: getpid())
        #expect(removed.errorCode != nil)
        let changed = await restored.handle(.init(.selectMihomoResident(id: b.id, closeOld: false)), peerPID: getpid())
        #expect(changed.errorCode == nil)
        #expect(changed.snapshot?.mihomoResident?.selectedEndpointSignature == changedB.endpointSignature)
        #expect(changed.snapshot?.mihomoResident?.pid == pid)
        let stopped = await restored.handle(.init(.stopMihomoResident), peerPID: getpid())
        #expect(stopped.errorCode == nil)
        #expect(stopped.snapshot?.mihomoResident == nil)
        #expect(!HarborLoopbackTCP.isListening(port))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("mihomo-resident.json").path))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("proxy-agent-active").path))
    }

    @Test("Unsupported legacy compatibility nodes cannot launch an Xray helper")
    func auxiliaryLifecycle() async throws {
        let fm = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = repo.appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        try #require(fm.isExecutableFile(atPath: binary.path))
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-native-only-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let port = try #require(stride(from: 35000, through: 35990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let native = node("native")
        var special = node("special")
        special.security = "tls"
        special.sni = "fixture.invalid"
        special.flow = "xtls-rprx-vision-udp443"
        #expect(throws: HarborProxyError.self) { try HarborMihomoCatalog.outbound(for: special) }
        var launches = 0
        let core = HarborMihomoResidentCore(executable: binary, root: root,
            beforeAuxiliaryLaunch: { _ in launches += 1 })
        do {
            try await core.start(nodes: [native], selectedID: native.id, httpPort: port,
                controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            let pid = try #require(core.snapshot?.pid)
            await #expect(throws: HarborProxyError.self) {
                try await core.selectCompatibility(node: special)
            }
            #expect(launches == 0)
            #expect(core.snapshot?.pid == pid)
            #expect(core.snapshot?.selectedID == native.id)
            try await core.stop()
            #expect(!HarborLoopbackTCP.isListening(port))
            try fm.removeItem(at: root)
        } catch {
            try? await core.stop()
            if !core.hasState { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("A staged Mihomo survives reopening and stays live until the fixed ports are reclaimed")
    func stagedMihomoUpgrade() async throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let executable = repo.appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-upgrade-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let port = try #require(stride(from: 36000, through: 36992, by: 8).shuffled().first { base in
            (base...(base + 5)).allSatisfy { !HarborLoopbackTCP.isListening($0) }
        })
        let legacy = try HarborLocalProxyGateway(httpPort: port)
        defer { legacy.stop() }
        let native = node("upgrade")
        let permanent = HarborMihomoResidentCore(executable: executable, root: root)
        var staged = HarborMihomoResidentCore(executable: executable, root: root, upgradeStaging: true)
        do {
            try await legacy.start()
            try await staged.start(nodes: [native], selectedID: native.id, httpPort: port + 3,
                                   controllerPort: port + 5, ruleMode: false, forcedDomains: [], resumeAtLogin: true)
            let stagingPID = try #require(staged.snapshot?.pid)
            #expect(!permanent.hasState)
            #expect(legacy.isReady)
            let adopted = HarborMihomoResidentCore(executable: executable, root: root, upgradeStaging: true)
            try await adopted.recover()
            staged = adopted
            #expect(staged.snapshot?.pid == stagingPID)
            legacy.stop()
            try await permanent.start(nodes: [native], selectedID: native.id, httpPort: port,
                                       controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            #expect(staged.snapshot?.pid == stagingPID)
            #expect(HarborLoopbackTCP.isListening(port + 4))
            try await staged.stop()
            #expect(!staged.hasState && permanent.snapshot?.selectedID == native.id)
            #expect(!HarborLoopbackTCP.isListening(port + 3))

            var compatibilityOnly = node("unsupported")
            compatibilityOnly.security = "tls"
            compatibilityOnly.sni = "fixture.invalid"
            compatibilityOnly.flow = "xtls-rprx-vision-udp443"
            await #expect(throws: HarborProxyError.self) {
                try await permanent.selectCompatibility(node: compatibilityOnly)
            }
            #expect(permanent.snapshot?.selectedID == native.id)
            try await permanent.stop()
            try fm.removeItem(at: root)
        } catch {
            try? await staged.stop()
            try? await permanent.stop()
            if !staged.hasState && !permanent.hasState { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("Actual Mihomo: no preflight, same PID, Provider update retains selection")
    func resident() async throws {
        let fm = FileManager.default
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = repo.appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        try #require(fm.isExecutableFile(atPath: binary.path))
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-selector-test-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        let port = try #require(stride(from: 30000, through: 30990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let a = node("a"), b = node("b"), c = node("c")
        let largeCatalog = [a, b] + (0..<498).map { node("bulk-\($0)") }
        do {
            try await core.start(nodes: largeCatalog, selectedID: a.id, httpPort: port,
                                 controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            let first = try #require(core.snapshot)
            #expect(first.selectedID == a.id)
            #expect(try await core.select(id: b.id) == .selected(HarborMihomoCatalog.internalName(for: b)))
            #expect(core.snapshot?.selectedID == b.id)
            #expect(core.snapshot?.pid == first.pid)
            try await core.update(nodes: [a, c])
            #expect(core.snapshot?.selectedID == b.id)
            #expect(try await core.select(id: c.id, closeOld: false) == .selected(HarborMihomoCatalog.internalName(for: c)))
            #expect(core.snapshot?.pid == first.pid)
            #expect(core.snapshot?.httpPort == port)
            for i in 0..<100 {
                let id = i.isMultiple(of: 2) ? a.id : c.id
                _ = try await core.select(id: id, closeOld: false)
            }
            #expect(core.snapshot?.selectedID == c.id)
            #expect(core.snapshot?.pid == first.pid)
            try core.setResumeAtLogin(false)
            let recordURL = root.appendingPathComponent("mihomo-resident.json")
            let bytes = try HarborProxyPrivateFile.read(recordURL, limit: 1_048_576)
            var record = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            record["bootSession"] = UUID().uuidString
            try HarborProxyPrivateFile.replace(JSONSerialization.data(withJSONObject: record), at: recordURL)
            let nextBoot = HarborMihomoResidentCore(executable: binary, root: root)
            try await nextBoot.recover()
            #expect(nextBoot.loginResumeSuppressed)
            #expect(nextBoot.snapshot == nil)
            #expect(core.snapshot?.pid == first.pid)
            try await core.stop()
            #expect(core.snapshot == nil)
            #expect(!HarborLoopbackTCP.isListening(port))
            #expect(!HarborLoopbackTCP.isListening(port + 1))
            #expect(!HarborLoopbackTCP.isListening(port + 2))
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
            try fm.removeItem(at: root)
        } catch {
            try? await core.stop()
            if core.snapshot == nil { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("Dead listener repair continues after the resident restart limit")
    func deadListenerRepairAfterRestartLimit() async throws {
        let fm = FileManager.default
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-dead-listener-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let executable = root.appendingPathComponent("mihomo")
        try fm.copyItem(at: source, to: executable)
        let port = try #require(stride(from: 30000, through: 30990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1) &&
                !HarborLoopbackTCP.isListening($0 + 2)
        })
        let initial = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in true })
        await initial.start()
        let profile = node("fixture")
        let started = await initial.handle(.init(.startMihomoResident(nodes: [profile], selectedID: profile.id,
            httpPort: port, controllerPort: port + 2, ruleMode: false, forcedDomains: [],
            localHostAddresses: [:])), peerPID: getpid())
        let pid = try #require(started.snapshot?.mihomoResident?.pid)
        let identity = try #require(HarborProcessIdentity.capture(pid: pid))
        defer {
            if identity.isCurrent, identity.matchesExecutable(at: executable) { _ = Darwin.kill(pid, SIGTERM) }
            if !HarborLoopbackTCP.isListening(port) { try? fm.removeItem(at: root) }
        }
        try #require(identity.isCurrent && identity.matchesExecutable(at: executable))
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0..<50 where HarborLoopbackTCP.isListening(port) || HarborLoopbackTCP.isListening(port + 1) {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(!HarborLoopbackTCP.isListening(port) && !HarborLoopbackTCP.isListening(port + 1))

        let url = root.appendingPathComponent("mihomo-resident.json")
        var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        record["restarts"] = Array(repeating: Date.now.timeIntervalSinceReferenceDate, count: 3)
        try HarborProxyPrivateFile.replace(JSONSerialization.data(withJSONObject: record), at: url)
        let evidence = ReleaseEvidence()
        let recovery = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false },
            systemProxyRelease: { evidence.ports.append($0) })
        await recovery.start()
        recovery.clientConnected(UUID())
        let blocked = await recovery.handle(.init(.inspect), peerPID: getpid())
        #expect(blocked.snapshot?.mihomoResident?.recoveryError == "RESIDENT_RESTART_LIMIT")
        await recovery.recoveryCycleForTesting(networkAvailable: false)
        await recovery.recoveryCycleForTesting(networkAvailable: true)
        #expect(evidence.ports == [port, port])
        let stopped = await recovery.handle(.init(.stopMihomoResident), peerPID: getpid())
        #expect(stopped.errorCode == nil)
    }

    @Test("App and resident probes share the same slots and reserve health capacity")
    func sharedProbeCapacity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-probe-slots-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = HarborProxySharedProbeBudget(root: root)
        let agent = HarborProxySharedProbeBudget(root: root)
        var ordinary = try (0..<10).map { _ in
            let lease = try app.tryAcquire()
            return try #require(lease)
        }
        let ordinaryExhausted = try agent.tryAcquire()
        #expect(ordinaryExhausted == nil)
        let httpLease = try agent.tryAcquire(includingReserved: true)
        let socksLease = try app.tryAcquire(includingReserved: true)
        let http = try #require(httpLease)
        let socks = try #require(socksLease)
        let initiallyExhausted = try agent.tryAcquire(includingReserved: true)
        #expect(initiallyExhausted == nil)
        ordinary.removeLast()
        let replacementLease = try agent.tryAcquire()
        let replacement = try #require(replacementLease)
        let completelyExhausted = try app.tryAcquire(includingReserved: true)
        #expect(completelyExhausted == nil)
        withExtendedLifetime((ordinary, http, socks, replacement)) {}
    }

    @Test("A live local connection reports its actual route and matched domain rule")
    func activeRouteDiagnostics() async throws {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-route-diagnostics-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let port = try #require(stride(from: 33000, through: 33990, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1) &&
                !HarborLoopbackTCP.isListening($0 + 2)
        })
        let queue = DispatchQueue(label: "HarborRouteDiagnosticsFixture")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let origin = try NWListener(using: parameters)
        origin.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                guard error == nil, data?.isEmpty == false else { connection.cancel(); return }
                // Keep the connection active after its request reaches the origin.
                let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nx".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
                })
            }
        }
        origin.start(queue: queue)
        defer { origin.cancel() }
        for _ in 0..<40 {
            if let port = origin.port?.rawValue, port > 0, HarborLoopbackTCP.isListening(Int(port)) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let targetPort = try #require(origin.port?.rawValue)
        try #require(targetPort > 0 && HarborLoopbackTCP.isListening(Int(targetPort)))
        let host = "route-diagnostics.invalid"
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        let node = node("route-unused")
        do {
            try await core.start(nodes: [node], selectedID: node.id, httpPort: port, controllerPort: port + 2,
                ruleMode: false, forcedDomains: [], localHostAddresses: [host: ["127.0.0.1"]], directDomains: [host])
            let client = Task {
                try? await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"), arguments: [
                    "--disable", "--silent", "--show-error", "--stderr", "-", "--include",
                    "--max-time", "4", "--noproxy", "", "--proxytunnel",
                    "--proxy", "http://127.0.0.1:\(port)",
                    "http://\(host):\(targetPort)/"
                ], timeout: 4.5, outputLimit: 1024)
            }
            defer { client.cancel() }
            var routes: [HarborProxyRouteObservation] = []
            var observation: HarborProxyRouteObservation?
            for _ in 0..<40 {
                routes = try await core.inspectActiveRoutes()
                observation = routes.first { $0.destination == "\(host):\(targetPort)" }
                if observation != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            if observation == nil, let result = await client.value {
                print("Local route fixture response \(result.status): \(String(decoding: result.data, as: UTF8.self)), routes: \(routes)")
            }
            let route = try #require(observation)
            #expect(route.chains.contains("DIRECT"))
            #expect(route.rulePayload == host)
            #expect(route.rule.lowercased().contains("domain"))
            #expect(route.network.lowercased() == "tcp")
            try await core.stop()
            _ = await client.result
            try fm.removeItem(at: root)
        } catch {
            try? await core.stop()
            if !core.hasState { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("Native automatic selection is opt-in, bounded, and follows catalog replacement")
    func nativeAutomaticSelection() async throws {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Mihomo/arm64/mihomo")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-automatic-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let port = try #require(stride(from: 31200, through: 32196, by: 4).shuffled().first {
            !HarborLoopbackTCP.isListening($0) && !HarborLoopbackTCP.isListening($0 + 1)
                && !HarborLoopbackTCP.isListening($0 + 2)
        })
        let automatic = HarborMihomoCatalog.automaticSelectionID
        let group = HarborMihomoCatalog.automaticGroup
        let nodes = (0..<25).map { node("ordinary-\($0)") }
        let core = HarborMihomoResidentCore(executable: binary, root: root)
        var fixture = core
        do {
            try await core.start(nodes: nodes, selectedID: nodes[0].id, httpPort: port,
                                 controllerPort: port + 2, ruleMode: false, forcedDomains: [])
            let initial = try #require(core.snapshot)
            #expect(initial.routingPolicy?.automaticEnabled == nil)
            #expect(initial.automaticCandidateCount == HarborMihomoCatalog.automaticCandidateLimit)
            await #expect(throws: HarborProxyError.self) { try await core.select(id: automatic) }

            let policy = HarborMihomoResidentPolicy(ruleMode: false, forcedDomains: ["proxy.example"],
                localHostAddresses: [:], directDomains: ["lan.example", "proxy.example"], automaticEnabled: true)
            try await core.updateRouting(policy)
            #expect(core.snapshot?.routingPolicy == policy)
            #expect(core.snapshot?.selectedID == nodes[0].id)
            #expect(try await core.select(id: automatic) == .selected(group))
            #expect(core.snapshot?.selectedID == automatic)
            await core.refreshAutomaticSelection()
            let member = try #require(core.snapshot?.automaticNodeID)
            #expect(nodes.prefix(HarborMihomoCatalog.automaticCandidateLimit).contains { $0.id == member })

            // A scoped node can be outside the default shortlist.
            let scoped = [nodes[23].id, nodes[24].id]
            try await core.update(nodes: nodes, requestedAutomaticIDs: scoped)
            #expect(core.snapshot?.requestedAutomaticIDs == scoped)
            #expect(core.snapshot?.automaticCandidateCount == 2)
            await core.refreshAutomaticSelection()
            #expect(core.snapshot?.automaticNodeID.map(scoped.contains) == true)
            #expect(core.snapshot?.pid == initial.pid)
            try await core.update(nodes: nodes, requestedAutomaticIDs: [])
            #expect(core.snapshot?.requestedAutomaticIDs == [])
            #expect(core.snapshot?.automaticCandidateCount == 0)
            try await core.update(nodes: [], requestedAutomaticIDs: scoped)
            #expect(core.snapshot?.automaticCandidateCount == 0)
            #expect(core.snapshot?.selectedID == automatic)
            await core.refreshAutomaticSelection()
            #expect(core.snapshot?.automaticNodeID == nil)

            let next = node("new-subscription-node")
            try await core.update(nodes: [next], requestedAutomaticIDs: [next.id])
            #expect(core.snapshot?.automaticCandidateCount == 1)
            await core.refreshAutomaticSelection()
            #expect(core.snapshot?.automaticNodeID == next.id)
            #expect(core.snapshot?.pid == initial.pid)

            let recovered = HarborMihomoResidentCore(executable: binary, root: root)
            try await recovered.recover()
            fixture = recovered
            #expect(recovered.snapshot?.selectedID == automatic)
            #expect(recovered.snapshot?.routingPolicy == policy)
            #expect(recovered.snapshot?.requestedAutomaticIDs == [next.id])
            #expect(recovered.snapshot?.pid == initial.pid)
            #expect(try await recovered.select(id: next.id) == .selected(HarborMihomoCatalog.internalName(for: next)))
            #expect(recovered.snapshot?.pid == initial.pid)
            try await recovered.stop()

            let cold = HarborMihomoResidentCore(executable: binary, root: root)
            fixture = cold
            try await cold.start(nodes: [next], selectedID: automatic, httpPort: port,
                                 controllerPort: port + 2, ruleMode: false, forcedDomains: [], directDomains: ["lan.example"])
            #expect(cold.snapshot?.selectedID == automatic)
            #expect(cold.snapshot?.routingPolicy?.directDomains == ["lan.example"])
            try await cold.stop()
            try fm.removeItem(at: root)
        } catch {
            try? await fixture.stop()
            if !fixture.hasState { try? fm.removeItem(at: root) }
            throw error
        }
    }

    @Test("Forced sites win over matching custom direct routes")
    func customDirectPriority() throws {
        let built = try HarborMihomoCatalog.configuration(httpPort: 18080, controllerPort: 19400,
            secret: String(repeating: "x", count: 32), ruleMode: true,
            forcedDomains: ["proxy.example"], localHostAddresses: ["internal.example": ["10.0.0.10"]],
            directDomains: ["proxy.example", "*.LAN.Example", "lan.example"])
        let config = try #require(JSONSerialization.jsonObject(with: built) as? [String: Any])
        let rules = try #require(config["rules"] as? [String])
        let forced = try #require(rules.firstIndex(of: "DOMAIN-SUFFIX,proxy.example,HARBOR-PROXY"))
        let direct = try #require(rules.firstIndex(of: "DOMAIN-SUFFIX,proxy.example,DIRECT"))
        let geo = try #require(rules.firstIndex(of: "GEOSITE,CN,DIRECT"))
        #expect(forced < direct && direct < geo)
        #expect(rules.filter { $0 == "DOMAIN-SUFFIX,lan.example,DIRECT" }.count == 1)
        #expect(rules.contains("DOMAIN,internal.example,DIRECT"))
        #expect(rules.last == "MATCH,HARBOR-PROXY")

        let straight = try HarborMihomoCatalog.configuration(httpPort: 18080, controllerPort: 19400,
            secret: String(repeating: "x", count: 32), ruleMode: false, forcedDomains: ["proxy.example"],
            directMode: true)
        let directConfig = try #require(JSONSerialization.jsonObject(with: straight) as? [String: Any])
        let directRules = try #require(directConfig["rules"] as? [String])
        #expect(directRules.last == "MATCH,DIRECT")
        #expect(directRules.contains("DOMAIN-SUFFIX,proxy.example,HARBOR-PROXY"))
        #expect(directConfig["geodata-mode"] == nil)
        #expect(throws: HarborProxyError.self) {
            try HarborMihomoCatalog.configuration(httpPort: 18080, controllerPort: 19400,
                secret: String(repeating: "x", count: 32), ruleMode: false,
                forcedDomains: [], directDomains: ["https://invalid.example"])
        }
    }
}
