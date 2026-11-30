import Foundation

/// A disposable, controller-only core. Special L3 adapters may keep
/// handshake goroutines alive after a URLTest, so bound the catalog and
/// retire the entire process after a wave, not just the HTTP request.
public enum HarborMihomoProbeConfiguration {
    public static let batchLimit = 20
    public static let ordinaryBatchLimit = 1_000
    public enum Underlay: Sendable {
        case direct
        case native(HarborProxyNode)
        case masque(HarborWARPProfile)
        case socks(Int)
    }

    public static func make(nodes: [HarborProxyNode], controllerPort: Int, secret: String,
                            underlay: Underlay = .direct, legacyWARP: HarborWARPProfile? = nil,
                            wireGuardCandidates: [String: HarborWARPWireGuardProfile] = [:],
                            exposeProxy: Bool = false, relayHTTPPorts: [String: Int] = [:]) throws -> Data {
        func invalid() -> HarborProxyError { .invalid("隔离测速配置或底层路径无效") }
        let special = !wireGuardCandidates.isEmpty || nodes.contains { $0.protocolName == "openvpn" || HarborIndependentWARP.isBuiltIn($0) }
        guard wireGuardCandidates.isEmpty ||
            (wireGuardCandidates.count == nodes.count && nodes.count <= 5 &&
             Set(wireGuardCandidates.keys) == Set(nodes.map(\.id))) else { throw invalid() }
        guard !nodes.isEmpty, nodes.count <= (special ? batchLimit : ordinaryBatchLimit),
              Set(nodes.map(\.id)).count == nodes.count,
              (1024...65535).contains(controllerPort), secret.utf8.count >= 32,
              !exposeProxy || (nodes.count == 1 && controllerPort < 65535) else { throw invalid() }
        guard relayHTTPPorts.isEmpty ||
            (!exposeProxy && Set(relayHTTPPorts.keys) == Set(nodes.filter { $0.protocolName == "openvpn" }.map(\.id))
             && Set(relayHTTPPorts.values).count == relayHTTPPorts.count
             && relayHTTPPorts.values.allSatisfy({ (1024...65535).contains($0) && $0 != controllerPort })) else {
            throw invalid()
        }
        let names = nodes.map(HarborMihomoCatalog.internalName)
        let usesUDPRelay = nodes.contains { $0.protocolName == "openvpn" && $0.network.lowercased() == "udp" }
        let localPorts = Set([controllerPort] + Array(relayHTTPPorts.values) + (exposeProxy ? [controllerPort + 1] : []))
        func ownsEndpoint(_ node: HarborProxyNode) -> Bool {
            localPorts.contains(node.port) && HarborGatewayConfiguration.isLoopback(node.host)
        }
        guard !nodes.contains(where: ownsEndpoint) else { throw invalid() }
        let baseName = "harbor-probe-underlay"
        var base: [String: Any]?
        switch underlay {
        case .direct: break
        case .native(let node):
            guard !nodes.contains(where: { $0.id == node.id }), node.protocolName != "openvpn",
                  !ownsEndpoint(node), !usesUDPRelay || HarborMihomoCatalog.supportsUDP(through: node) else { throw invalid() }
            var outbound = try HarborMihomoCatalog.outbound(for: node)
            outbound["name"] = baseName
            base = outbound
        case .masque(let profile):
            base = try profile.outbound(name: baseName)
        case .socks(let port):
            guard (1024...65535).contains(port), !localPorts.contains(port) else { throw invalid() }
            base = ["name": baseName, "type": "socks5", "server": "127.0.0.1", "port": port, "udp": true]
        }

        var proxies = try nodes.map { node -> [String: Any] in
            let name = HarborMihomoCatalog.internalName(for: node)
            if let profile = wireGuardCandidates[node.id] {
                var identity = node
                identity.id = HarborIndependentWARP.nodeID
                guard base == nil, legacyWARP == nil, node.id.hasPrefix("harbor-warp-probe-"),
                      (try? HarborWARPWireGuardProfile.decode(node: identity)) == profile else { throw invalid() }
                return try profile.outbound(name: name)
            }
            if node.protocolName == "openvpn" {
                var outbound = try HarborNativeOpenVPN.outbound(for: node, name: name, allowLegacyDefaults: true)
                if base != nil { outbound["dialer-proxy"] = baseName }
                return outbound
            }
            guard base == nil else { throw invalid() }
            if HarborIndependentWARP.isBuiltIn(node), !HarborWARPWireGuardProfile.isImportedNode(node) {
                guard let legacyWARP else { throw invalid() }
                return try legacyWARP.outbound(name: name)
            }
            return try HarborMihomoCatalog.outbound(for: node)
        }
        if let base { proxies.append(base) }
        // Latency-only batches use the controller. An explicit data request
        // may use one private listener pinned to its only outbound.
        var configuration: [String: Any] = [
            "allow-lan": false, "bind-address": "127.0.0.1", "mode": "rule",
            "log-level": relayHTTPPorts.isEmpty ? "warning" : "debug",
            "external-controller": "127.0.0.1:\(controllerPort)",
            "secret": secret, "profile": ["store-selected": false],
            "proxies": proxies,
            "proxy-groups": [["name": HarborMihomoCatalog.selector, "type": "select",
                              "proxies": ["REJECT"] + names]],
            "rules": [exposeProxy ? "MATCH,\(names[0])" : "MATCH,REJECT"]
        ]
        if exposeProxy { configuration["mixed-port"] = controllerPort + 1 }
        if !relayHTTPPorts.isEmpty {
            configuration["listeners"] = nodes.compactMap { node -> [String: Any]? in
                guard let port = relayHTTPPorts[node.id] else { return nil }
                return ["name": "probe-\(port)", "type": "http", "port": port,
                        "listen": "127.0.0.1", "proxy": HarborMihomoCatalog.internalName(for: node)]
            }
        }
        return try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
