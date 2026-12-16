import Foundation

/// Imported WireGuard identity, separate from the existing P-256 MASQUE
/// account. Only a user-supplied profile can initialize this identity.
/// Persist inside the existing encrypted proxy state, never UserDefaults.
public struct HarborWARPWireGuardProfile: Codable, Equatable, Sendable {
    public let privateKey: String
    public let publicKey: String
    public let presharedKey: String?
    public let ipv4: String?
    public let ipv6: String?
    public let server: String
    public let port: Int
    public let dns: [String]
    public let mtu: Int?
    public let keepalive: Int?
    public let reserved: [UInt8]?
    // Optional for compatibility with older encrypted WARP identities.
    public let allowedIPs: [String]?

    public init(importing raw: String, reserved: [UInt8]? = nil) throws {
        guard raw.utf8.count <= 16384 else { throw Self.invalid() }
        var section = ""
        var values: [String: [String: String]] = [:]
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed == "[Interface]" || trimmed == "[Peer]" {
                section = trimmed
                guard values[section] == nil else { throw Self.invalid() }
                values[section] = [:]
                continue
            }
            let fields = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, values[section] != nil else { throw Self.invalid() }
            let key = fields[0].trimmingCharacters(in: .whitespaces)
            let value = fields[1].trimmingCharacters(in: .whitespaces)
            let allowed = section == "[Interface]"
                ? ["PrivateKey", "Address", "DNS", "MTU"]
                : ["PublicKey", "PresharedKey", "Endpoint", "AllowedIPs", "PersistentKeepalive", "Reserved"]
            guard allowed.contains(key), !value.isEmpty, values[section]?[key] == nil else {
                // In particular, never ignore wg-quick executable hooks or
                // silently drop unsupported routing/peer options.
                throw Self.invalid()
            }
            values[section]?[key] = value
        }
        guard let interface = values["[Interface]"], let peer = values["[Peer]"],
              let privateKey = interface["PrivateKey"], let publicKey = peer["PublicKey"],
              let addresses = interface["Address"], let endpoint = peer["Endpoint"],
              let allowed = peer["AllowedIPs"] else { throw Self.invalid() }
        self.privateKey = privateKey
        self.publicKey = publicKey
        presharedKey = peer["PresharedKey"]
        var v4: String?
        var v6: String?
        for address in Self.list(addresses) {
            let parts = address.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]),
                  let literal = HarborIPAddress.normalizedLiteral(String(parts[0])) else { throw Self.invalid() }
            if literal.contains(":") {
                guard v6 == nil, (1...128).contains(prefix) else { throw Self.invalid() }
                v6 = "\(literal)/\(prefix)"
            } else {
                guard v4 == nil, (1...32).contains(prefix) else { throw Self.invalid() }
                v4 = "\(literal)/\(prefix)"
            }
        }
        ipv4 = v4
        ipv6 = v6
        let routes = try Self.fullRoutes(Self.list(allowed))
        guard v4 == nil || routes.contains("0.0.0.0/0"),
              v6 == nil || routes.contains("::/0") else {
            throw HarborProxyError.invalid("WireGuard AllowedIPs 未覆盖配置的地址族")
        }
        allowedIPs = routes
        guard let url = URLComponents(string: "udp://" + endpoint),
              url.user == nil, url.password == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil,
              let host = url.host, let port = url.port else { throw Self.invalid() }
        server = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
        dns = interface["DNS"].map(Self.list) ?? []
        mtu = try Self.integer(interface["MTU"])
        keepalive = try Self.integer(peer["PersistentKeepalive"])
        if let rawReserved = peer["Reserved"] {
            let parts = Self.list(rawReserved)
            let bytes = parts.compactMap(UInt8.init)
            guard parts.count == 3, bytes.count == 3,
                  reserved == nil || reserved == bytes else { throw Self.invalid() }
            self.reserved = bytes
        } else {
            self.reserved = reserved
        }
        try validate()
    }

    // Only equivalent full-tunnel routes can be normalized. Never expand a
    // partial VPN route into a full-tunnel route or execute wg-quick hooks.
    static func fullRoutes(_ raw: [String]) throws -> [String] {
        var routes = Set(raw)
        for (first, second, full) in [
            ("0.0.0.0/1", "128.0.0.0/1", "0.0.0.0/0"),
            ("::/1", "8000::/1", "::/0")
        ] {
            if routes.contains(first) && routes.contains(second) {
                routes.remove(first)
                routes.remove(second)
                routes.insert(full)
            }
        }
        guard !routes.isEmpty, routes.isSubset(of: ["0.0.0.0/0", "::/0"]) else {
            throw HarborProxyError.invalid("WireGuard AllowedIPs 仅支持完整 IPv4/IPv6 网段或等价的两段 /1 路由")
        }
        return ["0.0.0.0/0", "::/0"].filter { routes.contains($0) }
    }

    static func validKey(_ key: String) -> Bool {
        guard let data = Data(base64Encoded: key), data.count == 32 else { return false }
        return data.contains { $0 != 0 }
    }

    public func validate() throws {
        func validAddress(_ address: String?, ipv6: Bool) -> Bool {
            guard let address else { return true }
            let parts = address.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]),
                  let literal = HarborIPAddress.normalizedLiteral(String(parts[0])),
                  literal.contains(":") == ipv6 else { return false }
            return (1...(ipv6 ? 128 : 32)).contains(prefix)
        }
        guard Self.validKey(privateKey), Self.validKey(publicKey),
              presharedKey.map(Self.validKey) ?? true else {
            throw HarborProxyError.invalid("WireGuard 密钥必须是有效的 32 字节 Base64 编码")
        }
        if let allowedIPs {
            let routes = try Self.fullRoutes(allowedIPs)
            guard ipv4 == nil || routes.contains("0.0.0.0/0"),
                  ipv6 == nil || routes.contains("::/0") else { throw Self.invalid() }
        }
        guard ipv4 != nil || ipv6 != nil,
              validAddress(ipv4, ipv6: false), validAddress(ipv6, ipv6: true),
              (1...65535).contains(port), !server.isEmpty,
              HarborIPAddress.normalizedLiteral(server) != nil ||
                (server.utf8.count <= 253 && server.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || $0 == 45 || $0 == 46
                }),
              dns.count <= 4, dns.allSatisfy({ HarborIPAddress.normalizedLiteral($0) != nil }),
              mtu.map({ (1280...1500).contains($0) }) ?? true,
              keepalive.map({ (0...65535).contains($0) }) ?? true,
              reserved.map({ $0.count == 3 }) ?? true else { throw Self.invalid() }
    }

    public var endpointText: String {
        (server.contains(":") ? "[\(server)]" : server) + ":\(port)"
    }

    /// Change only the peer endpoint, never enroll or regenerate credentials.
    public func replacingEndpoint(_ raw: String) throws -> Self {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 300,
              let url = URLComponents(string: "udp://" + text),
              url.user == nil, url.password == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil,
              let host = url.host, let port = url.port else { throw Self.invalid() }
        let value = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return try Self(copying: self, server: HarborIPAddress.normalizedLiteral(value) ?? value.lowercased(), port: port)
    }

    private init(copying source: Self, server: String, port: Int) throws {
        privateKey = source.privateKey
        publicKey = source.publicKey
        presharedKey = source.presharedKey
        ipv4 = source.ipv4
        ipv6 = source.ipv6
        dns = source.dns
        mtu = source.mtu
        keepalive = source.keepalive
        reserved = source.reserved
        allowedIPs = source.allowedIPs
        self.server = server
        self.port = port
        try validate()
    }

    /// At most five explicit, deduplicated candidates including the current endpoint.
    public func endpointCandidates(_ raw: String) throws -> [Self] {
        guard raw.utf8.count <= 2048 else { throw Self.invalid() }
        var result = [try replacingEndpoint(endpointText)]
        for item in raw.components(separatedBy: CharacterSet(charactersIn: ",;\n")) {
            if item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let profile = try replacingEndpoint(item)
            if !result.contains(where: { $0.endpointText == profile.endpointText }) {
                guard result.count < 5 else { throw Self.invalid() }
                result.append(profile)
            }
        }
        return result
    }

    private static let credentialPrefix = "wireguard-profile-v1:"

    /// Reuse the existing encrypted node catalog and its signature/identity
    /// mechanism. The built-in ID is unchanged; MASQUE enrollment is separate.
    public func node() throws -> HarborProxyNode {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var node = HarborIndependentWARP.node
        node.host = server
        node.port = port
        node.credential = Self.credentialPrefix + (try encoder.encode(self)).base64EncodedString()
        return node
    }

    /// Regular single-peer WireGuard nodes use the existing encrypted Mihomo
    /// catalog, never the reserved built-in WARP identity.
    public func ordinaryNode(name: String? = nil) throws -> HarborProxyNode {
        var options = try outbound(name: name ?? "WireGuard · " + endpointText)
        if let reserved { options["reserved"] = reserved.map(Int.init) }
        options["allowed-ips"] = allowedIPs ?? [ipv4 == nil ? nil : "0.0.0.0/0",
                                                ipv6 == nil ? nil : "::/0"].compactMap { $0 }
        guard let node = HarborMihomoImport.nodeFromOptions(options) else { throw Self.invalid() }
        return node
    }

    public static func isImportedNode(_ node: HarborProxyNode) -> Bool {
        HarborIndependentWARP.isBuiltIn(node) && node.credential.hasPrefix(credentialPrefix)
    }

    public static func decode(node: HarborProxyNode) throws -> Self {
        guard isImportedNode(node), node.credential.utf8.count <= 32768,
              let data = Data(base64Encoded: String(node.credential.dropFirst(credentialPrefix.count))),
              let profile = try? JSONDecoder().decode(Self.self, from: data),
              profile.server == node.host, profile.port == node.port else { throw invalid() }
        try profile.validate()
        return profile
    }

    public func outbound(name: String) throws -> [String: Any] {
        try validate()
        var result: [String: Any] = [
            "name": name, "type": "wireguard", "server": server, "port": port,
            "private-key": privateKey, "public-key": publicKey, "udp": true
        ]
        if let ipv4 { result["ip"] = ipv4 }
        if let ipv6 { result["ipv6"] = ipv6 }
        if let presharedKey { result["pre-shared-key"] = presharedKey }
        if let mtu { result["mtu"] = mtu }
        if let keepalive { result["persistent-keepalive"] = keepalive }
        if let reserved { result["reserved"] = reserved }
        if !dns.isEmpty {
            result["remote-dns-resolve"] = true
            result["dns"] = dns
        }
        return result
    }

    private static func list(_ text: String) -> [String] {
        text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func integer(_ raw: String?) throws -> Int? {
        guard let raw else { return nil }
        guard let value = Int(raw) else { throw invalid() }
        return value
    }

    private static func invalid() -> HarborProxyError {
        .invalid("WireGuard Profile 无效或包含不能安全转换的参数")
    }
}
