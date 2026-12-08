import CryptoKit
import Foundation

/// Builds the resident core's catalog without modifying the encrypted source
/// nodes. Unsupported legacy parameters are rejected instead of being dropped.
public enum HarborMihomoCatalog {
    public static let selector = "HARBOR-PROXY"
    public static let provider = "harbor-nodes"
    public static let automaticSelectionID = "com.codexharbor.proxy.automatic"
    package static let automaticGroup = "HARBOR-FASTEST"
    package static let automaticProvider = "harbor-fastest-candidates"
    package static let automaticPrefix = "harbor-auto-"
    package static let noAutomaticCandidate = automaticPrefix + "unavailable"
    package static let automaticCandidateLimit = 20
    package static let automaticProbeURL = URL(string: "https://www.gstatic.com/generate_204")!

    package static func selectionName(_ id: String?) -> String {
        guard let id else { return "REJECT" }
        return id == automaticSelectionID ? automaticGroup : internalName(forID: id)
    }

    package static func automaticName(forID id: String, signature: String?) -> String {
        let key = signature.map { "\(id.utf8.count):\(id)\($0)" } ?? id
        return automaticPrefix + internalName(forID: key).dropFirst("harbor-".count)
    }

    public static func permitsAutomaticProbes(protocolName: String) -> Bool {
        switch protocolName {
        case "vless", "vmess", "trojan", "shadowsocks", "ss", "hysteria2", "tuic", "http", "socks5":
            true
        default:
            false
        }
    }

    public static func internalName(for node: HarborProxyNode) -> String {
        internalName(forID: node.id)
    }

    public static func supportsUDP(through node: HarborProxyNode) -> Bool {
        guard node.protocolName != "http", node.protocolName != "openvpn",
              let outbound = try? outbound(for: node) else { return false }
        return outbound["udp"] as? Bool == true || outbound["udp-over-tcp"] as? Bool == true
    }

    public static func internalName(forID id: String) -> String {
        "harbor-" + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    package static func supportsConfiguration(_ node: HarborProxyNode) -> Bool {
        if node.protocolName == "openvpn" {
            return (try? HarborNativeOpenVPN.outbound(for: node, name: "check", allowLegacyDefaults: true)) != nil
        }
        return HarborIndependentWARP.isBuiltIn(node) || (try? outbound(for: node)) != nil
    }

    public static func outbound(for node: HarborProxyNode) throws -> [String: Any] {
        if let options = node.mihomoOptions {
            var imported = try HarborMihomoImport.validatedOptions(options, for: node)
            imported["name"] = internalName(for: node)
            return imported
        }
        func unsupported() -> HarborProxyError {
            .invalid("节点需要兼容模式：存在无法无损转换的协议或参数")
        }
        guard !node.id.isEmpty, !node.host.isEmpty, (1...65535).contains(node.port),
              !node.credential.isEmpty else { throw unsupported() }
        if HarborWARPWireGuardProfile.isImportedNode(node) {
            return try HarborWARPWireGuardProfile.decode(node: node).outbound(name: internalName(for: node))
        }
        let network = node.network.isEmpty ? "tcp" : node.network
        let security = node.security.isEmpty ? "none" : node.security
        let name = internalName(for: node)
        var result: [String: Any] = ["name": name, "server": node.host, "port": node.port, "udp": true]
        switch node.protocolName {
        case "vless", "vmess":
            guard UUID(uuidString: node.credential) != nil else { throw unsupported() }
            result["type"] = node.protocolName
            result["uuid"] = node.credential
            if node.protocolName == "vless" {
                guard node.encryption.isEmpty || node.encryption == "none", node.alterID == 0,
                      node.flow.isEmpty || node.flow == "xtls-rprx-vision" else { throw unsupported() }
                if !node.flow.isEmpty { result["flow"] = node.flow }
            } else {
                guard node.flow.isEmpty, node.alterID >= 0 else { throw unsupported() }
                result["alterId"] = node.alterID
                result["cipher"] = node.encryption.isEmpty ? "auto" : node.encryption
            }
        case "trojan":
            guard security == "tls" || security == "reality", node.flow.isEmpty,
                  node.alterID == 0, node.encryption.isEmpty || node.encryption == "none" else { throw unsupported() }
            result["type"] = "trojan"
            result["password"] = node.credential
        case "shadowsocks":
            guard network == "tcp", security == "none", !node.encryption.isEmpty,
                  node.sni.isEmpty, node.headerHost.isEmpty, node.path.isEmpty,
                  node.fingerprint.isEmpty, node.publicKey.isEmpty, node.shortID.isEmpty,
                  node.flow.isEmpty, node.alterID == 0 else { throw unsupported() }
            result["type"] = "ss"
            result["cipher"] = node.encryption
            result["password"] = node.credential
            return result
        default:
            throw unsupported()
        }

        guard ["tcp", "ws", "grpc"].contains(network),
              ["none", "tls", "reality"].contains(security) else { throw unsupported() }
        if !node.flow.isEmpty && (network != "tcp" || security == "none") { throw unsupported() }
        if node.protocolName != "trojan" { result["tls"] = security != "none" }
        result["network"] = network
        if security != "none" {
            result[node.protocolName == "trojan" ? "sni" : "servername"] = node.sni.isEmpty ? node.host : node.sni
            result["skip-cert-verify"] = false
            if !node.fingerprint.isEmpty { result["client-fingerprint"] = node.fingerprint }
        } else if !node.sni.isEmpty || !node.fingerprint.isEmpty {
            throw unsupported()
        }
        if security == "reality" {
            guard network != "ws", !node.publicKey.isEmpty else { throw unsupported() }
            result["reality-opts"] = ["public-key": node.publicKey, "short-id": node.shortID]
        } else if !node.publicKey.isEmpty || !node.shortID.isEmpty {
            throw unsupported()
        }
        switch network {
        case "ws":
            var ws: [String: Any] = ["path": node.path.isEmpty ? "/" : node.path]
            if !node.headerHost.isEmpty { ws["headers"] = ["Host": node.headerHost] }
            result["ws-opts"] = ws
        case "grpc":
            guard node.headerHost.isEmpty else { throw unsupported() }
            result["grpc-opts"] = ["grpc-service-name": node.path]
        default:
            guard node.headerHost.isEmpty, node.path.isEmpty else { throw unsupported() }
        }
        return result
    }

    /// All nodes must convert. Callers retain the original catalog on error.
    public static func providerData(nodes: [HarborProxyNode]) throws -> Data {
        let names = nodes.map(internalName)
        guard Set(names).count == names.count else {
            throw HarborProxyError.invalid("代理节点内部 ID 重复")
        }
        return try json(["proxies": try nodes.map(outbound)])
    }

    public static func configuration(httpPort: Int, controllerPort: Int, secret: String,
                                     ruleMode: Bool, forcedDomains: [String],
                                     localHostAddresses: [String: [String]] = [:],
                                     directDomains: [String] = [], directMode: Bool = false,
                                     automaticEnabled: Bool = false) throws -> Data {
        _ = try HarborProxyPortPolicy.validate(httpPort: httpPort)
        guard (1024...65535).contains(controllerPort), controllerPort != httpPort,
              controllerPort != httpPort + 1, secret.utf8.count >= 32 else {
            throw HarborProxyError.invalid("本地控制接口配置无效")
        }
        let forced = try HarborProxyDomainRules.normalized(forcedDomains)
        guard localHostAddresses.count <= 256,
              localHostAddresses.allSatisfy({ host, addresses in
                  !host.isEmpty && host.utf8.count < 254 &&
                  host.utf8.allSatisfy { (97...122).contains($0) || (65...90).contains($0) ||
                      (48...57).contains($0) || [45, 46, 95].contains($0) } &&
                  !addresses.isEmpty && addresses.count <= 8 &&
                  addresses.allSatisfy { HarborIPAddress.normalizedLiteral($0) != nil }
              }) else { throw HarborProxyError.invalid("本机 hosts 配置无效") }
        // Internal health and exit-observation targets must traverse the
        // selected outbound even when regional direct routing is enabled.
        var rules = ["www.gstatic.com", "checkip.amazonaws.com", "api.ipify.org", "www.cloudflare.com"]
            .map { "DOMAIN,\($0),\(selector)" }
        rules += forced.map { "DOMAIN-SUFFIX,\($0),\(selector)" }
        // Sink entries in /etc/hosts represent a block, never a local dial.
        let blockedHosts = localHostAddresses.filter { $0.value.contains("0.0.0.0") || $0.value.contains("::") }
        let hosts = localHostAddresses.filter { blockedHosts[$0.key] == nil }
        rules += blockedHosts.keys.sorted().map { "DOMAIN,\($0),REJECT" }
        rules += try HarborProxyDomainRules.normalized(directDomains).map { "DOMAIN-SUFFIX,\($0),DIRECT" }
        rules += hosts.keys.sorted().map { "DOMAIN,\($0),DIRECT" }
        rules += HarborProxyDomainRules.localNetworks.map {
            "\($0.contains(":") ? "IP-CIDR6" : "IP-CIDR"),\($0),DIRECT,no-resolve"
        }
        let regionalRules = ruleMode && !directMode
        if regionalRules { rules += ["GEOSITE,CN,DIRECT", "GEOIP,CN,DIRECT"] }
        rules.append(directMode ? "MATCH,DIRECT" : "MATCH,\(selector)")
        var providers: [String: [String: Any]] = [provider: [
            "type": "file", "path": "./harbor-nodes.json",
            "exclude-filter": "^\(automaticPrefix)", "health-check": ["enable": false]
        ]]
        var groups: [[String: Any]] = []
        var choices = ["REJECT"]
        if automaticEnabled {
            providers[automaticProvider] = [
                "type": "file", "path": "./harbor-nodes.json", "filter": "^\(automaticPrefix)",
                // With no URL here or on the group, Mihomo uses its
                // default test URL and does not schedule unchecked probes.
                "health-check": ["enable": false]
            ]
            groups.append([
                "name": automaticGroup, "type": "url-test", "use": [automaticProvider],
                "tolerance": 50, "empty-fallback": "REJECT", "expected-status": 204
            ])
            choices.append(automaticGroup)
        }
        groups.append(["name": selector, "type": "select", "proxies": choices, "use": [provider]])

        var config: [String: Any] = [
            "port": httpPort, "socks-port": httpPort + 1, "allow-lan": false,
            "bind-address": "127.0.0.1", "mode": "rule", "log-level": "warning",
            "external-controller": "127.0.0.1:\(controllerPort)", "secret": secret,
            "profile": ["store-selected": true],
            "proxy-providers": providers, "proxy-groups": groups,
            "rules": rules,
            "dns": [
                "enable": true, "ipv6": true, "enhanced-mode": "redir-host",
                "use-system-hosts": false, "respect-rules": true,
                "default-nameserver": ["1.1.1.1", "8.8.8.8"],
                "proxy-server-nameserver": ["system"],
                "direct-nameserver": ["system"],
                "nameserver": ["https://8.8.8.8/dns-query#\(selector)"]
            ]
        ]
        if regionalRules { config["geodata-mode"] = true }
        if !hosts.isEmpty { config["hosts"] = hosts }
        return try json(config)
    }

    private static func json(_ value: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
