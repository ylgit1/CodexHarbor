import Foundation
import SQLite3
import Testing
@testable import CodexHarborCore

@Suite("Independent network proxy")
struct HarborNetworkProxyTests {
    @Test("System proxy writes use networksetup and restore the saved disabled endpoints")
    func systemProxyNetworkSetupRoundTrip() throws {
        let original: [String: Any] = [
            "HTTPEnable": 0, "HTTPProxy": "127.0.0.1", "HTTPPort": 10808,
            "HTTPSEnable": 0, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 10808,
            "SOCKSEnable": 0, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 10808,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
            "ExceptionsList": ["localhost"]
        ]
        var managed = original
        managed["HTTPEnable"] = 1; managed["HTTPPort"] = 18080
        managed["HTTPSEnable"] = 1; managed["HTTPSPort"] = 18080
        managed["SOCKSEnable"] = 1; managed["SOCKSPort"] = 18081

        #expect(HarborSystemProxyNetworkSetup.commands(current: original, desired: managed) == [
            ["-setwebproxy", "127.0.0.1", "18080"], ["-setwebproxystate", "on"],
            ["-setsecurewebproxy", "127.0.0.1", "18080"], ["-setsecurewebproxystate", "on"],
            ["-setsocksfirewallproxy", "127.0.0.1", "18081"],
            ["-setsocksfirewallproxystate", "on"]
        ])
        #expect(HarborSystemProxyNetworkSetup.commands(current: managed, desired: original) == [
            ["-setwebproxy", "127.0.0.1", "10808"], ["-setwebproxystate", "off"],
            ["-setsecurewebproxy", "127.0.0.1", "10808"], ["-setsecurewebproxystate", "off"],
            ["-setsocksfirewallproxy", "127.0.0.1", "10808"],
            ["-setsocksfirewallproxystate", "off"]
        ])
        #expect(HarborSystemProxyNetworkSetup.commands(current: managed, desired: managed)?.isEmpty == true)
        #expect(HarborSystemProxyNetworkSetup.matches(managed, managed))

        var partiallyRestored = managed
        partiallyRestored["HTTPPort"] = 10808
        #expect(HarborSystemProxyNetworkSetup.recoverable(
            partiallyRestored, original: original, managed: managed))
        partiallyRestored["HTTPProxy"] = "other.example"
        #expect(!HarborSystemProxyNetworkSetup.recoverable(
            partiallyRestored, original: original, managed: managed))

        let fresh: [String: Any] = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        #expect(HarborSystemProxyNetworkSetup.matches(
            ["HTTPEnable": 0, "HTTPProxy": "127.0.0.1", "HTTPPort": 18080,
             "HTTPSEnable": 0, "SOCKSEnable": 0], fresh))
        #expect(HarborSystemProxyNetworkSetup.commands(
            current: managed, desired: fresh)?.contains(["-setwebproxystate", "off"]) == true)
        #expect(HarborSystemProxyNetworkSetup.commands(
            current: managed, desired: ["HTTPEnable": 1]) == nil)

        var withoutBypass = managed
        withoutBypass["ExceptionsList"] = [String]()
        #expect(HarborSystemProxyNetworkSetup.commands(
            current: managed, desired: withoutBypass) == [["-setproxybypassdomains", "Empty"]])
    }

    @Test("A real-proxy failure retains its safe diagnostic reason")
    func failedRealProbeReason() {
        let result = HarborProxyProbeResult(
            milliseconds: nil, realTested: true,
            realFailureReason: "HTTPS 超时（TLS / WebSocket / 上游网络）"
        )
        #expect(!result.succeeded)
        #expect(result.realFailureReason?.contains("超时") == true)
    }
    @Test("A single transient failure is pending rather than unavailable")
    func realLatencyAvailabilityStates() {
        let untested = HarborProxyProbeResult(milliseconds: nil, realTested: false)
        let pending = HarborProxyProbeResult(milliseconds: nil, realTested: true,
            consecutiveRealFailures: 1)
        let unavailable = HarborProxyProbeResult(milliseconds: nil, realTested: true,
            consecutiveRealFailures: 2)
        let recovered = HarborProxyProbeResult(milliseconds: 184, realTested: true,
            consecutiveRealFailures: 0)
        #expect(!untested.isConfirmedUnavailable && !untested.isAwaitingRetry)
        #expect(pending.isAwaitingRetry && !pending.isConfirmedUnavailable)
        #expect(unavailable.isConfirmedUnavailable && !unavailable.isAwaitingRetry)
        #expect(recovered.succeeded && !recovered.isConfirmedUnavailable)
    }

    @Test("Failed exit IP lookups back off instead of blocking for one hour")
    func exitGeoIPRetryBackoff() {
        #expect(HarborProxyGeoIPPolicy.exitParallelCount == 4)
        #expect(HarborProxyGeoIPPolicy.retryInterval(afterFailures: 1) == 10)
        #expect(HarborProxyGeoIPPolicy.retryInterval(afterFailures: 2) == 60)
        #expect(HarborProxyGeoIPPolicy.retryInterval(afterFailures: 3) == 600)
        #expect(HarborProxyGeoIPPolicy.retryInterval(afterFailures: 4) == 3600)
        #expect(HarborProxyGeoIPPolicy.retryInterval(afterFailures: 99) == 3600)
    }

    @Test("Workbench fits the minimum-height desktop window without clipping")
    func compactDashboardLayout() {
        let compact = HarborDashboardSizing.resolve(width: 805, height: 585)
        #expect(compact.compact)
        #expect(compact.requiredHeight <= 585)
        #expect(compact.flowHeight >= 208)
        #expect(compact.cardHeight >= 228)
        let regular = HarborDashboardSizing.resolve(width: 1300, height: 900)
        #expect(!regular.compact)
        #expect(regular.cardHeight == 270)
        #expect(regular.requiredHeight <= 900)
    }

    @Test("Compact node rows keep the node name readable at minimum window size")
    func proxyTableAdaptsToWindow() {
        #expect(HarborProxyTableSizing.usesCompactRows(workspaceWidth: 764))
        #expect(HarborProxyTableSizing.usesCompactRows(workspaceWidth: 949))
        #expect(!HarborProxyTableSizing.usesCompactRows(workspaceWidth: 950))
        #expect(!HarborProxyTableSizing.usesCompactRows(workspaceWidth: 1080))
    }

    @Test("Real proxy delay has bounded concurrency and request timeouts")
    func measuredProxyDurationLabel() {
        #expect(HarborProxyMeasurementLabel.measured(197) == "197 ms")
        #expect(HarborProxyMeasurementLabel.explanation.contains("Mihomo"))
        #expect(HarborProxyMeasurementLabel.explanation.contains("HTTPS"))
        #expect(HarborProxyLatencyPolicy.parallelCount == 12)
        #expect(HarborProxyLatencyPolicy.requestTimeoutSeconds == 5)
        #expect(HarborProxyLatencyPolicy.realPingRequestCount == 2)
        #expect(HarborProxyLatencyPolicy.realPingPauseMilliseconds == 100)
        #expect(HarborProxyLatencyPolicy.listenerStartupTimeoutMilliseconds == 3_000)
        #expect(HarborProxyLatencyPolicy.goodUpperBoundMilliseconds == 1_500)
        #expect(HarborProxyLatencyPolicy.warningUpperBoundMilliseconds == 2_000)
        let result = HarborProxyProbeResult(milliseconds: 1_650)
        #expect(result.milliseconds == 1_650)
        #expect(result.succeeded)
    }

    @Test("Real proxy probe queue refills each completed slot without a wave barrier")
    func proxyProbeQueueRefills() {
        var queue = HarborProxyLatencyQueue(count: 65, limit: HarborProxyLatencyPolicy.parallelCount)
        #expect(Array(queue.initialIndices()) == Array(0..<12))
        #expect(queue.initialIndices().isEmpty)
        #expect(queue.nextIndex() == 12)
        #expect(queue.nextIndex() == 13)
        #expect(queue.initialIndices().isEmpty)
        #expect((0..<51).compactMap { _ in queue.nextIndex() } == Array(14..<65))
        #expect(queue.nextIndex() == nil)

        var small = HarborProxyLatencyQueue(count: 2, limit: 32)
        #expect(Array(small.initialIndices()) == [0, 1])
        #expect(small.nextIndex() == nil)
        var empty = HarborProxyLatencyQueue(count: 0, limit: 32)
        #expect(empty.initialIndices().isEmpty)
        #expect(empty.nextIndex() == nil)
    }

    @Test("OpenVPN probes respect the shared engine, CPU and RAM limits")
    func openVPNParallelismIsBounded() {
        let gib: UInt64 = 1_024 * 1_024 * 1_024
        let policy = HarborProxyLatencyPolicy.openVPNParallelCount
        #expect(policy(8, 16 * gib) == HarborProxyLatencyPolicy.temporaryEngineLimit)
        #expect(policy(10, 32 * gib) == 4)
        #expect(policy(8, 8 * gib) == 3)
        #expect(policy(8, 4 * gib) == 2)
        #expect(policy(2, 16 * gib) == 2)
        #expect(policy(1, 16 * gib) == 1)

        var queue = HarborProxyLatencyQueue(count: 24, limit: policy(8, 16 * gib))
        #expect(Array(queue.initialIndices()) == Array(0..<4))
        #expect(queue.nextIndex() == 4)
        #expect(queue.nextIndex() == 5)
        #expect((0..<18).compactMap { _ in queue.nextIndex() } == Array(6..<24))
        #expect(queue.nextIndex() == nil)
    }

    @Test("Real ping uses v2rayN's selected URL and its default on invalid configuration")
    func v2rayNRealPingTarget() {
        let configured = Data(#"{"SpeedTestItem":{"SpeedPingTestUrl":"http://www.msftconnecttest.com/connecttest.txt"}}"#.utf8)
        #expect(HarborProxyRealPingTarget.resolve(v2rayNConfigurationData: configured).absoluteString
                == "http://www.msftconnecttest.com/connecttest.txt")
        #expect(HarborProxyRealPingTarget.resolve(v2rayNConfigurationData: nil)
                == HarborProxyRealPingTarget.defaultURL)
        let invalid = Data(#"{"SpeedTestItem":{"SpeedPingTestUrl":"file:///etc/passwd"}}"#.utf8)
        #expect(HarborProxyRealPingTarget.resolve(v2rayNConfigurationData: invalid)
                == HarborProxyRealPingTarget.defaultURL)
    }

    @Test("Exit-region batches have a deadline even for very large subscriptions")
    func exitRegionBatchDeadline() {
        #expect(HarborProxyGeoIPPolicy.exitBatchDeadlineSeconds(nodeCount: 1) >= 75)
        #expect(HarborProxyGeoIPPolicy.exitBatchDeadlineSeconds(nodeCount: .max) == 300)
        #expect(HarborProxyGeoIPPolicy.exitBatchDeadlineSeconds(nodeCount: 16)
            > HarborProxyGeoIPPolicy.exitBatchDeadlineSeconds(nodeCount: 2))
    }

    @Test("Failed real probes use bounded retry backoff")
    func failedProbeRetryPolicy() {
        let now = Date(timeIntervalSince1970: 100_000)
        let firstFailure = HarborProxyProbeResult(
            milliseconds: nil, checkedAt: now,
            realTested: true, realCheckedAt: now, consecutiveRealFailures: 1
        )
        #expect(!firstFailure.shouldRetryFailure(now: now.addingTimeInterval(599)))
        #expect(firstFailure.shouldRetryFailure(now: now.addingTimeInterval(600)))
        #expect(firstFailure.effectiveRealCheckedAt == now)
        let repeated = HarborProxyProbeResult(
            milliseconds: nil, checkedAt: now, realTested: true,
            consecutiveRealFailures: 4
        )
        #expect(!repeated.shouldRetryFailure(now: now.addingTimeInterval(86_399)))
        #expect(repeated.shouldRetryFailure(now: now.addingTimeInterval(86_400)))
    }

    @Test("Server GeoIP cache stays valid only for the unchanged resolved IP")
    func serverGeoIPCache() {
        let stored = HarborProxyIPLocation(ip: "8.8.8.8", countryCode: "us")
        #expect(stored.matches("8.8.8.8"))
        #expect(!stored.matches("8.8.4.4"))
        #expect(stored.countryCode == "US")
        #expect(stored.countryName == "美国")
        #expect(stored.flag == "🇺🇸")
        #expect(HarborProxyIPLocation(ip: "1.1.1.1", countryCode: "AU").countryName != "其他")
        let encoded = try? JSONEncoder().encode(stored)
        #expect(encoded != nil)
        #expect((try? JSONDecoder().decode(HarborProxyIPLocation.self, from: encoded!)) == stored)
    }

    @Test("Observed exit country has a stable per-outbound identity and expiry")
    func exitLocationIsNodeBound() throws {
        let node = HarborProxyNode(name: "A", protocolName: "vless",
            host: "172.64.155.175", port: 443, credential: "first")
        var renamed = node
        renamed.id = "renumbered"
        renamed.name = "renamed"
        renamed.customName = "user alias"
        renamed.automaticName = "地区-高速-可用"
        #expect(renamed.endpointSignature == node.endpointSignature)

        let observation = HarborProxyExitLocation(
            location: HarborProxyIPLocation(ip: "104.28.156.124", countryCode: "SG"),
            endpointSignature: node.endpointSignature,
            observedAt: Date(timeIntervalSince1970: 100_000)
        )
        let now = Date(timeIntervalSince1970: 100_050)
        #expect(observation.verifiedLocation(for: renamed, now: now)?.countryCode == "SG")
        var changed = node
        changed.credential = "different"
        #expect(changed.endpointSignature != node.endpointSignature)
        #expect(observation.verifiedLocation(for: changed, now: now) == nil)
        #expect(observation.verifiedLocation(for: node,
            now: now.addingTimeInterval(86_401))?.countryCode == "SG")
        #expect(observation.needsRefresh(for: node,
            now: now.addingTimeInterval(HarborProxyGeoIPPolicy.exitRefreshInterval + 1)))
        let invalid = HarborProxyExitLocation(
            location: HarborProxyIPLocation(ip: "104.28.156.124", countryCode: "ZZ"),
            endpointSignature: node.endpointSignature, observedAt: now
        )
        #expect(invalid.verifiedLocation(for: node, now: now) == nil)
        let encoded = try JSONEncoder().encode(observation)
        #expect(try JSONDecoder().decode(HarborProxyExitLocation.self,
            from: encoded) == observation)
        var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "probeVersion")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyObservation = try JSONDecoder().decode(HarborProxyExitLocation.self,
            from: legacyData)
        #expect(legacyObservation.verifiedLocation(for: node) == nil)
        #expect(legacyObservation.needsRefresh(for: node))
    }

    @Test("Automatic names use each node's observed exit over shared server geography")
    func exitRegionOverridesServerWithoutCrossNodeLeakage() {
        let first = HarborProxyNode(name: "first", protocolName: "vless",
            host: "172.64.155.175", port: 443, credential: "first", subscriptionID: "sub")
        let second = HarborProxyNode(name: "second", protocolName: "vless",
            host: "172.64.155.175", port: 443, credential: "second", subscriptionID: "sub")
        let results = [
            first.id: HarborProxyProbeResult(milliseconds: 100, realTested: true),
            second.id: HarborProxyProbeResult(milliseconds: 100, realTested: true)
        ]
        let names = HarborProxyAutomaticName.refreshed([first, second],
            results: results,
            locations: ["172.64.155.175": HarborProxyIPLocation(
                ip: "172.64.155.175", countryCode: "US")],
            exitLocationsByNodeID: [first.id: HarborProxyIPLocation(
                ip: "104.28.156.124", countryCode: "SG")])
        #expect(names[0].automaticName?.hasPrefix("新加坡-") == true)
        #expect(names[1].automaticName?.hasPrefix("美国-") == true)
    }

    @Test("IPv6 normalization handles brackets, compression and equivalent GeoIP responses")
    func normalizedIPv6ServerAddress() {
        let literal = "2400:cb00:2049:2fac:7a0:eb35:352c:78a5"
        #expect(HarborIPAddress.normalizedLiteral("[\(literal)]") == literal)
        #expect(HarborIPAddress.socketHost("[\(literal)]") == literal)
        #expect(HarborIPAddress.normalizedLiteral("2001:0DB8:0000:0000:0000:0000:0000:0001") == "2001:db8::1")
        #expect(HarborIPAddress.equivalent("[2001:db8::1]", "2001:0db8:0:0:0:0:0:1"))
        #expect(!HarborIPAddress.equivalent("2001:db8::1", "2001:db8::2"))
        #expect(!HarborIPAddress.equivalent("1.1.1.1", "::ffff:1.1.1.1"))
        #expect(HarborIPAddress.socketHost("node.example.com") == "node.example.com")
        #expect(HarborIPAddress.normalizedLiteral("not-an-ip") == nil)
        #expect(HarborIPAddress.normalizedLiteral("[not-an-ip]") == nil)
        #expect(HarborIPAddress.equivalent("[172.64.155.175]", "172.64.155.175"))
    }

    @Test("An unknown GeoIP country never counts as a reusable result")
    func unknownGeoIPCannotBeReused() {
        let unresolved = HarborProxyIPLocation(ip: "2606:4700::1", countryCode: "ZZ")
        #expect(unresolved.matches("[2606:4700:0:0:0:0:0:1]"))
        #expect(unresolved.verifiedCountryCode == nil)
        #expect(unresolved.displayRegion == HarborProxyAutomaticName.unresolvedRegion)
        let verified = HarborProxyIPLocation(ip: "2606:4700:0:0:0:0:0:1", countryCode: "US")
        #expect(verified.matches("[2606:4700::1]"))
        #expect(verified.verifiedCountryCode == "US")
        #expect(!verified.matches("2606:4700::2"))
    }

    @Test("Intentional proxy stop is not confused with an unexpected crash")
    func unexpectedExitDecision() {
        #expect(HarborProxyLivenessPolicy.shouldHandleUnexpectedExit(
            running: true, intentionallyStopping: false,
            processMatches: true, coreAlive: false
        ))
        #expect(!HarborProxyLivenessPolicy.shouldHandleUnexpectedExit(
            running: true, intentionallyStopping: true,
            processMatches: true, coreAlive: false
        ))
        #expect(!HarborProxyLivenessPolicy.shouldHandleUnexpectedExit(
            running: true, intentionallyStopping: false,
            processMatches: false, coreAlive: false
        ))
        #expect(!HarborProxyLivenessPolicy.shouldHandleUnexpectedExit(
            running: true, intentionallyStopping: false,
            processMatches: true, coreAlive: true
        ))
    }

    @Test("Workbench readiness requires a recent successful active-profile check")
    func workbenchReadiness() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(HarborConnectionReadiness.recentlyVerified(
            health: .available("ok"), checkedAt: now.addingTimeInterval(-20), now: now
        ))
        #expect(!HarborConnectionReadiness.recentlyVerified(
            health: .available("ok"), checkedAt: nil, now: now
        ))
        #expect(!HarborConnectionReadiness.recentlyVerified(
            health: .available("ok"), checkedAt: now.addingTimeInterval(-901), now: now
        ))
        #expect(!HarborConnectionReadiness.recentlyVerified(
            health: .unavailable("offline"), checkedAt: now, now: now
        ))
        #expect(!HarborConnectionReadiness.recentlyVerified(
            health: .checking, checkedAt: now, now: now
        ))
    }

    @Test("Editing subscription retains ID and validates name and HTTPS URL")
    func editingSubscription() throws {
        let original = HarborProxySubscription(
            id: "stable-subscription-id", name: "原始订阅",
            url: "https://old.example.com/list?token=old"
        )
        let updated = try original.updated(
            name: "  新订阅名称  ",
            url: "  https://new.example.com/sub?token=secret  "
        )
        #expect(updated.id == original.id)
        #expect(updated.name == "新订阅名称")
        #expect(updated.url == "https://new.example.com/sub?token=secret")
        #expect(original.name == "原始订阅")
        #expect(throws: HarborProxyError.self) {
            try original.updated(name: "  ", url: "https://valid.example.com/sub")
        }
        #expect(throws: HarborProxyError.self) {
            try original.updated(name: "有效名称", url: "http://insecure.example.com/sub")
        }
        #expect(throws: HarborProxyError.self) {
            try original.updated(name: "有效名称", url: "https://")
        }
    }

    @Test("Community sources exclude the old free mixed feed")
    func communitySources() throws {
        let residential = HarborProxyCommunitySource.residential
        let vpnGate = HarborProxyCommunitySource.vpnGate
        #expect(HarborProxyCommunitySource.offered == [.vpnGate])
        #expect(residential.url.hasSuffix("/output/residential.txt"))
        #expect(vpnGate.url == HarborVPNGate.feedURL)
        #expect(HarborProxyCommunitySource.matching(residential.url) == .residential)
        #expect(HarborProxyCommunitySource.matching(residential.fallbackURL) == .residential)
        #expect(HarborProxyCommunitySource.matching(vpnGate.url) == .vpnGate)
        #expect(HarborProxyCommunitySource.matching(
            "https://cdn.jsdelivr.net/gh/hezhanleiok/freesub@main/output/v2ray.txt") == nil)
        #expect(HarborProxyCommunitySource.matching("https://example.com/sub") == nil)
        let link = "vless://00000000-0000-0000-0000-000000000001@example.com:443?security=tls#sample"
        let subscription = Data(link.utf8).base64EncodedString()
        let response = try JSONSerialization.data(withJSONObject: [
            "content": Data(subscription.utf8).base64EncodedString(),
            "encoding": "base64"
        ])
        let decoded = try #require(HarborProxyCommunitySource.decodedAPIContents(response))
        #expect(HarborProxyLinks.parse(decoded).count == 1)
        #expect(HarborProxyCommunitySource.decodedAPIContents(Data("{}".utf8)) == nil)
    }

    @Test("VPN Gate CSV retains valid profiles without a country or candidate quota")
    func vpnGateCSV() throws {
        let profile = """
        remote 93.184.216.34 443
        proto tcp-client
        <ca>
        -----BEGIN CERTIFICATE-----
        abc
        -----END CERTIFICATE-----
        </ca>
        <cert>
        -----BEGIN CERTIFICATE-----
        def
        -----END CERTIFICATE-----
        </cert>
        <key>
        -----BEGIN PRIVATE KEY-----
        ghi
        -----END PRIVATE KEY-----
        </key>
        """
        let encoded = Data(profile.utf8).base64EncodedString()
        let columns = "100,20,30,Japan,JP,1,2,3,4,5,operator,ignored,\(encoded)"
        let csv = "*vpn_servers\n#HostName,IP,Score\nvolunteer,93.184.216.34,\(columns)\n"
        let nodes = HarborVPNGate.parse(csv, subscriptionID: "vpn")
        let node = try #require(nodes.first)
        #expect(nodes.count == 1)
        #expect(node.protocolName == "openvpn")
        #expect(node.network == "tcp")
        #expect(node.security == "vpngate-unverified")
        #expect(node.path == "JP")
        #expect(node.vpnGateMetrics?.score == 100)
        #expect(node.vpnGateMetrics?.ping == 20)
        #expect(node.vpnGateMetrics?.speed == 30)
        #expect(node.vpnGateMetrics?.sessions == 1)
        #expect(node.vpnGateMetrics?.uptime == 2)
        #expect(node.vpnGateMetrics?.totalUsers == 3)
        var metadataOnly = node
        metadataOnly.vpnGateMetrics = nil
        #expect(metadataOnly.endpointSignature == node.endpointSignature)
        let encodedNode = try JSONEncoder().encode(node)
        #expect(try JSONDecoder().decode(HarborProxyNode.self, from: encodedNode).vpnGateMetrics == node.vpnGateMetrics)
        let config = try HarborMihomoConfig.make(node: node, httpPort: 18080)
        #expect(HarborMihomoConfig.matches(configuration: config, node: node))
        let json = try #require(JSONSerialization.jsonObject(with: config) as? [String: Any])
        let dns = try #require(json["dns"] as? [String: Any])
        #expect(dns["enable"] as? Bool == true)
        #expect(dns["ipv6"] as? Bool == false)
        #expect(dns["enhanced-mode"] as? String == "redir-host")
        #expect(dns["use-system-hosts"] as? Bool == false)
        #expect(dns["respect-rules"] as? Bool == true)
        #expect(dns["default-nameserver"] as? [String] == ["1.1.1.1", "8.8.8.8"])
        #expect(dns["proxy-server-nameserver"] as? [String] == ["1.1.1.1", "8.8.8.8"])
        #expect(dns["nameserver"] as? [String] == [
            "https://8.8.8.8/dns-query#selected",
            "https://8.8.4.4/dns-query#selected"
        ])
        var legacyConfig = json
        legacyConfig.removeValue(forKey: "dns")
        let legacyBytes = try JSONSerialization.data(withJSONObject: legacyConfig)
        #expect(!HarborMihomoConfig.matches(configuration: legacyBytes, node: node))
        let chained = try HarborMihomoConfig.make(
            node: node, httpPort: 18080, underlaySocksPort: 18201)
        let parsed = try #require(JSONSerialization.jsonObject(with: chained) as? [String: Any])
        let proxies = try #require(parsed["proxies"] as? [[String: Any]])
        #expect(proxies.count == 2)
        #expect(proxies[0]["dialer-proxy"] as? String == "underlay")
        #expect(proxies[0]["handshake-timeout"] as? Int == 30)
        #expect(proxies[1]["port"] as? Int == 18201)
        #expect(proxies[1]["udp"] as? Bool == true)
        #expect(HarborMihomoConfig.matches(configuration: chained, node: node,
                                           underlaySocksPort: 18201))
        #expect(!HarborMihomoConfig.matches(configuration: chained, node: node,
                                            underlaySocksPort: 18203))
        var legacyProxies = proxies
        legacyProxies[1].removeValue(forKey: "udp")
        var legacyUnderlay = parsed
        legacyUnderlay["proxies"] = legacyProxies
        let legacyUnderlayBytes = try JSONSerialization.data(withJSONObject: legacyUnderlay)
        #expect(HarborMihomoConfig.matches(configuration: legacyUnderlayBytes, node: node,
                                           underlaySocksPort: 18201))
        var changed = node
        changed.credential = "invalid"
        #expect(!HarborMihomoConfig.matches(configuration: config, node: changed))

        let lines = (1...90).map { index in
            let host = "93.184.216.\(index)"
            let configuration = profile.replacingOccurrences(of: node.host, with: host)
            let credential = Data(configuration.utf8).base64EncodedString()
            return "volunteer-\(index),\(host),100,20,30,Japan,JP,1,2,3,4,5,\"operator, name\",ignored,\(credential)"
        }
        let fullList = HarborVPNGate.parse((lines + [lines[0]]).joined(separator: "\n"), subscriptionID: "vpn")
        #expect(fullList.count == 90)
        #expect(fullList.allSatisfy { HarborVPNGateProbePolicy.candidateKind(for: $0) == .volunteer })
        #expect(Set(fullList.map(\.host)).count == 90)
    }

    @Test("Optional captured VPN Gate feed yields Mihomo-compatible profiles")
    func capturedVPNGateFeed() throws {
        guard let feedPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_VPNGATE_FIXTURE"],
              let binaryPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_MIHOMO_BINARY"] else {
            return
        }
        let feed = try String(contentsOfFile: feedPath, encoding: .utf8)
        let nodes = HarborVPNGate.parse(feed, subscriptionID: "captured")
        let volunteerCount = nodes.filter { $0.security == "vpngate-unverified" }.count
        print("VPN Gate captured candidates: \(nodes.count), volunteer: \(volunteerCount)")
        #expect(nodes.count >= 10)
        #expect(nodes.contains { $0.security == "vpngate-unverified" })
        let node = try #require(nodes.first)
        let config = try HarborMihomoConfig.make(node: node, httpPort: 18200)
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexharbor-vpngate-\(UUID().uuidString).json")
        try config.write(to: path, options: .atomic)
        defer { try? FileManager.default.removeItem(at: path) }
        let engine = Process()
        let diagnostics = Pipe()
        engine.executableURL = URL(fileURLWithPath: binaryPath)
        engine.arguments = ["-t", "-f", path.path]
        engine.standardOutput = diagnostics
        engine.standardError = diagnostics
        try engine.run()
        let errorText = String(decoding: diagnostics.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        engine.waitUntilExit()
        #expect(engine.terminationStatus == 0, "Mihomo config validation failed: \(errorText.prefix(300))")
    }

    @Test("Home-line screening requires explicit residential network data")
    func homeLineClassification() {
        #expect(HarborProxyNetworkEvidence.classify(
            userType: "residential", connectionType: "Cable/DSL", isAnycast: false
        ) == .residential)
        #expect(HarborProxyNetworkEvidence.classify(
            userType: "business", connectionType: "Cable/DSL", isAnycast: false
        ) == .other)
        #expect(HarborProxyNetworkEvidence.classify(
            userType: "residential", connectionType: "Corporate", isAnycast: false
        ) == .other)
        #expect(HarborProxyNetworkEvidence.classify(
            userType: "hosting", connectionType: "Cable/DSL", isAnycast: false
        ) == .hosting)
        #expect(HarborProxyNetworkEvidence.classify(
            userType: "residential", connectionType: "Cable/DSL", isAnycast: true
        ) == .hosting)
    }

    @Test("VPN Gate entry IP selection is repeatable with duplicates and cached entries")
    func vpnGateEntryIPSelection() {
        let nodes = (0..<60).map { index in
            HarborProxyNode(name: "Relay \(index)", protocolName: "openvpn",
                            host: "93.184.216.\(index + 1)", port: 443,
                            credential: "profile", security: "vpngate-unverified",
                            subscriptionID: "gate")
        }
        var candidates = [nodes[0], nodes[1], nodes[0]] + nodes
        var datacenter = nodes[2]
        datacenter.security = "vpngate-datacenter"
        candidates.insert(datacenter, at: 0)
        let cached: Set<String> = [nodes[1].host]
        let first = HarborVPNGate.unclassifiedVolunteerIPs(
            in: candidates, cached: cached, limit: 48)
        let second = HarborVPNGate.unclassifiedVolunteerIPs(
            in: candidates, cached: cached, limit: 48)
        #expect(first == second)
        #expect(first.count == 48)
        #expect(first.first == nodes[0].host)
        #expect(!first.contains(nodes[1].host))
        #expect(Set(first).count == first.count)
    }

    @Test("VPN Gate probe routes survive reload and legacy records remain readable")
    func vpnGateSavedProbeRoute() throws {
        let result = HarborProxyProbeResult(milliseconds: 150, probeRouteID: "direct")
        let stored = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(HarborProxyProbeResult.self, from: stored).probeRouteID == "direct")
        var legacy = try #require(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        legacy.removeValue(forKey: "probeRouteID")
        let decoded = try JSONDecoder().decode(
            HarborProxyProbeResult.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.probeRouteID == nil)
        #expect(HarborVPNGateProbePolicy.lastMeasuredLatency(decoded, on: "direct") == nil)
    }

    @Test("VPN Gate keeps and reorders actual latency across reloads and repeated tests")
    func vpnGateSavedLatencyOrder() throws {
        let nodes = (1...5).map { index in
            HarborProxyNode(id: "relay-\(index)", name: "Relay \(index)", protocolName: "openvpn",
                            host: "93.184.216.\(index)", port: 443, credential: "profile", subscriptionID: "gate")
        }
        let route = "underlay:fixture"
        let previousDay = Date.now.addingTimeInterval(-86_400)
        var slow = HarborProxyProbeResult(milliseconds: 1400, checkedAt: previousDay, probeRouteID: route)
        slow.vpnGateMeasurement = .init(firstResponseMilliseconds: 2800, attempts: 2,
                                        successfulSamples: [1300, 1500], reusedTunnel: true)
        var results = [
            nodes[0].id: slow,
            nodes[1].id: HarborProxyProbeResult(milliseconds: nil, realTested: true, probeRouteID: route),
            nodes[2].id: HarborProxyProbeResult(milliseconds: 650, checkedAt: previousDay, probeRouteID: route),
            nodes[3].id: HarborProxyProbeResult(milliseconds: 30, probeRouteID: "direct")
        ]
        func restoredOrder() throws -> [String] {
            let data = try JSONEncoder().encode(results)
            let saved = try JSONDecoder().decode([String: HarborProxyProbeResult].self, from: data)
            return HarborProxySubscriptionRefreshPolicy.initialLatencyOrder(nodes, results: saved.filter {
                HarborVPNGateProbePolicy.lastMeasuredLatency($0.value, on: route) != nil
            }).map(\.id)
        }
        #expect(slow.isStale())
        #expect(HarborVPNGateProbePolicy.lastMeasuredLatency(slow, on: route) == 1400)
        #expect(HarborVPNGateProbePolicy.lastMeasuredLatency(slow, on: nil) == nil)
        #expect(try restoredOrder() == [nodes[2], nodes[0], nodes[1], nodes[3], nodes[4]].map(\.id))

        results[nodes[0].id] = HarborProxyProbeResult(milliseconds: 400, probeRouteID: route)
        results[nodes[2].id] = HarborProxyProbeResult(milliseconds: 900, probeRouteID: route)
        #expect(try restoredOrder() == [nodes[0], nodes[2], nodes[1], nodes[3], nodes[4]].map(\.id))
    }

    @Test("VPN Gate retains partial samples and cold success without labeling them stable")
    func vpnGatePartialSamples() throws {
        let complete = HarborVPNGateMeasurement(firstResponseMilliseconds: 2_100, attempts: 2,
            successfulSamples: [240, 100], reusedTunnel: true)
        #expect(complete.status == .stable && complete.medianMilliseconds == 170)
        #expect(complete.downloadCheck == nil)
        let partial = HarborVPNGateMeasurement(firstResponseMilliseconds: 2_100, attempts: 3,
            successfulSamples: [240, 100], reusedTunnel: true)
        #expect(partial.medianMilliseconds == 170)
        #expect(partial.successRate == 2.0 / 3)
        #expect(partial.status == .intermittent)
        let unproven = HarborVPNGateMeasurement(firstResponseMilliseconds: 2_100, attempts: 3,
            successfulSamples: [350, 250, 290], reusedTunnel: false)
        #expect(unproven.medianMilliseconds == nil)
        #expect(unproven.status == .retry)
        let coldOnly = HarborVPNGateMeasurement(firstResponseMilliseconds: 2_100, attempts: 3,
            successfulSamples: [], reusedTunnel: true)
        var result = HarborProxyProbeResult(milliseconds: nil, realTested: true, consecutiveRealFailures: 2,
                                            probeRouteID: "direct")
        result.vpnGateMeasurement = coldOnly
        #expect(!result.isConfirmedUnavailable)
        #expect(result.isAwaitingRetry)
        #expect(try JSONDecoder().decode(HarborProxyProbeResult.self, from: JSONEncoder().encode(result)) == result)
        #expect(!HarborProxyProbeIssue.targetFailure.countsAsNetworkFailure)
        #expect(!HarborProxyProbeIssue.cancelled.countsAsNetworkFailure)
    }

    @Test("VPN Gate screens only volunteers and confirmed home networks")
    func vpnGateExcludesHostingCandidates() {
        func relay(_ id: String, host: String, security: String = "vpngate-unverified") -> HarborProxyNode {
            HarborProxyNode(id: id, name: id, protocolName: "openvpn", host: host, port: 443,
                credential: "profile", security: security, path: "JP")
        }
        let volunteer = relay("volunteer", host: "93.184.216.1")
        let home = relay("home", host: "93.184.216.2")
        let hosting = relay("hosting", host: "93.184.216.3")
        let publisherHosting = relay("publisher", host: "93.184.216.4", security: "vpngate-datacenter")
        let evidence: [String: HarborProxyNetworkEvidence] = [
            home.host: .init(kind: .residential, isp: nil),
            hosting.host: .init(kind: .hosting, isp: nil)
        ]
        let selected = [publisherHosting, hosting, home, volunteer].filter {
            HarborVPNGateProbePolicy.candidateKind(for: $0, evidence: evidence[$0.host]) != nil
        }
        #expect(selected.map(\.id) == [home.id, volunteer.id])
        #expect(HarborVPNGateProbePolicy.candidateKind(for: home, evidence: evidence[home.host]) == .residential)
        #expect(HarborVPNGateProbePolicy.candidateKind(for: volunteer) == .volunteer)
    }

    @Test("VPN Gate ranks up to 30 distinct compatible addresses by publisher score")
    func vpnGateScoreShortlist() {
        func relay(_ id: String, octet: Int, score: Int?, proto: String = "tcp") -> HarborProxyNode {
            let host = "93.184.216.\(octet)"
            let config = """
            remote \(host) 443
            proto \(proto)
            <ca>
            -----BEGIN CERTIFICATE-----
            </ca>
            <cert>
            -----BEGIN CERTIFICATE-----
            </cert>
            <key>
            -----BEGIN PRIVATE KEY-----
            </key>
            """
            var node = HarborProxyNode(id: id, name: id, protocolName: "openvpn", host: host, port: 443,
                credential: Data(config.utf8).base64EncodedString(), network: proto, security: "vpngate-unverified")
            node.vpnGateMetrics = .init(score: score, ping: octet * 10, speed: nil, sessions: nil,
                                        uptime: nil, totalUsers: nil)
            return node
        }

        let volunteers = (1...35).map { relay("volunteer-\($0)", octet: $0, score: $0) }
        var publisherHosting = relay("publisher-hosting", octet: 100, score: 300)
        publisherHosting.security = "vpngate-datacenter"
        let hosting = relay("hosting", octet: 101, score: 290)
        var incompatible = relay("invalid", octet: 35, score: 280)
        incompatible.credential = "invalid"
        let udp = relay("udp", octet: 35, score: 270, proto: "udp")
        let duplicate = relay("duplicate", octet: 34, score: 10)
        let unscored = relay("unscored", octet: 102, score: nil)
        let nodes = [publisherHosting, hosting, incompatible, udp, duplicate, unscored] + volunteers
        let evidence: [String: HarborProxyNetworkEvidence] = [hosting.host: .init(kind: .hosting, isp: nil)]
        let topTCP = HarborVPNGateProbePolicy.topCandidates(in: nodes, evidence: evidence, supportsUDP: false)
        #expect(topTCP.map(\.id) == volunteers.reversed().prefix(30).map(\.id))

        let topWithUDP = HarborVPNGateProbePolicy.topCandidates(in: nodes, evidence: evidence, supportsUDP: true)
        #expect(topWithUDP.map(\.id) == [udp.id] + topTCP.dropFirst().map(\.id))

        let smallList = HarborVPNGateProbePolicy.topCandidates(in: [unscored, volunteers[0]],
                                                               evidence: [:], supportsUDP: true)
        #expect(smallList.map(\.id) == [volunteers[0].id, unscored.id])
    }

    @Test("Ordinary probe settings accept HTTPS hostnames and reject unauthenticated transports and credentials")
    func ordinaryProbeAddress() {
        #expect(HarborProxyRealPingTarget.validatedHTTPS("https://example.org/health") != nil)
        #expect(HarborProxyRealPingTarget.validatedHTTPS("http://example.org/health") == nil)
        #expect(HarborProxyRealPingTarget.validatedHTTPS("https://user:secret@example.org/health") == nil)
        #expect(HarborProxyRealPingTarget.validatedHTTPS("https://127.0.0.1/health") == nil)
    }

    @Test("VPN Gate warm measurements expire without changing ordinary proxy cache lifetime")
    func vpnGateWarmMeasurementExpiry() throws {
        let now = Date.now
        var warm = HarborProxyProbeResult(milliseconds: 120, checkedAt: now.addingTimeInterval(-301),
                                          realTested: true, probeRouteID: "direct")
        warm.coldStartMilliseconds = 2800
        #expect(warm.isStale(now: now))
        #expect(!warm.isUsable(on: "direct", now: now))
        var ordinary = warm
        ordinary.coldStartMilliseconds = nil
        ordinary.probeRouteID = nil
        #expect(!ordinary.isStale(now: now))
        let decoded = try JSONDecoder().decode(HarborProxyProbeResult.self, from: JSONEncoder().encode(warm))
        #expect(decoded.coldStartMilliseconds == 2800)
        #expect(decoded.milliseconds == 120)
    }

    @Test("VPN Gate deadline includes discovery and multiple bounded route waves")
    func vpnGateDeadline() {
        let fast = HarborProxyLatencyPolicy.vpnGateBatchDeadlineSeconds(nodeCount: 24, parallelCount: 4)
        let slow = HarborProxyLatencyPolicy.vpnGateBatchDeadlineSeconds(nodeCount: 24, parallelCount: 2)
        #expect(fast >= HarborWARPEndpoint.discoveryDeadlineSeconds + 6 * 28)
        #expect(slow > fast)
        let fullList = HarborProxyLatencyPolicy.vpnGateBatchDeadlineSeconds(nodeCount: 63, parallelCount: 2)
        #expect(fullList >= 32 * 55)
        #expect(fullList > slow)
    }

    @Test("VPN Gate adopts the saved preference in the two-route picker")
    func vpnGateRoutePreference() throws {
        let decoder = JSONDecoder()
        for (legacy, expected) in [
            (#"{"direct":{}}"#, HarborVPNGateConnectionPreference.direct),
            (#"{"warp":{}}"#, .currentNode),
            (#"{"subscription":{"_0":"former-node"}}"#, .currentNode)
        ] {
            #expect(try decoder.decode(HarborVPNGateConnectionPreference.self, from: Data(legacy.utf8)) == expected)
            #expect(try decoder.decode(HarborVPNGateConnectionPreference.self, from: JSONEncoder().encode(expected)) == expected)
        }
    }

    @Test("Mihomo keeps the configured HTTP port and adjacent SOCKS port")
    func stableListenerPorts() throws {
        #expect(HarborProxyPortPolicy.defaultHTTPPort == 18080)
        #expect(HarborProxyPortPolicy.defaultSOCKSPort == 18081)
        let port = try HarborProxyPortPolicy.validate(httpPort: 18082)
        #expect(port == 18082)
        #expect(throws: HarborProxyError.self) { try HarborProxyPortPolicy.validate(httpPort: 1023) }
        #expect(throws: HarborProxyError.self) { try HarborProxyPortPolicy.validate(httpPort: 65535) }
        let config = try HarborMihomoCatalog.configuration(httpPort: port, controllerPort: 19400,
            secret: String(repeating: "x", count: 32), ruleMode: false, forcedDomains: [])
        let json = try #require(JSONSerialization.jsonObject(with: config) as? [String: Any])
        #expect(json["port"] as? Int == 18082)
        #expect(json["socks-port"] as? Int == 18083)
    }

    @Test("Optional VPN Gate network probe never touches the system proxy")
    func liveVPNGateProbe() throws {
        guard let feedPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_VPNGATE_LIVE_FEED"],
              let binaryPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_MIHOMO_BINARY"] else {
            return
        }
        let feed = try String(contentsOfFile: feedPath, encoding: .utf8)
        let nodes = HarborVPNGate.parse(feed, subscriptionID: "live")
        let hosts = Set((ProcessInfo.processInfo.environment["CODEX_HARBOR_VPNGATE_LIVE_HOSTS"] ?? "")
            .split(separator: ",").map(String.init))
        let limit = min(8, max(1, Int(ProcessInfo.processInfo.environment[
            "CODEX_HARBOR_VPNGATE_LIVE_LIMIT"] ?? "8") ?? 8))
        let underlayPort = Int(ProcessInfo.processInfo.environment[
            "CODEX_HARBOR_VPNGATE_LIVE_UNDERLAY"] ?? "")
        let targets = hosts.isEmpty ? Array(nodes.prefix(limit))
            : Array(nodes.filter { hosts.contains($0.host) }.prefix(limit))
        var successful = 0
        for (index, node) in targets.enumerated() {
            let port = 19220 + index * 2
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("codexharbor-probe-\(UUID().uuidString).json")
            try HarborMihomoConfig.make(node: node, httpPort: port,
                                        underlaySocksPort: underlayPort)
                .write(to: path, options: .atomic)
            defer { try? FileManager.default.removeItem(at: path) }
            let engine = Process()
            engine.executableURL = URL(fileURLWithPath: binaryPath)
            engine.arguments = ["-f", path.path]
            engine.standardOutput = FileHandle.nullDevice
            engine.standardError = FileHandle.nullDevice
            try engine.run()
            Thread.sleep(forTimeInterval: 0.5)
            let curl = Process()
            curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            curl.arguments = ["--disable", "--silent", "--max-time", "35",
                              "--proxy", "socks5h://127.0.0.1:\(port + 1)",
                              "--noproxy", "", "--output", "/dev/null",
                              "--url", "https://www.msftconnecttest.com/connecttest.txt"]
            curl.standardOutput = FileHandle.nullDevice
            curl.standardError = FileHandle.nullDevice
            try curl.run()
            curl.waitUntilExit()
            print("VPN Gate live probe \(index + 1): curl=\(curl.terminationStatus) mihomoRunning=\(engine.isRunning)")
            if curl.terminationStatus == 0 { successful += 1 }
            if engine.isRunning { engine.terminate() }
            engine.waitUntilExit()
        }
        print("VPN Gate live probe: \(successful)/\(targets.count) HTTPS exits passed")
    }

    @Test("Captured VPN Gate profile produces a Mihomo-valid DNS configuration")
    func capturedVPNGateConfigValidation() throws {
        guard let feedPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_VPNGATE_CONFIG_FEED"],
              let binaryPath = ProcessInfo.processInfo.environment["CODEX_HARBOR_MIHOMO_BINARY"] else {
            return
        }
        let feed = try String(contentsOfFile: feedPath, encoding: .utf8)
        let node = try #require(HarborVPNGate.parse(feed, subscriptionID: "config").first)
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexharbor-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: path) }
        try HarborMihomoConfig.make(node: node, httpPort: 19220, underlaySocksPort: 19223)
            .write(to: path, options: .atomic)
        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: binaryPath)
        engine.arguments = ["-t", "-f", path.path]
        engine.standardOutput = FileHandle.nullDevice
        engine.standardError = FileHandle.nullDevice
        try engine.run()
        engine.waitUntilExit()
        #expect(engine.terminationStatus == 0)
    }

    @Test("Subscription update preserves matching IDs, favorites, and aliases")
    func stableSubscriptionRefresh() {
        let source = HarborProxyNode(id: "fav-active", name: "old", customName: "我的节点",
            protocolName: "vless", host: "stable.example.com", port: 443,
            credential: "credential", security: "tls", subscriptionID: "group")
        let obsolete = HarborProxyNode(id: "expired", name: "expired",
            protocolName: "vless", host: "expired.example.com", port: 443,
            credential: "old", security: "tls", subscriptionID: "group")
        let unrelated = HarborProxyNode(id: "manual", name: "manual",
            protocolName: "vless", host: "manual.example.com", port: 443,
            credential: "manual", subscriptionID: "")
        let refreshed = HarborProxyNode(id: "generated-id", name: "provider changed name",
            protocolName: "vless", host: "stable.example.com", port: 443,
            credential: "credential", security: "tls", subscriptionID: "group")
        let newNode = HarborProxyNode(id: "new-id", name: "new",
            protocolName: "vless", host: "new.example.com", port: 443,
            credential: "new", subscriptionID: "group")
        let result = HarborProxySubscriptionReconciler.replace(
            current: [source, obsolete, unrelated], incoming: [refreshed, newNode],
            subscriptionID: "group", selectedID: "fav-active", keepActiveConnection: true)
        #expect(result.nodes.count == 3)
        #expect(result.selectedID == "fav-active")
        #expect(!result.retainedActiveNode)
        let stable = result.nodes.first { $0.id == "fav-active" }
        #expect(stable?.name == "provider changed name")
        #expect(stable?.customName == "我的节点")
        #expect(result.nodes.contains { $0.id == "new-id" })
        #expect(result.nodes.contains { $0.id == "manual" })
        #expect(!result.nodes.contains { $0.id == "expired" })
    }

    @Test("Duplicate nodes ignore labels and DNS case, while retaining distinct connection settings")
    func completeEndpointDeduplication() {
        let original = HarborProxyNode(id: "first", name: "First",
            customName: "我的别名", protocolName: "vless", host: "Relay.Example.test",
            port: 443, credential: "fixture", network: "ws", security: "tls",
            path: "/one", subscriptionID: "source")
        var duplicate = original
        duplicate.id = "active"
        duplicate.name = "Another name"
        duplicate.customName = nil
        duplicate.host = "relay.example.test"
        var port = original
        port.id = "port"
        port.port = 8443
        var password = original
        password.id = "credential"
        password.credential = "different"
        var transport = original
        transport.id = "transport"
        transport.path = "/two"
        var protocolVariant = original
        protocolVariant.id = "protocol"
        protocolVariant.protocolName = "trojan"
        let result = HarborProxyNodeDeduplication.coalesce(
            [original, duplicate, port, password, transport, protocolVariant]
        ) { $0.id == "active" ? 1 : 0 }
        #expect(result.nodes.map(\.id) == ["active", "port", "credential", "transport", "protocol"])
        #expect(result.nodes.first?.customName == "我的别名")
        #expect(result.replacementIDs == ["first": "active"])
        #expect(HarborProxyNodeDeduplication.newNodes(
            [duplicate, port, port], excluding: [original]).map(\.id) == ["port"])
    }

    @Test("Node lists show one ranked profile per address and favor the current selection")
    func visibleAddressDeduplication() {
        let fast = HarborProxyNode(id: "fast", name: "Fast", protocolName: "vless",
            host: "Relay.Example.test", port: 443, credential: "fixture")
        var selected = fast
        selected.id = "selected"
        selected.host = "relay.example.test"
        selected.protocolName = "trojan"
        var otherPort = fast
        otherPort.id = "other-port"
        otherPort.port = 8443
        let ipv6 = HarborProxyNode(id: "ipv6", name: "IPv6", protocolName: "vless",
            host: "2001:db8::1", port: 443, credential: "fixture")
        var ipv6Variant = ipv6
        ipv6Variant.id = "ipv6-variant"
        ipv6Variant.host = "[2001:0db8:0:0:0:0:0:1]"

        let ranked = [fast, otherPort, selected, ipv6, ipv6Variant]
        #expect(HarborProxyNodeDeduplication.onePerAddress(ranked).map(\.id) == ["fast", "other-port", "ipv6"])
        #expect(HarborProxyNodeDeduplication.onePerAddress(ranked, prioritizing: ["selected", "fast"]).map(\.id)
            == ["other-port", "selected", "ipv6"])
        #expect(HarborProxyNodeDeduplication.onePerAddress(ranked, prioritizing: ["missing", "ipv6-variant"]).map(\.id)
            == ["fast", "other-port", "ipv6-variant"])
    }

    @Test("A supported profile represents an address ahead of an unsupported profile")
    func prefersSupportedAddressProfile() {
        let compatible = HarborProxyNode(id: "supported", name: "VLESS WS", protocolName: "vless",
            host: "relay.example.test", port: 443, credential: "87915982-93AA-44A7-8438-C1ED84CE3ED4",
            network: "ws", security: "tls", path: "/relay")
        var incompatible = compatible
        incompatible.id = "unsupported"
        incompatible.encryption = "unsupported-option"
        var otherPort = incompatible
        otherPort.id = "other-port"
        otherPort.port = 8443

        let ranked = [incompatible, compatible, otherPort]
        let supportedIDs = Set(ranked.filter(HarborMihomoCatalog.supportsConfiguration).map(\.id))
        #expect(supportedIDs == [compatible.id])
        #expect(HarborProxyNodeDeduplication.onePerAddress(ranked, preferring: supportedIDs).map(\.id)
            == [compatible.id, otherPort.id])
        #expect(HarborProxyNodeDeduplication.onePerAddress([incompatible], preferring: supportedIDs).map(\.id)
            == [incompatible.id])
        #expect(HarborProxyNodeDeduplication.onePerAddress(ranked, prioritizing: [incompatible.id],
            preferring: supportedIDs).map(\.id) == [incompatible.id, otherPort.id])
    }

    @Test("Combined catalog coalesces a shared endpoint without removing its subscription membership")
    func duplicateSubscriptionMembership() {
        let first = HarborProxyNode(id: "one", name: "first", protocolName: "vless",
            host: "2001:db8::1", port: 443, credential: "fixture", subscriptionID: "a")
        var second = first
        second.id = "two"
        second.host = "[2001:0db8:0:0:0:0:0:1]"
        second.subscriptionID = "b"
        #expect(HarborProxyNodeDeduplication.coalesce(
            [first, second], withinSubscriptions: true).nodes.map(\.id) == ["one", "two"])
        #expect(HarborProxyNodeDeduplication.coalesce([first, second]).nodes.map(\.id) == ["one"])
    }

    @Test("Refreshing duplicate profiles keeps the active ID and merges saved aliases")
    func duplicateSubscriptionRefresh() {
        let original = HarborProxyNode(id: "active", name: "old", protocolName: "vless",
            host: "relay.example.test", port: 443, credential: "fixture", subscriptionID: "sub")
        var duplicate = original
        duplicate.id = "favorite"
        duplicate.customName = "常用"
        var incoming = original
        incoming.id = "incoming"
        incoming.name = "new label"
        var otherPort = incoming
        otherPort.id = "different-port"
        otherPort.port = 8443
        let result = HarborProxySubscriptionReconciler.replace(
            current: [duplicate, original], incoming: [incoming, incoming, otherPort],
            subscriptionID: "sub", selectedID: "active", keepActiveConnection: true,
            preferredNodeIDs: ["favorite"]
        )
        #expect(result.nodes.map(\.id) == ["active", "different-port"])
        #expect(result.nodes.first?.customName == "常用")
        #expect(result.selectedID == "active")
        #expect(!result.retainedActiveNode)
        #expect(result.replacementIDs == ["favorite": "active"])
    }

    @Test("Refreshing shared server addresses snapshots each cached host without crashing")
    func sharedServerIPSnapshot() {
        let nodes = [
            HarborProxyNode(name: "VLESS", protocolName: "vless",
                host: "Relay.Example.test", port: 443, credential: "first",
                subscriptionID: "target"),
            HarborProxyNode(name: "Trojan", protocolName: "trojan",
                host: "relay.example.test", port: 8443, credential: "second",
                subscriptionID: "target"),
            HarborProxyNode(name: "IP A", protocolName: "vless",
                host: "192.0.2.10", port: 443, credential: "third",
                subscriptionID: "target"),
            HarborProxyNode(name: "IP B", protocolName: "vless",
                host: "192.0.2.10", port: 8443, credential: "fourth",
                subscriptionID: "target"),
            HarborProxyNode(name: "Unresolved", protocolName: "vless",
                host: "no-cache.example.test", port: 443, credential: "fifth",
                subscriptionID: "target"),
            HarborProxyNode(name: "Other subscription", protocolName: "vless",
                host: "other.example.test", port: 443, credential: "sixth",
                subscriptionID: "other")
        ]
        let snapshot = HarborProxySubscriptionRefreshPolicy.resolvedIPSnapshot(
            nodes: nodes, subscriptionID: "target", serverLocations: [
                "relay.example.test": HarborProxyIPLocation(ip: "198.51.100.1", countryCode: "US"),
                "192.0.2.10": HarborProxyIPLocation(ip: "192.0.2.10", countryCode: "US"),
                "other.example.test": HarborProxyIPLocation(ip: "203.0.113.1", countryCode: "JP")
            ])
        #expect(snapshot == [
            "relay.example.test": "198.51.100.1", "192.0.2.10": "192.0.2.10"
        ])
        #expect(HarborProxySubscriptionRefreshPolicy.resolvedIPSnapshot(
            nodes: nodes, subscriptionID: "missing", serverLocations: [:]).isEmpty)
    }

    @Test("A changed shared server IP still identifies every affected profile")
    func sharedServerIPRefreshPreservesProbeDecisions() {
        let nodes = ["relay.example.test", "RELAY.example.test"].enumerated().map { index, host in
            HarborProxyNode(id: "shared-\(index)", name: "shared", protocolName: "vless",
                host: host, port: 443 + index, credential: "fixture",
                subscriptionID: "target")
        }
        let previous = HarborProxySubscriptionRefreshPolicy.resolvedIPSnapshot(
            nodes: nodes, subscriptionID: "target", serverLocations: [
                "relay.example.test": HarborProxyIPLocation(ip: "198.51.100.1", countryCode: "US")
            ])
        let ids = Set(nodes.map(\.id))
        #expect(HarborProxySubscriptionRefreshPolicy.nodesRequiringProbe(
            previousNodeIDs: ids, refreshedNodes: nodes,
            previousResolvedIPs: previous,
            currentResolvedIPs: ["relay.example.test": "198.51.100.2"]) == ids)
        #expect(HarborProxySubscriptionRefreshPolicy.nodesRequiringProbe(
            previousNodeIDs: ids, refreshedNodes: nodes,
            previousResolvedIPs: previous, currentResolvedIPs: previous).isEmpty)
    }

    @Test("Subscription refresh preserves measured order and probes only new or IP-changed nodes")
    func stableMeasuredSubscriptionOrder() {
        let first = HarborProxyNode(id: "first", name: "A", automaticName: "美国-高速-可用-001",
            protocolName: "vless", host: "a.example.com", port: 443, credential: "a",
            subscriptionID: "group")
        let second = HarborProxyNode(id: "second", name: "B", automaticName: "新加坡-中速-可用-001",
            protocolName: "vless", host: "b.example.com", port: 443, credential: "b",
            subscriptionID: "group")
        let reorderedSecond = HarborProxyNode(id: "generated-b", name: "B2", protocolName: "vless",
            host: "b.example.com", port: 443, credential: "b", subscriptionID: "group")
        let reorderedFirst = HarborProxyNode(id: "generated-a", name: "A2", protocolName: "vless",
            host: "a.example.com", port: 443, credential: "a", subscriptionID: "group")
        let added = HarborProxyNode(id: "new", name: "C", protocolName: "vless",
            host: "c.example.com", port: 443, credential: "c", subscriptionID: "group")

        let merged = HarborProxySubscriptionReconciler.replace(
            current: [first, second], incoming: [reorderedSecond, added, reorderedFirst],
            subscriptionID: "group", selectedID: nil, keepActiveConnection: false
        )
        #expect(merged.nodes.map(\.id) == ["first", "second", "new"])
        #expect(merged.nodes[0].automaticName == "美国-高速-可用-001")
        #expect(merged.nodes[1].automaticName == "新加坡-中速-可用-001")

        let requiringProbe = HarborProxySubscriptionRefreshPolicy.nodesRequiringProbe(
            previousNodeIDs: ["first", "second"], refreshedNodes: merged.nodes,
            previousResolvedIPs: ["a.example.com": "192.0.2.1", "b.example.com": "192.0.2.2"],
            currentResolvedIPs: ["a.example.com": "192.0.2.9", "b.example.com": "192.0.2.2",
                                 "c.example.com": "192.0.2.3"]
        )
        #expect(requiringProbe == ["first", "new"])
    }

    @Test("Initial real delay order is fast-first and automatic names use fixed metadata")
    func initialLatencyOrderAndNaming() {
        let slow = HarborProxyNode(id: "slow", name: "slow", protocolName: "vless",
            host: "slow.example.com", port: 443, credential: "slow")
        let unavailable = HarborProxyNode(id: "unavailable", name: "unavailable", protocolName: "vless",
            host: "unavailable.example.com", port: 443, credential: "unavailable")
        let untested = HarborProxyNode(id: "untested", name: "untested", protocolName: "vless",
            host: "untested.example.com", port: 443, credential: "untested")
        let awaitingRetry = HarborProxyNode(id: "awaiting-retry", name: "awaiting-retry",
            protocolName: "vless", host: "awaiting.example.com", port: 443,
            credential: "awaiting-retry")
        let fast = HarborProxyNode(id: "fast", name: "fast", protocolName: "vless",
            host: "fast.example.com", port: 443, credential: "fast")
        let results = [
            "slow": HarborProxyProbeResult(milliseconds: 1_740, realTested: true),
            "unavailable": HarborProxyProbeResult(milliseconds: nil, realTested: true,
                consecutiveRealFailures: 2),
            "awaiting-retry": HarborProxyProbeResult(milliseconds: nil, realTested: true,
                consecutiveRealFailures: 1),
            "fast": HarborProxyProbeResult(milliseconds: 596, realTested: true)
        ]
        #expect(HarborProxySubscriptionRefreshPolicy.initialLatencyOrder(
            [unavailable, slow, untested, awaitingRetry, fast], results: results
        ).map(\.id) == ["fast", "slow", "untested", "awaiting-retry", "unavailable"])
        #expect(HarborProxyAutomaticName.make(region: "美国", protocolName: "vless", sequence: 1)
                == "美国-VLESS-001")
        #expect(HarborProxyAutomaticName.make(region: "新加坡", protocolName: "trojan", sequence: 2)
                == "新加坡-TROJAN-002")
        #expect(HarborProxyAutomaticName.sequence(from: "美国-高速-可用-017") == 17)
    }

    @Test("Every probe refreshes names from server IP country, never provider remarks")
    func automaticNamesUseServerLocation() {
        let first = HarborProxyNode(id: "first", name: "SIN-SG-old",
            customName: "新加坡-高速-可用-001", protocolName: "vless",
            host: "172.64.155.175", port: 2096, credential: "one", subscriptionID: "group")
        let second = HarborProxyNode(id: "second", name: "NRT-JP-original",
            protocolName: "vless", host: "172.64.229.213", port: 443,
            credential: "two", subscriptionID: "group")
        let results = [
            "first": HarborProxyProbeResult(milliseconds: 609, realTested: true),
            "second": HarborProxyProbeResult(milliseconds: 209, realTested: true)
        ]
        let locations = [
            first.host: HarborProxyIPLocation(ip: first.host, countryCode: "US"),
            second.host: HarborProxyIPLocation(ip: second.host, countryCode: "US")
        ]
        let renamed = HarborProxyAutomaticName.refreshed(
            [first, second], results: results, locations: locations
        )
        #expect(renamed.map(\.automaticName) == ["美国-VLESS-001", "美国-VLESS-002"])
        #expect(renamed[0].displayName == "新加坡-高速-可用-001")
        #expect(renamed[0].customName == "新加坡-高速-可用-001")
        #expect(renamed.map(\.name) == ["SIN-SG-old", "NRT-JP-original"])

        let unknown = HarborProxyAutomaticName.refreshed(
            [first], results: results, locations: [:]
        )
        #expect(unknown[0].automaticName == "待识别-VLESS-001")
        #expect(HarborProxyIPLocation(ip: first.host, countryCode: "ZZ").flag == "🌐")
    }

    @Test("VPN Gate publisher country remains visible before or after failed exit probing")
    func vpnGatePublisherCountryFallback() {
        let vpn = HarborProxyNode(
            name: "JP relay", protocolName: "openvpn",
            host: "93.184.216.34", port: 1194, credential: "profile",
            network: "udp", security: "vpngate-unverified",
            path: "JP", subscriptionID: "gate"
        )
        #expect(HarborVPNGate.publisherLocation(for: vpn)?.displayRegion == "日本")
        let withoutExit = HarborProxyAutomaticName.refreshed(
            [vpn], results: [:], locations: [:])
        #expect(withoutExit[0].automaticName == "日本-OPENVPN-001")

        let verifiedExit = HarborProxyAutomaticName.refreshed(
            [vpn], results: [:], locations: [:],
            exitLocationsByNodeID: [
                vpn.id: HarborProxyIPLocation(ip: "8.8.8.8", countryCode: "US")
            ])
        #expect(verifiedExit[0].automaticName == "美国-OPENVPN-001")

        let invalid = HarborProxyNode(
            name: "Not Gate", protocolName: "openvpn",
            host: "93.184.216.34", port: 1194,
            credential: "profile", security: "custom", path: "JP",
            subscriptionID: "other"
        )
        #expect(HarborVPNGate.publisherLocation(for: invalid) == nil)
        #expect(HarborProxyAutomaticName.refreshed(
            [invalid], results: [:], locations: [:])[0].automaticName
            == "待识别-OPENVPN-001")
    }

    @Test("Removed active subscription node stays selected until user switches")
    func retiredActiveSubscriptionNode() {
        let active = HarborProxyNode(id: "active", name: "old",
            protocolName: "vless", host: "old.example.com", port: 443,
            credential: "old", subscriptionID: "group")
        let current = HarborProxyNode(id: "new", name: "new",
            protocolName: "vless", host: "new.example.com", port: 443,
            credential: "new", subscriptionID: "group")
        let running = HarborProxySubscriptionReconciler.replace(
            current: [active], incoming: [current],
            subscriptionID: "group", selectedID: "active", keepActiveConnection: true)
        #expect(running.retainedActiveNode)
        #expect(running.selectedID == "active")
        #expect(running.nodes.first(where: { $0.id == "active" })?.subscriptionID == "")
        #expect(running.nodes.filter { $0.subscriptionID == "group" }.map(\.id) == ["new"])
        let stopped = HarborProxySubscriptionReconciler.replace(
            current: [active], incoming: [current],
            subscriptionID: "group", selectedID: "active", keepActiveConnection: false)
        #expect(!stopped.retainedActiveNode)
        #expect(stopped.selectedID == "new")
        #expect(stopped.nodes.count == 1)
    }

    @Test("Custom node names are validated and survive subscription replacement")
    func customNodeNames() throws {
        let original = HarborProxyNode(
            id: "old", name: "订阅原名", customName: "我的美国节点",
            protocolName: "vless", host: "node.example.com", port: 443,
            credential: "credential", security: "tls"
        )
        let refreshed = HarborProxyNode(
            id: "new", name: "供应商新名称", protocolName: "vless",
            host: "node.example.com", port: 443,
            credential: "credential", security: "tls"
        )
        let result = HarborProxyNodeNaming.preservingCustomNames(
            from: [original], in: [refreshed]
        )
        #expect(result.first?.name == "供应商新名称")
        #expect(result.first?.displayName == "我的美国节点")
        #expect(try HarborProxyNodeNaming.customName("  新名称  ", sourceName: "原名") == "新名称")
        #expect(try HarborProxyNodeNaming.customName("原名", sourceName: "原名") == nil)
        #expect(throws: HarborProxyError.self) {
            try HarborProxyNodeNaming.customName("   ", sourceName: "原名")
        }
    }

    @Test("Local listeners report ready without waiting for outbound HTTPS probes")
    func localStartupReadiness() {
        #expect(HarborProxyStartupPolicy.canPublishListenerReady(engineRunning: true, portsListening: true))
        #expect(!HarborProxyStartupPolicy.canPublishListenerReady(engineRunning: false, portsListening: true))
        #expect(!HarborProxyStartupPolicy.canPublishListenerReady(engineRunning: true, portsListening: false))
    }

    @Test("Node clicks remain selectable and the last click wins during a switch")
    func queuedActivation() {
        var queue = HarborProxyActivationQueue()
        #expect(!queue.hasPending)
        #expect(queue.takeNext() == nil)

        // A first connection must be selectable even when it differs from
        // the saved last node; later clicks overwrite only pending requests.
        queue.enqueue("new-node", restart: false, userInitiated: true)
        #expect(queue.takeNext()?.nodeID == "new-node")
        #expect(queue.takeNext() == nil)

        queue.enqueue("old-node", restart: false, userInitiated: false)
        #expect(queue.hasPending)
        queue.enqueue("new-node", restart: false, userInitiated: true)
        queue.enqueue("last-clicked-node", restart: true, userInitiated: true)
        #expect(queue.hasPending) // prior preflight must not commit its node
        let last = queue.takeNext()
        #expect(last?.nodeID == "last-clicked-node")
        #expect(last?.restart == true)
        #expect(last?.userInitiated == true)
        #expect(!queue.hasPending)
        #expect(queue.takeNext() == nil)
    }

    @Test("Bundled Mihomo accepts generated VLESS WebSocket TLS configuration")
    func validatesActualMihomo() throws {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/\(arch)/mihomo")
        try #require(FileManager.default.isExecutableFile(atPath: binary.path))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-mihomo-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let node = HarborProxyNode(name: "fixture", protocolName: "vless",
            host: "node.example.com", port: 443,
            credential: "00000000-0000-0000-0000-000000000001",
            network: "ws", security: "tls", sni: "node.example.com",
            headerHost: "node.example.com", path: "/")
        let port = 18150
        let outbound = try HarborMihomoCatalog.outbound(for: node)
        let config = try JSONSerialization.data(withJSONObject: [
            "port": port, "bind-address": "127.0.0.1", "allow-lan": false,
            "mode": "rule", "proxies": [outbound],
            "rules": ["MATCH,\(HarborMihomoCatalog.internalName(for: node))"]
        ] as [String: Any], options: [.withoutEscapingSlashes])
        let destination = root.appendingPathComponent("config.json")
        try config.write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        let check = try HarborProxyCommand.runBlocking(binary,
            arguments: ["-t", "-d", root.path, "-f", destination.path],
            timeout: 8, outputLimit: 16_384, captureDiagnostics: true)
        #expect(check.status == 0, Comment(rawValue: String(decoding: check.data.prefix(800), as: UTF8.self)))
    }

    @Test("VLESS share link carries websocket and TLS settings")
    func linkParsing() throws {
        let url = "vless://00000000-0000-0000-0000-000000000001@example.com:443?type=ws&security=tls&path=%2Fsome&host=host.example.com#Test"
        let node = try #require(HarborProxyLinks.parse(url).first)
        #expect(node.protocolName == "vless")
        #expect(node.network == "ws")
        #expect(node.security == "tls")
        #expect(node.path == "/some")
        #expect(node.headerHost == "host.example.com")
    }

    @Test("Optional live imported v2rayN node uses isolated Mihomo")
    func liveSelectedNode() throws {
        guard ProcessInfo.processInfo.environment["HARBOR_LIVE_PROXY_SMOKE"] == "1" else { return }
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/v2rayN")
        let imported = try HarborV2rayNReader.read(at: base)
        let node = try #require(imported.nodes.first(where: { $0.id == imported.selectedID }))
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Mihomo/\(arch)/mihomo")
        try #require(FileManager.default.isExecutableFile(atPath: binary.path))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-mihomo-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let port = try #require((18150...18200).first { !HarborLoopbackTCP.isListening($0) })
        let outbound = try HarborMihomoCatalog.outbound(for: node)
        let config = try JSONSerialization.data(withJSONObject: [
            "port": port, "bind-address": "127.0.0.1", "allow-lan": false,
            "mode": "rule", "proxies": [outbound],
            "rules": ["MATCH,\(HarborMihomoCatalog.internalName(for: node))"]
        ] as [String: Any], options: [.withoutEscapingSlashes])
        let destination = root.appendingPathComponent("config.json")
        try config.write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        let process = Process()
        process.executableURL = binary
        process.arguments = ["-d", root.path, "-f", destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        for _ in 0..<50 where !HarborLoopbackTCP.isListening(port) && process.isRunning {
            Thread.sleep(forTimeInterval: 0.1)
        }
        try #require(process.isRunning && HarborLoopbackTCP.isListening(port))
        let curl = try HarborProxyCommand.runBlocking(URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: ["-q", "--fail", "--silent", "--noproxy", "",
                        "--proxy", "http://127.0.0.1:\(port)", "--connect-timeout", "3",
                        "--max-time", "9", "--output", "/dev/null",
                        "https://www.apple.com/library/test/success.html"],
            timeout: 12, outputLimit: 1024)
        #expect(curl.status == 0)
    }

    @Test("v2rayN SQLite reader imports supported nodes read-only, preserving source")
    func sqliteMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gui = root.appendingPathComponent("guiConfigs")
        try FileManager.default.createDirectory(at: gui, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"IndexId":"profile-1"}"#.utf8)
            .write(to: gui.appendingPathComponent("guiNConfig.json"))
        var db: OpaquePointer?
        let dbURL = gui.appendingPathComponent("guiNDB.db")
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let dbValue = try #require(db)
        defer { sqlite3_close(dbValue) }
        let sql = """
        CREATE TABLE ProfileItem (IndexId TEXT,ConfigType TEXT,Address TEXT,Port INTEGER,
          Id TEXT,AlterId INTEGER,Security TEXT,Network TEXT,Remarks TEXT,RequestHost TEXT,
          Path TEXT,StreamSecurity TEXT,Subid TEXT,Flow TEXT,Sni TEXT,
          Fingerprint TEXT,PublicKey TEXT,ShortId TEXT);
        CREATE TABLE SubItem (Id TEXT,Remarks TEXT,Url TEXT);
        INSERT INTO ProfileItem VALUES ('profile-1','5','edge.example.com',443,
          'dummy-uuid',0,'none','ws','Example Node','host.example.com',
          '/demo','tls','subscription-1','','edge.example.com','chrome','','');
        INSERT INTO ProfileItem VALUES ('unsupported','11','other.example.com',443,
          'secret',0,'none','tcp','unsupported','','','tls','','','','','','');
        INSERT INTO SubItem VALUES ('subscription-1','Example','https://example.com/subscribe');
        """
        #expect(sqlite3_exec(dbValue, sql, nil, nil, nil) == SQLITE_OK)
        let before = try Data(contentsOf: dbURL)
        let result = try HarborV2rayNReader.read(at: root)
        #expect(result.nodes.count == 1)
        #expect(result.subscriptions.count == 1)
        #expect(result.selectedID == "profile-1")
        #expect(result.nodes[0].network == "ws")
        #expect(result.nodes[0].subscriptionID == "subscription-1")
        #expect(result.unsupportedCount == 1)
        #expect(try Data(contentsOf: dbURL) == before)
    }
}
