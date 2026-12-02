import CryptoKit
import Foundation

/// An explicit relay underlay. Never infer a replacement path on failure.
public enum HarborVPNGateResidentRoute: Codable, Equatable, Sendable {
    case direct
    case native(HarborProxyNode)
    case xray(HarborProxyNode)
    case masque(account: HarborWARPAccount, endpoint: HarborWARPEndpoint)

    public var routeID: String {
        switch self {
        case .direct: "direct"
        case .native(let node):
            HarborWARPWireGuardProfile.isImportedNode(node)
                ? "wireguard:" + node.endpointSignature
                : "underlay:" + node.id + ":" + node.endpointSignature
        case .xray(let node): "xray-underlay:" + node.id + ":" + node.endpointSignature
        case .masque(let account, let endpoint):
            HarborWARPProfile(account: account, endpoint: endpoint).routeID
        }
    }
}

/// A disposable Mihomo process, using exactly the same core binary as the
/// primary. OpenVPN/underlay adapters are reclaimed by stopping this process.
package enum HarborVPNGateAuxiliaryConfiguration {
    package struct Plan {
        package let configuration: Data
        package let outbound: [String: Any]
        package let port: Int
    }
    package static func make(node: HarborProxyNode, route: HarborVPNGateResidentRoute,
                             port: Int, protectedPorts: Set<Int>) throws -> Plan {
        func invalid() -> HarborProxyError { .invalid("VPN Gate 隔离通道配置无效或存在本地循环") }
        guard (node.protocolName == "openvpn" || HarborIndependentWARP.isBuiltIn(node) && !HarborWARPWireGuardProfile.isImportedNode(node)), (1024...65534).contains(port),
              !protectedPorts.contains(port) else { throw invalid() }
        let blocked = protectedPorts.union([port])
        if HarborIndependentWARP.isBuiltIn(node) && !HarborWARPWireGuardProfile.isImportedNode(node) {
            guard case .masque(let account, let endpoint) = route else { throw invalid() }
            let profile = HarborWARPProfile(account: account, endpoint: endpoint)
            let legacy = try HarborWARPConfig.make(profile: profile, httpPort: port)
            guard var config = try JSONSerialization.jsonObject(with: legacy) as? [String: Any] else { throw invalid() }
            config["proxies"] = [try profile.outbound(name: "selected")]
            config["rules"] = ["MATCH,selected"]
            if var dns = config["dns"] as? [String: Any] {
                dns["nameserver"] = ["https://1.1.1.1/dns-query#selected"]
                config["dns"] = dns
            }
            return try authenticated(config, node: node, port: port, blocked: blocked)
        }
        func check(_ profile: HarborProxyNode) throws {
            guard !(blocked.contains(profile.port) && HarborGatewayConfiguration.isLoopback(profile.host))
            else { throw invalid() }
        }
        try check(node)
        var native: HarborProxyNode?
        var warp: HarborWARPProfile?
        switch route {
        case .direct: break
        case .native(let base):
            guard base.id != node.id, base.protocolName != "openvpn",
                  node.network.lowercased() != "udp" || HarborMihomoCatalog.supportsUDP(through: base)
            else { throw invalid() }
            try check(base)
            native = base
        case .xray: throw invalid()
        case .masque(let account, let endpoint):
            warp = HarborWARPProfile(account: account, endpoint: endpoint)
        }
        let legacy = try HarborMihomoConfig.make(node: node, httpPort: port,
            warpProfile: warp, nativeUnderlay: native)
        guard var config = try JSONSerialization.jsonObject(with: legacy) as? [String: Any]
        else { throw invalid() }
        config["log-level"] = "info"
        return try authenticated(config, node: node, port: port, blocked: blocked)
    }

    private static func authenticated(_ original: [String: Any], node: HarborProxyNode,
                                      port: Int, blocked: Set<Int>) throws -> Plan {
        var config = original
        let username = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let password = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        config.removeValue(forKey: "port")
        config["socks-port"] = port
        config["authentication"] = [username + ":" + password]
        config["skip-auth-prefixes"] = [String]()
        // Protect the main listeners and the helper itself from local loops.
        let guarded = try HarborGatewayConfiguration.protectMihomo(
            JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
            ports: blocked)
        return .init(configuration: guarded, outbound: [
            "name": HarborMihomoCatalog.internalName(for: node), "type": "socks5",
            "server": "127.0.0.1", "port": port, "username": username,
            "password": password, "udp": true
        ], port: port)
    }
}
