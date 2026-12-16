import CryptoKit
import Foundation
import SQLite3

/// Stable listener ports. Never auto-increment to another pair when occupied.
public enum HarborProxyPortPolicy {
    public static let defaultHTTPPort = 18080
    public static let defaultSOCKSPort = 18081

    @discardableResult
    public static func validate(httpPort: Int) throws -> Int {
        guard (1024...65534).contains(httpPort) else {
            throw HarborProxyError.invalid("HTTP 代理端口必须在 1024～65534 之间（SOCKS5 使用下一端口）")
        }
        return httpPort
    }

    public static func socksPort(for httpPort: Int) -> Int { httpPort + 1 }
}

/// Local readiness is independent of external HTTPS probe success; network
/// verification is performed asynchronously after the listeners are ready.
public enum HarborProxyStartupPolicy {
    public static func canPublishListenerReady(engineRunning: Bool, portsListening: Bool) -> Bool {
        engineRunning && portsListening
    }
}

/// Latest-intent-wins node activation, independent of engine startup and teardown.
public struct HarborProxyActivationQueue: Sendable {
    public struct Request: Sendable, Equatable {
        public let nodeID: String
        public let restart: Bool
        public let userInitiated: Bool
    }

    private var pending: Request?

    public init() {}

    public mutating func enqueue(_ nodeID: String, restart: Bool, userInitiated: Bool) {
        pending = Request(nodeID: nodeID, restart: restart, userInitiated: userInitiated)
    }

    /// Allows an in-flight preconnection test to avoid committing an outdated
    /// node when the user has already requested a different one.
    public var hasPending: Bool { pending != nil }

    public mutating func takeNext() -> Request? {
        defer { pending = nil }
        return pending
    }

    public mutating func clear() {
        pending = nil
    }
}

public struct HarborProxyNode: Codable, Identifiable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var customName: String?
    public var automaticName: String?
    public var protocolName: String
    public var host: String
    public var port: Int
    public var credential: String
    public var encryption: String
    public var network: String
    public var security: String
    public var sni: String
    public var headerHost: String
    public var path: String
    public var fingerprint: String
    public var publicKey: String
    public var shortID: String
    public var flow: String
    public var alterID: Int
    public var subscriptionID: String
    /// Canonical Mihomo options for imported nodes that the legacy fields
    /// cannot represent. Kept with the encrypted catalog.
    public var mihomoOptions: Data? = nil
    /// Explicit consent for this manually imported Hysteria2 profile only.
    public var allowInsecureHysteria2: Bool? = nil
    public var vpnGateMetrics: HarborVPNGateMetrics? = nil
    public init(id: String = UUID().uuidString, name: String, customName: String? = nil,
                automaticName: String? = nil,
                protocolName: String, host: String,
                port: Int, credential: String, encryption: String = "none", network: String = "tcp",
                security: String = "none", sni: String = "", headerHost: String = "", path: String = "",
                fingerprint: String = "", publicKey: String = "", shortID: String = "",
                flow: String = "", alterID: Int = 0, subscriptionID: String = "") {
        self.id = id; self.name = name; self.customName = customName
        self.automaticName = automaticName
        self.protocolName = protocolName; self.host = host
        self.port = port; self.credential = credential; self.encryption = encryption
        self.network = network; self.security = security; self.sni = sni
        self.headerHost = headerHost; self.path = path; self.fingerprint = fingerprint
        self.publicKey = publicKey; self.shortID = shortID; self.flow = flow
        self.alterID = alterID; self.subscriptionID = subscriptionID
    }
    public var label: String { "\(protocolName.uppercased()) · \(host):\(port)" + (allowInsecureHysteria2 == true ? " · TLS 未校验" : "") }
    public var displayName: String { customName ?? automaticName ?? name }

    /// Stable, opaque key for the actual remote outbound configuration. Never
    /// use a node ID alone: a subscription may retain IDs while replacing the
    /// server, credentials or transport. Display names do not affect the key.
    public var endpointSignature: String {
        var endpoint = self
        endpoint.id = ""
        endpoint.name = ""
        endpoint.customName = nil
        endpoint.automaticName = nil
        endpoint.subscriptionID = ""
        endpoint.vpnGateMetrics = nil
        // JSONEncoder's default object-key order is not stable across
        // processes/toolchains; hashes must survive restarts and macOS CI.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(endpoint) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A built-in, subscription-free connection identity. It never represents a
/// discovered server or a third-party subscription. The MASQUE endpoint and
/// credentials are obtained only through HarborWARPRegistration at activation.
public enum HarborIndependentWARP {
    public static let nodeID = "com.codexharbor.builtin.warp"

    public static var node: HarborProxyNode {
        HarborProxyNode(
            id: nodeID, name: "Cloudflare WARP · 无订阅",
            protocolName: "warp", host: "warp.internal", port: 443,
            credential: "builtin", subscriptionID: ""
        )
    }

    public static func isBuiltIn(_ node: HarborProxyNode) -> Bool {
        node.id == nodeID && node.protocolName == "warp" && node.subscriptionID.isEmpty
    }
}

/// Connection equality ignores display metadata and source membership.
/// Credentials and every transport option remain part of the key.
public enum HarborProxyNodeDeduplication {
    public struct Result: Sendable {
        public let nodes: [HarborProxyNode]
        public let replacementIDs: [String: String]
    }

    package struct ServerAddress: Hashable, Sendable {
        let host: String
        let port: Int
        // Different WireGuard identities may share a single peer endpoint.
        // Do not hide them behind the address-only community-node grouping.
        let wireGuardIdentity: String?

        package init(_ node: HarborProxyNode) {
            host = HarborIPAddress.normalizedLiteral(node.host) ?? node.host.lowercased()
            port = node.port
            wireGuardIdentity = node.protocolName == "wireguard" ? node.endpointSignature : nil
        }
    }

    /// Keep one visible node per address from an already ranked list.
    /// A pending or active selection wins at its address, followed by a compatible profile.
    package static func onePerAddress(
        _ rankedNodes: [HarborProxyNode], prioritizing preferredIDs: [String] = [],
        preferring supportedIDs: Set<String> = []
    ) -> [HarborProxyNode] {
        let preferred = preferredIDs.compactMap { id in rankedNodes.first { $0.id == id } }
        let preferredByAddress = Dictionary(preferred.map { (ServerAddress($0), $0.id) },
                                            uniquingKeysWith: { first, _ in first })
        let supportedAddresses = supportedIDs.isEmpty ? [] : Set(rankedNodes.lazy.filter {
            supportedIDs.contains($0.id)
        }.map(ServerAddress.init))
        var seen = Set<ServerAddress>()
        return rankedNodes.filter { node in
            let address = ServerAddress(node)
            if let preferredID = preferredByAddress[address] {
                guard node.id == preferredID else { return false }
            } else if supportedAddresses.contains(address), !supportedIDs.contains(node.id) {
                return false
            }
            return seen.insert(address).inserted
        }
    }

    static func endpoint(_ node: HarborProxyNode, withinSubscriptions: Bool = false) -> HarborProxyNode {
        var key = node
        key.id = ""
        key.name = ""
        key.customName = nil
        key.automaticName = nil
        key.vpnGateMetrics = nil
        if !withinSubscriptions { key.subscriptionID = "" }
        key.host = ServerAddress(node).host
        return key
    }

    public static func coalesce(
        _ nodes: [HarborProxyNode], withinSubscriptions: Bool = false,
        priority: (HarborProxyNode) -> Int = { _ in 0 }
    ) -> Result {
        var representatives: [HarborProxyNode] = []
        var indices: [HarborProxyNode: Int] = [:]
        for node in nodes {
            let key = endpoint(node, withinSubscriptions: withinSubscriptions)
            if let index = indices[key] {
                let previous = representatives[index]
                if priority(node) > priority(previous) {
                    var chosen = node
                    chosen.customName = node.customName ?? previous.customName
                    representatives[index] = chosen
                } else if previous.customName == nil {
                    representatives[index].customName = node.customName
                }
            } else {
                indices[key] = representatives.count
                representatives.append(node)
            }
        }
        var replacements: [String: String] = [:]
        if representatives.count < nodes.count {
            for node in nodes {
                let key = endpoint(node, withinSubscriptions: withinSubscriptions)
                guard let index = indices[key] else { continue }
                let keptID = representatives[index].id
                if node.id != keptID { replacements[node.id] = keptID }
            }
        }
        return Result(nodes: representatives, replacementIDs: replacements)
    }

    public static func newNodes(_ incoming: [HarborProxyNode],
                                excluding existing: [HarborProxyNode]) -> [HarborProxyNode] {
        var seen = Set(existing.map { endpoint($0) })
        return incoming.filter { seen.insert(endpoint($0)).inserted }
    }
}

/// User-assigned node names stay separate from provider remarks, so a
/// subscription refresh can update connection data without erasing the alias.
public enum HarborProxyNodeNaming {
    public static let maximumLength = 80

    private struct Endpoint: Hashable {
        var protocolName: String
        var host: String
        var port: Int
        var credential: String
        var encryption: String
        var network: String
        var security: String
        var sni: String
        var headerHost: String
        var path: String
        var fingerprint: String
        var publicKey: String
        var shortID: String
        var flow: String
        var alterID: Int

        init(_ node: HarborProxyNode) {
            protocolName = node.protocolName; host = node.host; port = node.port
            credential = node.credential; encryption = node.encryption
            network = node.network; security = node.security; sni = node.sni
            headerHost = node.headerHost; path = node.path
            fingerprint = node.fingerprint; publicKey = node.publicKey
            shortID = node.shortID; flow = node.flow; alterID = node.alterID
        }
    }

    public static func customName(_ rawValue: String, sourceName: String) throws -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw HarborProxyError.invalid("节点名称不能为空") }
        guard value.count <= maximumLength else {
            throw HarborProxyError.invalid("节点名称最多 \(maximumLength) 个字符")
        }
        return value == sourceName ? nil : value
    }

    public static func preservingCustomNames(
        from current: [HarborProxyNode],
        in replacements: [HarborProxyNode]
    ) -> [HarborProxyNode] {
        let aliases = current.reduce(into: [Endpoint: String]()) { result, node in
            if let customName = node.customName { result[Endpoint(node)] = customName }
        }
        return replacements.map { replacement in
            var node = replacement
            node.customName = aliases[Endpoint(replacement)]
            return node
        }
    }
}

public struct HarborProxySubscription: Codable, Identifiable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var url: String
    public var usage: HarborProxySubscriptionUsage?
    public init(id: String = UUID().uuidString, name: String, url: String) {
        self.id = id; self.name = name; self.url = url
    }

    /// Editing changes only metadata. The stable subscription ID is used by
    /// imported nodes, custom names, favorites, and the active connection.
    public func updated(name rawName: String, url rawURL: String) throws -> Self {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else {
            throw HarborProxyError.invalid("订阅名称不能为空，且不能超过 80 个字符")
        }
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: url),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              !url.contains(where: \.isWhitespace) else {
            throw HarborProxyError.invalid("请输入有效的 HTTPS 订阅地址")
        }
        var result = self
        result.name = name
        result.url = url
        return result
    }
}

public struct HarborProxySubscriptionUsage: Codable, Sendable, Hashable {
    public let uploadedBytes: Int64?
    public let downloadedBytes: Int64?
    public let totalBytes: Int64?
    public let expiresAt: Date?

    public var remainingBytes: Int64? {
        guard let totalBytes, let uploadedBytes, let downloadedBytes else { return nil }
        return max(0, max(0, totalBytes - uploadedBytes) - downloadedBytes)
    }

    public static func parse(_ header: String?) -> Self? {
        guard let header, header.utf8.count <= 4_096 else { return nil }
        var values: [String: Int64] = [:]
        for field in header.split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let bytes = Int64(pair[1].trimmingCharacters(in: .whitespaces)), bytes >= 0 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            if values[key] == nil { values[key] = bytes }
        }
        let expiry = values["expire"].flatMap { seconds in
            (1...253_402_300_799).contains(seconds) ? Date(timeIntervalSince1970: Double(seconds)) : nil
        }
        let usage = Self(uploadedBytes: values["upload"], downloadedBytes: values["download"],
                         totalBytes: values["total"].flatMap { $0 > 0 ? $0 : nil },
                         expiresAt: expiry)
        guard usage.uploadedBytes != nil || usage.downloadedBytes != nil || usage.totalBytes != nil || expiry != nil else { return nil }
        return usage
    }
}

/// Public, third-party feeds. Their labels describe the publisher's pool,
/// not a guarantee about a node's current exit IP or reputation.
public enum HarborProxyCommunitySource: String, CaseIterable, Sendable {
    case residential
    case vpnGate

    /// The old one-node residential feed is recognized for existing users,
    /// but is no longer offered as a built-in source.
    public static let offered: [Self] = [.vpnGate]

    public var name: String {
        switch self {
        case .residential: "免费住宅候选"
        case .vpnGate: "VPN Gate 志愿节点"
        }
    }

    public var url: String {
        switch self {
        case .residential: "https://cdn.jsdelivr.net/gh/hezhanleiok/freesub@main/output/residential.txt"
        case .vpnGate: HarborVPNGate.feedURL
        }
    }

    public var fallbackURL: String {
        switch self {
        case .residential: "https://raw.githubusercontent.com/hezhanleiok/freesub/main/output/residential.txt"
        case .vpnGate: HarborVPNGate.feedURL
        }
    }

    public var apiURL: String {
        switch self {
        case .residential: "https://api.github.com/repos/hezhanleiok/freesub/contents/output/residential.txt?ref=main"
        case .vpnGate: HarborVPNGate.feedURL
        }
    }

    public static func decodedAPIContents(_ data: Data) -> String? {
        struct Response: Decodable {
            let content: String
            let encoding: String
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              response.encoding == "base64",
              let decoded = Data(base64Encoded: response.content.filter { !$0.isWhitespace }) else {
            return nil
        }
        return String(data: decoded, encoding: .utf8)
    }

    public static func matching(_ url: String) -> Self? {
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return allCases.first { value == $0.url || value == $0.fallbackURL }
    }
}

/// Network metadata belongs to one explicitly observed IP, never to a
/// subscription label. Multiple independent observations are conservative:
/// provider disagreement is unknown, and a single source is only a hint.
public struct HarborProxyNetworkEvidence: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case residential, cellular, hosting, other, unknown
    }
    public enum Confidence: String, Codable, Sendable {
        case unknown, singleSource, corroborated, conflicting
    }
    public struct Observation: Sendable {
        public let source: String
        public let kind: Kind?
        public let isp: String?
        public let countryCode: String?
        public init(source: String, kind: Kind?, isp: String?, countryCode: String?) {
            self.source = source
            self.kind = kind
            self.isp = isp
            self.countryCode = countryCode
        }
    }

    public let kind: Kind
    public let isp: String?
    public let checkedAt: Date
    // Optional fields preserve existing encrypted v0.1.38 state.
    public let sources: [String]?
    public let confidence: Confidence?
    public let countryCode: String?
    public let observedIP: String?
    public let networkEpoch: UInt64?
    public let probeRouteID: String?

    public init(kind: Kind, isp: String?, checkedAt: Date = .now,
                sources: [String]? = nil, confidence: Confidence? = nil,
                countryCode: String? = nil, observedIP: String? = nil,
                networkEpoch: UInt64? = nil, probeRouteID: String? = nil) {
        self.kind = kind
        self.isp = isp
        self.checkedAt = checkedAt
        self.sources = sources
        self.confidence = confidence
        self.countryCode = countryCode
        self.observedIP = observedIP
        self.networkEpoch = networkEpoch
        self.probeRouteID = probeRouteID
    }

    public func isFresh(now: Date = .now) -> Bool {
        let lifetime: TimeInterval = kind == .unknown || confidence == .conflicting ? 10 * 60 : 24 * 60 * 60
        return (0..<lifetime).contains(now.timeIntervalSince(checkedAt))
    }

    public static func combine(ip: String, observations: [Observation],
                               networkEpoch: UInt64? = nil, probeRouteID: String? = nil) -> Self {
        var seen = Set<String>()
        let unique = observations.filter { seen.insert($0.source).inserted }
        let known = unique.compactMap(\.kind).filter { $0 != .unknown && $0 != .other }
        let kinds = Set(known)
        let countries = Set(unique.compactMap { $0.countryCode?.uppercased() }.filter {
            $0.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) } && $0 != "ZZ"
        })
        let confidence: Confidence
        let kind: Kind
        if kinds.count > 1 || countries.count > 1 {
            kind = .unknown
            confidence = .conflicting
        } else if let detected = known.first {
            kind = detected
            confidence = known.count > 1 ? .corroborated : .singleSource
        } else {
            kind = .unknown
            confidence = .unknown
        }
        return Self(kind: kind, isp: unique.compactMap(\.isp).first.map { String($0.prefix(80)) },
                    sources: unique.map(\.source), confidence: confidence,
                    countryCode: countries.count == 1 ? countries.first : nil,
                    observedIP: ip, networkEpoch: networkEpoch, probeRouteID: probeRouteID)
    }

    public static func classify(userType: String?, connectionType: String?,
                                isAnycast: Bool?) -> Kind {
        if isAnycast == true { return .hosting }
        switch userType?.lowercased() {
        case "hosting": return .hosting
        case "residential":
            return connectionType?.lowercased() == "cable/dsl" ? .residential : .other
        case "cellular": return .cellular
        default: return .other
        }
    }
}

/// Replace one subscription's profiles without changing unrelated groups or
/// breaking identifiers for unchanged endpoints (favorites and aliases).
/// An in-use endpoint removed by the provider is retained as an ungrouped
/// selected node until the user explicitly switches away from it.
public enum HarborProxySubscriptionReconciler {
    public struct Result: Sendable {
        public let nodes: [HarborProxyNode]
        public let selectedID: String?
        public let retainedActiveNode: Bool
        public let replacementIDs: [String: String]
        public let rotatedFavoriteIDs: [String: String]
    }

    public static func replace(
        current: [HarborProxyNode],
        incoming: [HarborProxyNode],
        subscriptionID: String,
        selectedID: String?,
        keepActiveConnection: Bool,
        preferredNodeIDs: Set<String> = [],
        protectedNodeIDs: Set<String> = []
    ) -> Result {
        let previous = current.filter { $0.subscriptionID == subscriptionID }
        let coalesced = HarborProxyNodeDeduplication.coalesce(previous) { node in
            if node.id == selectedID { return 4 }
            if preferredNodeIDs.contains(node.id) { return 2 }
            return node.customName == nil ? 0 : 1
        }
        let previousByEndpoint = Dictionary(uniqueKeysWithValues: coalesced.nodes.map {
            (HarborProxyNodeDeduplication.endpoint($0), $0)
        })
        let retainedIDs = protectedNodeIDs.union(keepActiveConnection ? Set([selectedID].compactMap { $0 }) : [])
        let candidates = HarborProxyNodeDeduplication.coalesce(incoming).nodes.map { item in
            var node = item
            node.subscriptionID = subscriptionID
            return node
        }
        func rotationKey(_ node: HarborProxyNode) -> HarborProxyNode {
            var key = HarborProxyNodeDeduplication.endpoint(node)
            key.credential = ""
            return key
        }
        let previousByRotation = Dictionary(grouping: coalesced.nodes.filter { $0.protocolName != "openvpn" }, by: rotationKey)
        let incomingByRotation = Dictionary(grouping: candidates, by: rotationKey)
        var rotatedFavoriteIDs: [String: String] = [:]
        var usedIDs = Set(current.filter { $0.subscriptionID != subscriptionID }.map(\.id))
        let oldIDs = Set(previous.map(\.id))
        var refreshed: [HarborProxyNode] = []
        for supplied in candidates {
            var node = supplied
            node.subscriptionID = subscriptionID
            let key = HarborProxyNodeDeduplication.endpoint(node)
            if let existing = previousByEndpoint[key] {
                node.id = existing.id
                node.host = existing.host
                node.customName = existing.customName ?? node.customName
                node.automaticName = existing.automaticName
            } else if let previous = previousByRotation[rotationKey(node)], previous.count == 1,
                      incomingByRotation[rotationKey(node)]?.count == 1, let existing = previous.first {
                node.customName = existing.customName ?? node.customName
                node.automaticName = existing.automaticName
                if !retainedIDs.contains(existing.id) {
                    node.id = existing.id
                } else if oldIDs.contains(node.id) || retainedIDs.contains(node.id) {
                    node.id = UUID().uuidString
                }
                while !usedIDs.insert(node.id).inserted { node.id = UUID().uuidString }
                if node.id != existing.id { rotatedFavoriteIDs[existing.id] = node.id }
                refreshed.append(node)
                continue
            } else if oldIDs.contains(node.id) || retainedIDs.contains(node.id) {
                node.id = UUID().uuidString
            }
            while !usedIDs.insert(node.id).inserted { node.id = UUID().uuidString }
            refreshed.append(node)
        }

        // A provider may reorder every item on each refresh. Keep the first
        // measured order for profiles whose complete connection identity did
        // not change, then append genuinely new profiles in provider order.
        let refreshedByID = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0) })
        let stableIDs = coalesced.nodes.compactMap { refreshedByID[$0.id]?.id }
        let stableIDSet = Set(stableIDs)
        refreshed = stableIDs.compactMap { refreshedByID[$0] }
            + refreshed.filter { !stableIDSet.contains($0.id) }

        var other = current.filter { $0.subscriptionID != subscriptionID }
        var chosen = selectedID
        var retainedActive = false
        if let selectedID,
           let obsolete = previous.first(where: { $0.id == selectedID }),
           !refreshed.contains(where: { $0.id == selectedID }) {
            if keepActiveConnection {
                var active = obsolete
                active.subscriptionID = ""
                other.append(active)
                retainedActive = true
            } else {
                chosen = refreshed.first?.id ?? other.first?.id
            }
        }
        for protectedID in protectedNodeIDs where protectedID != selectedID {
            guard let old = previous.first(where: { $0.id == protectedID }),
                  !refreshed.contains(where: { $0.id == protectedID }) else { continue }
            var active = old
            active.subscriptionID = ""
            other.append(active)
        }
        let keptIDs = Set(refreshed.map(\.id))
        return Result(nodes: other + refreshed, selectedID: chosen,
                      retainedActiveNode: retainedActive,
                      replacementIDs: coalesced.replacementIDs.filter { keptIDs.contains($0.value) },
                      rotatedFavoriteIDs: rotatedFavoriteIDs)
    }
}

public struct HarborV2rayNImport: Sendable {
    public var nodes: [HarborProxyNode]
    public var subscriptions: [HarborProxySubscription]
    public var selectedID: String?
    public var unsupportedCount: Int
}

public enum HarborProxyError: LocalizedError {
    case invalid(String)
    public var errorDescription: String? {
        if case let .invalid(message) = self { return message }
        return "无效代理配置"
    }
}

public enum HarborProxyLinks {
    public static let maximumNodes = 2_000

    public static func parse(_ text: String) -> [HarborProxyNode] {
        parseReport(text).nodes
    }

    public static func parseReport(_ text: String) -> (nodes: [HarborProxyNode], rejected: Int) {
        let report = detailedReport(text)
        return (report.nodes, report.rejected)
    }

    public struct ImportReport: Sendable {
        public let nodes: [HarborProxyNode]
        public let rejected: Int
        public let issues: [String]
        public var issueSummary: String { issues.joined(separator: "；") }
    }

    /// Never include share URLs, credentials or raw configuration in errors.
    /// Remote subscriptions use the default strict TLS policy.
    public static func detailedReport(_ text: String, allowInsecureHysteria2: Bool = false) -> ImportReport {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        let compact = trimmed.filter { !$0.isWhitespace }
        let decoded = !trimmed.contains("://") && !trimmed.contains("[Interface]")
            ? base64(compact).flatMap { String(data: $0, encoding: .utf8) } : nil
        let body = (decoded ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if body.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == "[Interface]" }) {
            do {
                let node = try HarborWARPWireGuardProfile(importing: body).ordinaryNode()
                return ImportReport(nodes: [node], rejected: 0, issues: [])
            } catch {
                return ImportReport(nodes: [], rejected: 1, issues: [error.localizedDescription])
            }
        }
        if let catalog = HarborMihomoImport.clashCatalog(body, limit: maximumNodes,
                                                        allowInsecureHysteria2: allowInsecureHysteria2) {
            return ImportReport(nodes: catalog.nodes, rejected: catalog.rejected,
                                issues: catalog.rejected > 0 ? ["Clash 配置包含无效、不受支持或未授权的出站参数"] : [])
        }
        let lines = body.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        var nodes: [HarborProxyNode] = []
        var rejected = 0
        var issues: [String] = []
        for line in lines {
            if nodes.count < maximumNodes, let node = parseLine(line, allowInsecureHysteria2: allowInsecureHysteria2) {
                nodes.append(node)
            } else {
                rejected += 1
                if issues.count < 5 {
                    let url = URLComponents(string: line)
                    let scheme = url?.scheme?.lowercased() ?? ""
                    if ["hy2", "hysteria2"].contains(scheme), !allowInsecureHysteria2,
                       url?.queryItems?.contains(where: { $0.name == "insecure" && ["1", "true"].contains($0.value?.lowercased() ?? "") }) == true {
                        issues.append("Hysteria2 请求跳过 TLS 证书校验，请在手动导入时明确确认风险")
                    } else if nodes.count >= maximumNodes {
                        issues.append("节点数量超出导入上限")
                    } else {
                        let known = ["vmess", "vless", "trojan", "ss", "hysteria2", "hy2", "tuic", "http", "https", "socks", "socks5"]
                        issues.append((known.contains(scheme) ? scheme.uppercased() : "节点") + " 格式无效或包含不支持的参数")
                    }
                }
            }
        }
        return ImportReport(nodes: nodes, rejected: rejected, issues: Array(Set(issues)).sorted())
    }

    private static func parseLine(_ input: String, allowInsecureHysteria2: Bool = false) -> HarborProxyNode? {
        guard input.utf8.count <= 16_384 else { return nil }
        return {
            if input.hasPrefix("ss://") {
                // SIP002: base64(method:password)@host:port or base64(all).
                let details = String(input.dropFirst(5))
                let hash = details.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                let name = hash.count > 1 ? String(hash[1]).removingPercentEncoding ?? "" : ""
                let parts = hash[0].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
                guard let authorityPart = parts.first, !authorityPart.isEmpty else { return nil }
                let authority = String(authorityPart)
                let expanded: String
                if let separator = authority.firstIndex(of: "@") {
                    let auth = String(authority[..<separator])
                    guard let decodedAuth = auth.removingPercentEncoding else { return nil }
                    let identity = decodedAuth.contains(":") ? decodedAuth
                        : (base64(decodedAuth).flatMap { String(data: $0, encoding: .utf8) } ?? decodedAuth)
                    expanded = identity + String(authority[separator...])
                } else {
                    expanded = base64(authority).flatMap { String(data: $0, encoding: .utf8) } ?? authority
                }
                guard let separator = expanded.lastIndex(of: "@") else { return nil }
                let secretPart = String(expanded[..<separator])
                let endpoint = String(expanded[expanded.index(after: separator)...])
                guard let colon = secretPart.firstIndex(of: ":"),
                      let destination = URLComponents(string: "ss://" + endpoint),
                      let host = destination.host, !host.isEmpty,
                      let port = destination.port, (1...65535).contains(port) else { return nil }
                let method = String(secretPart[..<colon])
                let password = String(secretPart[secretPart.index(after: colon)...])
                guard !method.isEmpty, !password.isEmpty else { return nil }
                let node = HarborProxyNode(name: name.isEmpty ? host : name,
                    protocolName: "shadowsocks", host: host, port: port,
                    credential: password, encryption: method)
                guard parts.count == 2 else { return node }
                return HarborMihomoImport.shadowsocksOptions(node, query: String(parts[1]))
            }
            if input.hasPrefix("vmess://"), let data = base64(String(input.dropFirst(8))),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let host = o["add"] as? String, !host.isEmpty,
               let credential = o["id"] as? String, !credential.isEmpty,
               let port = Int(String(describing: o["port"] ?? "")), (1...65535).contains(port),
               ["", "tcp", "ws", "grpc"].contains(o["net"] as? String ?? "tcp") {
                guard (o["type"] as? String).map({ $0.isEmpty || $0 == "none" }) ?? true,
                      (o["tls"] as? String).map({ $0.isEmpty || $0 == "none" || $0 == "tls" }) ?? true else { return nil }
                let node = HarborProxyNode(name: o["ps"] as? String ?? host, protocolName: "vmess",
                    host: host, port: port, credential: credential,
                    encryption: o["scy"] as? String ?? "auto", network: o["net"] as? String ?? "tcp",
                    security: (o["tls"] as? String == "tls") ? "tls" : "none",
                    sni: o["sni"] as? String ?? "", headerHost: o["host"] as? String ?? "",
                    path: o["path"] as? String ?? "", fingerprint: o["fp"] as? String ?? "",
                    alterID: Int(String(describing: o["aid"] ?? 0)) ?? 0)
                return HarborMihomoImport.vmessOptions(node, source: o)
            }
            guard let url = URLComponents(string: input),
                  let proto = url.scheme?.lowercased(), let host = url.host, !host.isEmpty,
                  let query = HarborMihomoImport.queryItems(url.queryItems ?? []) else { return nil }
            if proto != "vless" && proto != "trojan" {
                return HarborMihomoImport.shareLink(url, scheme: proto, host: host, query: query, allowInsecureHysteria2: allowInsecureHysteria2)
            }
            guard let port = url.port, (1...65535).contains(port), url.password == nil,
                  let auth = url.user, !auth.isEmpty else { return nil }
            let node = HarborProxyNode(name: url.fragment ?? host,
                protocolName: proto, host: host, port: port, credential: auth,
                encryption: query["encryption"] ?? "none", network: query["type"] ?? "tcp",
                security: query["security"] ?? (proto == "trojan" ? "tls" : "none"),
                sni: query["sni"] ?? "", headerHost: query["host"] ?? "",
                path: query["path"] ?? query["serviceName"] ?? "", fingerprint: query["fp"] ?? "",
                publicKey: query["pbk"] ?? "", shortID: query["sid"] ?? "", flow: query["flow"] ?? "")
            return HarborMihomoImport.v2rayOptions(node, query: query)
        }()
    }

    private static func base64(_ value: String) -> Data? {
        let adjusted = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: adjusted + String(repeating: "=", count: (4 - adjusted.count % 4) % 4))
    }
}

/// Uses SQLite READONLY: v2rayN's files, process and system network settings are never modified.
public enum HarborV2rayNReader {
    public static func read(at root: URL) throws -> HarborV2rayNImport {
        let configuration = root.appendingPathComponent("guiConfigs/guiNConfig.json")
        let database = root.appendingPathComponent("guiConfigs/guiNDB.db")
        let jsonHandle = try FileHandle(forReadingFrom: configuration)
        defer { try? jsonHandle.close() }
        let maximumConfigBytes = 4 * 1_024 * 1_024
        guard let json = try jsonHandle.read(upToCount: maximumConfigBytes + 1), json.count <= maximumConfigBytes else {
            throw HarborProxyError.invalid("v2rayN 配置文件过大或为空")
        }
        let preferences = try JSONSerialization.jsonObject(with: json) as? [String: Any] ?? [:]
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(database.path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let opened { sqlite3_close(opened) } }
        guard code == SQLITE_OK, let db = opened else {
            throw HarborProxyError.invalid("无法以只读方式打开 v2rayN 数据库")
        }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 64 * 1_024)
        var totalBytes = 0
        func rows(_ query: String, columns: [String], limit: Int) throws -> [[String: String]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                throw HarborProxyError.invalid("v2rayN 数据库结构不兼容")
            }
            defer { sqlite3_finalize(statement) }
            var result: [[String: String]] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW else { throw HarborProxyError.invalid("无法读取完整的 v2rayN 记录") }
                guard result.count < limit else { throw HarborProxyError.invalid("v2rayN 记录数量超出导入限制") }
                var entry: [String: String] = [:]
                for (i, field) in columns.enumerated() {
                    if let pointer = sqlite3_column_text(statement, Int32(i)) {
                        let bytes = Int(sqlite3_column_bytes(statement, Int32(i)))
                        totalBytes += bytes
                        guard totalBytes <= 8 * 1_024 * 1_024 else {
                            throw HarborProxyError.invalid("v2rayN 记录内容超出导入大小限制")
                        }
                        entry[field] = String(decoding: UnsafeBufferPointer(start: pointer, count: bytes), as: UTF8.self)
                    }
                }
                result.append(entry)
            }
        }
        let fields = ["IndexId","ConfigType","Address","Port","Id","AlterId","Security","Network",
                      "Remarks","RequestHost","Path","StreamSecurity","Subid","Flow","Sni",
                      "Fingerprint","PublicKey","ShortId"]
        let originals = try rows("SELECT \(fields.joined(separator: ",")) FROM ProfileItem", columns: fields, limit: 12_000)
        var unsupported = 0
        let nodes = originals.compactMap { item -> HarborProxyNode? in
            // v2rayN's ConfigType 5 is VLESS. Explicitly skip unknown formats.
            guard item["ConfigType"] == "5", let host = item["Address"], !host.isEmpty,
                  let credential = item["Id"], !credential.isEmpty,
                  let port = Int(item["Port"] ?? ""), (1...65535).contains(port) else {
                unsupported += 1
                return nil
            }
            return HarborProxyNode(
                id: item["IndexId"] ?? UUID().uuidString,
                name: item["Remarks"] ?? host, protocolName: "vless", host: host, port: port,
                credential: credential, encryption: item["Security"] ?? "none",
                network: item["Network"] ?? "tcp", security: item["StreamSecurity"] ?? "none",
                sni: item["Sni"] ?? "", headerHost: item["RequestHost"] ?? "",
                path: item["Path"] ?? "", fingerprint: item["Fingerprint"] ?? "",
                publicKey: item["PublicKey"] ?? "", shortID: item["ShortId"] ?? "",
                flow: item["Flow"] ?? "", alterID: Int(item["AlterId"] ?? "") ?? 0,
                subscriptionID: item["Subid"] ?? "")
        }
        let subscriptionFields = ["Id","Remarks","Url"]
        let subscriptions = try rows("SELECT Id, Remarks, Url FROM SubItem", columns: subscriptionFields, limit: 200)
            .compactMap { item -> HarborProxySubscription? in
                guard let url = item["Url"], url.hasPrefix("https://") else { return nil }
                return HarborProxySubscription(id: item["Id"] ?? UUID().uuidString,
                    name: item["Remarks"] ?? "订阅", url: url)
            }
        return HarborV2rayNImport(nodes: nodes, subscriptions: subscriptions,
            selectedID: preferences["IndexId"] as? String, unsupportedCount: unsupported)
    }
}

/// Domains routed through the selected proxy before any GeoIP/GeoSite direct rules.
/// A domain entry covers the apex hostname and all its subdomains.
public enum HarborProxyDomainRules {
    public static let defaults = ["gitee.com", "gitee.io"]
    public static let localNetworks = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16",
        "100.64.0.0/10", "::1/128", "fc00::/7", "fe80::/10"
    ]

    public static func localHostAliases(in hostsFile: String, forced: [String] = []) -> [String] {
        localHostAddresses(in: hostsFile, forced: forced).keys.sorted()
    }

    public static func localHostAddresses(in hostsFile: String, forced: [String] = [],
                                          includePublicAddresses: Bool = false) -> [String: [String]] {
        var result: [String: [String]] = [:]
        let forced = forced.map { $0.lowercased() }
        for line in hostsFile.split(whereSeparator: \.isNewline) {
            let fields = line.prefix(while: { $0 != "#" }).split(whereSeparator: \.isWhitespace)
            guard let raw = fields.first, let ip = HarborIPAddress.normalizedLiteral(String(raw)),
                  includePublicAddresses || HarborIPAddress.isLocal(ip) else { continue }
            for field in fields.dropFirst() {
                let host = field.lowercased()
                guard !host.isEmpty, host.utf8.count < 254, HarborIPAddress.normalizedLiteral(host) == nil,
                      host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }),
                      !forced.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
                      result[host] != nil || result.count < 256 else { continue }
                let addresses = result[host] ?? []
                if addresses.count < 8, !addresses.contains(ip) { result[host, default: []].append(ip) }
            }
        }
        return result
    }

    public static func normalized(_ domains: [String]) throws -> [String] {
        guard domains.count <= 256 else { throw HarborProxyError.invalid("站点域名最多支持 256 项") }
        var seen = Set<String>()
        var result: [String] = []
        for value in domains {
            var domain = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if domain.hasPrefix("*.") { domain.removeFirst(2) }
            guard !domain.isEmpty, domain.utf8.count <= 253 else {
                throw HarborProxyError.invalid("站点域名不能为空，且不得超过 253 字节")
            }
            let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
            guard labels.count >= 2, labels.allSatisfy({ label in
                !label.isEmpty && label.utf8.count <= 63
                    && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { byte in
                        (97...122).contains(byte) || (48...57).contains(byte) || byte == 45
                    }
            }) else {
                throw HarborProxyError.invalid("无效域名：\(value)。每行填写域名，例如 gitee.com")
            }
            if seen.insert(domain).inserted { result.append(domain) }
        }
        return result
    }
}

/// Keep an intentional stop/switch distinct from an unexpected engine exit.
public enum HarborProxyLivenessPolicy {
    public static func shouldHandleUnexpectedExit(
        running: Bool, intentionallyStopping: Bool,
        processMatches: Bool, coreAlive: Bool
    ) -> Bool {
        running && !intentionallyStopping && processMatches && !coreAlive
    }
}
