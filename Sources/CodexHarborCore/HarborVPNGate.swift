import Foundation

/// VPN Gate publishes volunteer OpenVPN profiles and server-reported metrics.
public struct HarborVPNGateMetrics: Codable, Sendable, Hashable {
    public let score: Int?
    public let ping: Int?
    public let speed: Int64?
    public let sessions: Int?
    public let uptime: Int64?
    public let totalUsers: Int64?

    /// Publisher metrics are hints, never measurements from this device.
    public var rank: Double {
        let latency = ping.flatMap { $0 > 0 ? 1 / (1 + Double($0) / 100) : nil } ?? 0.5
        let bandwidth = speed.flatMap { $0 > 0 ? min(1, log10(Double($0)) / 9) : nil } ?? 0.5
        let rating = score.flatMap { $0 > 0 ? min(1, log10(Double($0)) / 7) : nil } ?? 0.5
        let age = uptime.flatMap { $0 >= 0 ? min(1, Double($0) / 86_400_000) : nil } ?? 0.5
        return latency * 0.25 + bandwidth * 0.25 + rating * 0.10 + age * 0.10 + 0.15
    }
}

public enum HarborVPNGate {
    public static let feedURL = "https://www.vpngate.net/api/iphone/"

    /// The CSV CountryShort is the publisher's *source* country, not proof
    /// of the live VPN exit. Preserve it for labels when exit verification
    /// fails; never present it as a measured egress country.
    public static func publisherLocation(for node: HarborProxyNode) -> HarborProxyIPLocation? {
        guard node.protocolName == "openvpn",
              node.security.hasPrefix("vpngate-"),
              let code = countryCode(node.path), code != "ZZ" else { return nil }
        return HarborProxyIPLocation(ip: node.host, countryCode: code, locatedAt: nil)
    }

    public static func unclassifiedVolunteerIPs(in nodes: [HarborProxyNode],
                                                cached: Set<String>, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var ips: [String] = []
        for node in nodes where node.security != "vpngate-datacenter" {
            guard !cached.contains(node.host), seen.insert(node.host).inserted else { continue }
            ips.append(node.host)
            if ips.count == limit { break }
        }
        return ips
    }

    public static func parse(_ text: String, subscriptionID: String) -> [HarborProxyNode] {
        var parsed: [(node: HarborProxyNode, score: Double)] = []
        var seen = Set<String>()
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("*"), !line.hasPrefix("#") else { continue }
            let row = csvFields(line)
            guard row.count >= 15,
                  let encoded = Data(base64Encoded: row[14]),
                  encoded.count < 64_000,
                  let profile = String(data: encoded, encoding: .utf8),
                  let settings = OpenVPNProfile(profile),
                  isPublicIPv4(settings.server),
                  let country = countryCode(row[6]) else { continue }
            let hostname = row[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let datacenter = hostname.lowercased().hasPrefix("public-vpn")
            let key = "\(settings.server):\(settings.port):\(settings.proto)"
            guard seen.insert(key).inserted else { continue }
            let metrics = HarborVPNGateMetrics(score: Int(row[2]), ping: Int(row[3]), speed: Int64(row[4]), sessions: Int(row[7]), uptime: Int64(row[8]), totalUsers: Int64(row[9]))
            var node = HarborProxyNode(
                name: "\(country) · \(hostname.isEmpty ? settings.server : hostname)",
                protocolName: "openvpn", host: settings.server,
                port: settings.port, credential: row[14],
                network: settings.proto,
                security: datacenter ? "vpngate-datacenter" : "vpngate-unverified",
                path: country, subscriptionID: subscriptionID
            )
            node.vpnGateMetrics = metrics
            parsed.append((node, metrics.rank))
        }
        // Preserve every valid, distinct profile. Publisher metrics order
        // the initial list until the user has local measurements.
        return parsed.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.node.endpointSignature < rhs.node.endpointSignature
        }.map(\.node)
    }

    private static func countryCode(_ raw: String) -> String? {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return code
    }

    private static func isPublicIPv4(_ raw: String) -> Bool {
        let octets = raw.split(separator: ".", omittingEmptySubsequences: false)
            .compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        let a = octets[0], b = octets[1], c = octets[2]
        return a > 0 && a < 224 && a != 10 && a != 127
            && !(a == 100 && (64...127).contains(b))
            && !(a == 169 && b == 254)
            && !(a == 172 && (16...31).contains(b))
            && !(a == 192 && (b == 168 || b == 0))
            && !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)))
            && !(a == 203 && b == 0 && c == 113)
    }

    /// CSV fields may contain quoted commas in the operator or country name.
    private static func csvFields(_ line: String) -> [String] {
        var fields: [String] = []
        var value = ""
        var quoted = false
        let chars = Array(line)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "\"" {
                if quoted && index + 1 < chars.count && chars[index + 1] == "\"" {
                    value.append("\"")
                    index += 1
                } else {
                    quoted.toggle()
                }
            } else if char == "," && !quoted {
                fields.append(value)
                value = ""
            } else {
                value.append(char)
            }
            index += 1
        }
        fields.append(value)
        return fields
    }
}

/// Only an explicit user preference authorizes a chained connection.
public enum HarborVPNGateConnectionPreference: String, CaseIterable, Codable, Sendable {
    case direct
    case currentNode

    public init(from decoder: any Decoder) throws {
        if let raw = try? decoder.singleValueContainer().decode(String.self),
           let preference = Self(rawValue: raw) {
            self = preference
            return
        }
        // Previous versions encoded associated-value cases as keyed objects.
        let legacy = try decoder.container(keyedBy: LegacyKey.self)
        if legacy.contains(.direct) {
            self = .direct
        } else if legacy.contains(.warp) || legacy.contains(.subscription) {
            self = .currentNode
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Unknown VPN Gate connection preference"))
        }
    }

    private enum LegacyKey: String, CodingKey { case direct, warp, subscription }
}

public enum HarborVPNGateProbePolicy {
    public enum CandidateKind: Equatable, Sendable { case volunteer, residential }

    package static let candidateLimit = 30
    public static let downloadSampleBytes = 128 * 1024
    public static let minimumBytesPerSecond = 64 * 1024
    public static let resultLifetime: TimeInterval = 300

    public static func candidateKind(for node: HarborProxyNode, evidence: HarborProxyNetworkEvidence? = nil,
                                     now: Date = .now) -> CandidateKind? {
        guard node.protocolName == "openvpn", node.security != "vpngate-datacenter" else { return nil }
        switch evidence.flatMap({ $0.isFresh(now: now) ? $0.kind : nil }) {
        case .hosting: return nil
        case .residential: return .residential
        default: return .volunteer
        }
    }

    package static func publisherScoreOrder(_ nodes: [HarborProxyNode]) -> [HarborProxyNode] {
        nodes.sorted { ($0.vpnGateMetrics?.score ?? Int.min) > ($1.vpnGateMetrics?.score ?? Int.min) }
    }

    package static func topCandidates(in nodes: [HarborProxyNode], evidence: [String: HarborProxyNetworkEvidence],
                                      supportsUDP: Bool, now: Date = .now) -> [HarborProxyNode] {
        var selected: [HarborProxyNode] = []
        var seen = Set<HarborProxyNodeDeduplication.ServerAddress>()
        for node in publisherScoreOrder(nodes) {
            let address = HarborProxyNodeDeduplication.ServerAddress(node)
            guard !seen.contains(address),
                  candidateKind(for: node, evidence: evidence[node.host], now: now) != nil,
                  supportsUDP || node.network.lowercased() != "udp",
                  (try? HarborNativeOpenVPN.outbound(for: node, name: "check", allowLegacyDefaults: true)) != nil
            else { continue }
            seen.insert(address)
            selected.append(node)
            if selected.count == candidateLimit { break }
        }
        return selected
    }

    /// The list displays the last measurement for one route. Age affects
    /// live health checks and does not erase this recorded ordering.
    public static func lastMeasuredLatency(_ result: HarborProxyProbeResult?, on routeID: String?) -> Int? {
        guard let routeID, let result, result.realTested, result.probeRouteID == routeID,
              let delay = result.milliseconds, delay > 0 else { return nil }
        return delay
    }
}

/// Deliberately accepts only inline certificates and keys. It never follows
/// file paths or other commands embedded in an untrusted VPN Gate profile.
public struct OpenVPNProfile: Sendable {
    public let server: String
    public let port: Int
    public let proto: String
    public let ca: String
    public let cert: String
    public let key: String
    public let tlsAuth: String
    public let tlsCrypt: String
    public let tlsCryptV2: String
    public let keyDirection: String
    public let cipher: String
    public let dataCiphers: [String]
    public let auth: String
    public let compLZO: String
    public let device: String

    public init?(_ raw: String) {
        var values: [String: String] = [:]
        var blocks: [String: String] = [:]
        var block: String?
        var body = ""
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let current = block {
                if line.lowercased() == "</\(current)>" {
                    blocks[current] = body
                    block = nil
                    body = ""
                } else {
                    body += line + "\n"
                }
                continue
            }
            if line.hasPrefix("<"), line.hasSuffix(">"), !line.hasPrefix("</") {
                block = String(line.dropFirst().dropLast()).lowercased()
                continue
            }
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let directive = parts.first else { continue }
            if directive.lowercased() == "remote", parts.count >= 3,
               values["remote"] == nil {
                values["remote"] = parts[1]
                values["port"] = parts[2]
            } else if parts.count >= 2, values[directive.lowercased()] == nil {
                values[directive.lowercased()] = parts[1]
            }
        }
        guard let server = values["remote"], !server.isEmpty,
              let port = Int(values["port"] ?? ""), (1...65535).contains(port),
              let ca = blocks["ca"], ca.contains("BEGIN CERTIFICATE"),
              let cert = blocks["cert"], cert.contains("BEGIN CERTIFICATE"),
              let key = blocks["key"], key.contains("BEGIN PRIVATE KEY") || key.contains("BEGIN RSA PRIVATE KEY") else {
            return nil
        }
        let protocolValue = values["proto"]?.lowercased() ?? "tcp"
        guard protocolValue == "udp" || protocolValue.hasPrefix("tcp") else { return nil }
        self.server = server
        self.port = port
        self.proto = protocolValue == "udp" ? "udp" : "tcp"
        self.ca = ca
        self.cert = cert
        self.key = key
        self.tlsAuth = blocks["tls-auth"] ?? ""
        self.tlsCrypt = blocks["tls-crypt"] ?? ""
        self.tlsCryptV2 = blocks["tls-crypt-v2"] ?? ""
        self.keyDirection = values["key-direction"] ?? ""
        self.cipher = values["cipher"] ?? ""
        self.dataCiphers = values["data-ciphers"]?.split(separator: ":").map(String.init) ?? []
        self.auth = values["auth"] ?? ""
        self.compLZO = values["comp-lzo"] ?? ""
        self.device = values["dev"] ?? "tun"
    }
}


/// Strict mapping for the bundled Mihomo 1.19.33 OpenVPN adapter.
/// No external files or executable directives are accepted. The old parser
/// remains available for reading existing saved records; this converter is
/// deliberately conservative about activating new native outbounds.
public enum HarborNativeOpenVPN {
    public static func outbound(for node: HarborProxyNode, name: String,
                                allowLegacyDefaults: Bool = false) throws -> [String: Any] {
        func unsupported() -> HarborProxyError {
            .invalid("OpenVPN 配置包含未验证或无法无损转换的选项")
        }
        guard node.protocolName == "openvpn",
              let data = Data(base64Encoded: node.credential), data.count <= 64000,
              let text = String(data: data, encoding: .utf8),
              let profile = OpenVPNProfile(text),
              profile.server == node.host, profile.port == node.port,
              profile.proto == node.network, profile.device == "tun" else { throw unsupported() }

        var seen = Set<String>()
        var block: String?
        var blocks = Set<String>()
        var values: [String: [String]] = [:]
        let inline: Set<String> = ["ca", "cert", "key", "tls-auth", "tls-crypt", "tls-crypt-v2"]
        // client/nobind/persist-* are client process directives, not outbound
        // network/security constraints; the adapter owns those lifecycles.
        let flags: Set<String> = ["client", "tls-client", "nobind", "persist-key", "persist-tun", "pull"]
        let scalars: Set<String> = ["dev", "proto", "cipher", "data-ciphers", "data-ciphers-fallback",
            "auth", "comp-lzo", "key-direction", "ping", "ping-restart", "tran-window", "hand-window",
            "tun-mtu", "verb", "resolv-retry"]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let current = block {
                if trimmed.lowercased() == "</\(current)>" { block = nil }
                else if trimmed.hasPrefix("<") { throw unsupported() }
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            if trimmed.hasPrefix("<"), trimmed.hasSuffix(">"), !trimmed.hasPrefix("</") {
                let name = String(trimmed.dropFirst().dropLast()).lowercased()
                guard inline.contains(name), blocks.insert(name).inserted else { throw unsupported() }
                block = name
                continue
            }
            let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let key = parts.first?.lowercased(), seen.insert(key).inserted else { throw unsupported() }
            let args = Array(parts.dropFirst())
            if flags.contains(key) {
                guard args.isEmpty else { throw unsupported() }
            } else if key == "remote" {
                guard args.count == 2 else { throw unsupported() }
            } else if scalars.contains(key) {
                guard args.count == 1 else { throw unsupported() }
            } else {
                // Includes remote-cert-tls/verify-x509-name, auth-user-pass,
                // external certificate paths, scripts, plugins, and routes.
                // No silent loss of certificate constraints or authentication.
                throw unsupported()
            }
            values[key] = args
        }
        guard block == nil, blocks.isSuperset(of: ["ca", "cert", "key"]),
              blocks.intersection(["tls-auth", "tls-crypt", "tls-crypt-v2"]).count <= 1,
              allowLegacyDefaults || seen.contains("client") || seen.contains("tls-client"),
              values["proto"]?.first.map({ ["tcp", "tcp-client", "udp"].contains($0.lowercased()) }) ?? allowLegacyDefaults,
              values["dev"] == ["tun"] || (allowLegacyDefaults && values["dev"] == nil),
              values["remote"]?.count == 2,
              values["resolv-retry"] == nil || values["resolv-retry"] == ["infinite"],
              values["verb"]?.first.map({ Int($0).map { (0...4).contains($0) } == true }) ?? true,
              profile.compLZO.isEmpty || ["no", "yes"].contains(profile.compLZO),
              profile.keyDirection.isEmpty || ["0", "1"].contains(profile.keyDirection),
              profile.keyDirection.isEmpty || blocks.contains("tls-auth") else { throw unsupported() }

        var result: [String: Any] = [
            "name": name, "type": "openvpn", "server": profile.server,
            "port": profile.port, "proto": profile.proto, "dev": "tun",
            "ca": profile.ca, "cert": profile.cert, "key": profile.key,
            "handshake-timeout": 30
        ]
        for (key, value) in [("tls-auth", profile.tlsAuth), ("tls-crypt", profile.tlsCrypt),
                             ("tls-crypt-v2", profile.tlsCryptV2), ("key-direction", profile.keyDirection),
                             ("cipher", profile.cipher), ("auth", profile.auth), ("comp-lzo", profile.compLZO)] {
            if !value.isEmpty { result[key] = value }
        }
        if !profile.dataCiphers.isEmpty { result["data-ciphers"] = profile.dataCiphers }
        if let fallback = values["data-ciphers-fallback"]?.first { result["data-ciphers-fallback"] = fallback }
        for (directive, option, bounds) in [
            ("ping", "ping", 0...3600), ("ping-restart", "ping-restart", 1...86400),
            ("tran-window", "tran-window", 0...86400), ("hand-window", "handshake-timeout", 1...120),
            ("tun-mtu", "mtu", 1280...9000)
        ] {
            if let raw = values[directive]?.first {
                guard let value = Int(raw), bounds.contains(value) else { throw unsupported() }
                result[option] = value
            }
        }
        return result
    }
}

public enum HarborMihomoConfig {
    public static func make(node: HarborProxyNode, httpPort: Int,
                            underlaySocksPort: Int? = nil,
                            warpProfile: HarborWARPProfile? = nil,
                            nativeUnderlay: HarborProxyNode? = nil,
                            ruleMode: Bool? = nil,
                            forcedProxyDomains: [String] = [],
                            localHosts: [String] = [],
                            verificationHost: String? = nil,
                            localHostAddresses: [String: [String]] = [:]) throws -> Data {
        guard node.protocolName == "openvpn", (1024...65534).contains(httpPort),
              let data = Data(base64Encoded: node.credential),
              let text = String(data: data, encoding: .utf8),
              let profile = OpenVPNProfile(text),
              profile.server == node.host, profile.port == node.port,
              profile.proto == node.network else {
            throw HarborProxyError.invalid("OpenVPN 节点配置无效")
        }
        guard [underlaySocksPort != nil, warpProfile != nil, nativeUnderlay != nil].filter({ $0 }).count <= 1,
              nativeUnderlay.map({ $0.id != node.id && $0.protocolName != "openvpn" }) ?? true else {
            throw HarborProxyError.invalid("节点不能同时使用两条底层通道")
        }
        if let underlaySocksPort, !(1024...65535).contains(underlaySocksPort) {
            throw HarborProxyError.invalid("底座代理端口无效")
        }
        // Legacy process isolation does not make an unsupported TLS or
        // authentication constraint safe. Use the same strict mapper here.
        var outbound = try HarborNativeOpenVPN.outbound(for: node, name: "selected", allowLegacyDefaults: true)
        if underlaySocksPort != nil || nativeUnderlay != nil { outbound["dialer-proxy"] = "underlay" }
        if warpProfile != nil { outbound["dialer-proxy"] = "warp" }
        var proxies: [[String: Any]] = [outbound]
        if let warpProfile { proxies.append(try warpProfile.outbound()) }
        if let nativeUnderlay {
            var base = try HarborMihomoCatalog.outbound(for: nativeUnderlay)
            base["name"] = "underlay"
            proxies.append(base)
        }
        if let underlaySocksPort {
            proxies.append([
                "name": "underlay", "type": "socks5", "server": "127.0.0.1",
                "port": underlaySocksPort, "udp": true
            ])
        }
        // Resolve destination domains inside Mihomo instead of inheriting the
        // macOS resolver. The DoH upstreams are explicitly sent through the
        // selected OpenVPN outbound. IP-literal DoH URLs need no bootstrap
        // lookup on a local network whose DNS may return poisoned addresses.
        var dns: [String: Any] = [
            "enable": true,
            "ipv6": false,
            "enhanced-mode": "redir-host",
            "use-hosts": true,
            "use-system-hosts": false,
            "respect-rules": true,
            "default-nameserver": ["1.1.1.1", "8.8.8.8"],
            "proxy-server-nameserver": ["1.1.1.1", "8.8.8.8"],
            "nameserver": [
                "https://8.8.8.8/dns-query#selected",
                "https://8.8.4.4/dns-query#selected"
            ]
        ]
        var rules: [String] = []
        if let ruleMode {
            let forced = try HarborProxyDomainRules.normalized(forcedProxyDomains)
            rules += forced.map { "DOMAIN-SUFFIX,\($0),selected" }
            if let verificationHost { rules.append("DOMAIN,\(verificationHost),selected") }
            rules += localHosts.map { "DOMAIN,\($0),DIRECT" }
            rules += HarborProxyDomainRules.localNetworks.map {
                let family = $0.contains(":") ? "IP-CIDR6" : "IP-CIDR"
                return "\(family),\($0),DIRECT,no-resolve"
            }
            if ruleMode { rules += ["GEOSITE,CN,DIRECT", "GEOIP,CN,DIRECT"] }
            dns["direct-nameserver"] = ["system"]
        }
        rules.append("MATCH,selected")
        var config: [String: Any] = [
            "port": httpPort, "socks-port": httpPort + 1,
            "allow-lan": false, "bind-address": "127.0.0.1",
            "mode": "rule", "log-level": "warning",
            "dns": dns, "proxies": proxies, "rules": rules
        ]
        if ruleMode == true { config["geodata-mode"] = true }
        if !localHostAddresses.isEmpty { config["hosts"] = localHostAddresses }
        // JSON is valid YAML; it also avoids hand-quoting certificate blocks.
        return try JSONSerialization.data(withJSONObject: config,
                                          options: [.sortedKeys, .withoutEscapingSlashes])
    }

    public static func matches(configuration: Data, node: HarborProxyNode,
                               underlaySocksPort: Int? = nil,
                               warpProfile: HarborWARPProfile? = nil) -> Bool {
        guard node.protocolName == "openvpn",
              let expected = try? make(node: node, httpPort: HarborProxyPortPolicy.defaultHTTPPort,
                                       underlaySocksPort: underlaySocksPort,
                                       warpProfile: warpProfile),
              let actualObject = try? JSONSerialization.jsonObject(with: configuration) as? [String: Any],
              let expectedObject = try? JSONSerialization.jsonObject(with: expected) as? [String: Any],
              let actual = actualObject["proxies"] as? [[String: Any]],
              let wanted = expectedObject["proxies"] as? [[String: Any]],
              let actualDNS = actualObject["dns"] as? [String: Any],
              let wantedDNS = expectedObject["dns"] as? [String: Any],
              actual.count == wanted.count else { return false }
        var comparableDNS = actualDNS
        if comparableDNS["direct-nameserver"] as? [String] == ["system"] {
            comparableDNS.removeValue(forKey: "direct-nameserver")
        }
        guard NSDictionary(dictionary: comparableDNS).isEqual(to: wantedDNS) else { return false }
        return zip(actual, wanted).allSatisfy { pair in
            var expectedProxy = pair.1
            // Older running underlays omitted UDP. Adopt them with their
            // original capabilities, without restarting a working relay.
            if expectedProxy["name"] as? String == "underlay", pair.0["udp"] == nil {
                expectedProxy.removeValue(forKey: "udp")
            }
            return NSDictionary(dictionary: pair.0).isEqual(to: expectedProxy)
        }
    }
}
