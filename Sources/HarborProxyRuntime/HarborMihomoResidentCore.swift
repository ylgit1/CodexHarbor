import CodexHarborCore
import CryptoKit
import Darwin
import Foundation

/// One resident Mihomo process, with fixed listeners and a credential-free
/// recovery journal. Runtime config files are private (0600) and removed on
/// explicit stop. The encrypted user catalog remains the source of truth.
@MainActor
package final class HarborMihomoResidentCore {
    package enum RecoveryFailure: Error { case restartLimit }
    package enum DelayFailure: String, Error {
        case busy = "PROBE_CAPACITY"
        case configurationChanged = "PROBE_CONFIGURATION_CHANGED"
        case unavailable = "PROBE_CONTROLLER_UNAVAILABLE"
        case targetFailed = "PROBE_TARGET_FAILED"
        case unexpectedStatus = "PROBE_UNEXPECTED_STATUS"
    }
    package struct Snapshot: Equatable, Sendable {
        package let pid: Int32
        package let httpPort: Int
        package let selectedID: String?
        package let selectedEndpointSignature: String?
        package let catalogRevision: Data
        package let routingPolicy: HarborMihomoResidentPolicy?
        package let auxiliaryRouteID: String?
        package let automaticCandidateCount: Int?
        package let automaticNodeID: String?
        package let requestedAutomaticIDs: [String]?
    }

    private struct Catalog: Codable {
        let ids: [String]
        let digest: Data
        let signatures: [String: String]?
        // Missing in existing resident runs that predate the automatic group.
        let automaticIDs: [String]?
        let requestedAutomaticIDs: [String]?
    }

    private struct Auxiliary: Codable {
        let id: String
        let signature: String
        let port: Int
        let configurationDigest: Data
        var identity: HarborProcessIdentity?
        var restarts: [Date] = []
        var relayRouteID: String?
        var slot: UUID?
    }

    private struct AuxiliaryChain: Codable {
        var primary: Auxiliary?
        var underlay: Auxiliary?
        var switchedAt: Date?
    }

    private struct PendingRouting: Codable {
        let digest: Data
        let policy: HarborMihomoResidentPolicy
    }

    private struct Journal: Codable {
        var version = 1
        let directoryID: UUID
        let httpPort: Int
        let controllerPort: Int
        var configurationDigest: Data
        var pendingRouting: PendingRouting?
        var catalog: Catalog
        var pendingCatalog: Catalog?
        var identity: HarborProcessIdentity?
        var selectedID: String?
        var stopping = false
        var restarts: [Date] = []
        var routingPolicy: HarborMihomoResidentPolicy?
        var auxiliary: Auxiliary?
        var underlay: Auxiliary?
        var previousAuxiliary: AuxiliaryChain?
        var resumeAtLogin: Bool?
        var bootSession: String?
        var coordinatedAutomaticProbes: Bool?
    }

    private let executable: URL
    private let legacyXrayExecutable: URL
    private let root: URL
    private let beforeAuxiliaryLaunch: ((String) throws -> Void)?
    private let probeBudget: HarborProxySharedProbeBudget
    private let journalURL: URL
    private var journal: Journal?
    private var process: Process?
    private var auxiliaryProcesses: [Int: Process] = [:]
    private var auxiliaryDiagnostics: [Int: HarborAuxiliaryLogCapture] = [:]
    private var controller: HarborMihomoController?
    private var selections: HarborMihomoSelectionQueue?
    private var mutating = false
    private var activeSelections = 0
    private var activeDelays = 0
    private var selectionGeneration: UInt64 = 0
    private var automaticNodeID: String?
    private var automaticProbeTask: Task<Void, Never>?
    private var automaticProbeNames: [String] = []
    private var automaticProbeCursor = 0
    private var automaticProbeDue = ContinuousClock.now
    private let fm = FileManager.default
    private static let currentBootSession: String? = {
        var bytes = [UInt8](repeating: 0, count: 128)
        var count = bytes.count
        let result = bytes.withUnsafeMutableBytes {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &count, nil, 0)
        }
        guard result == 0, count <= bytes.count, let end = bytes.firstIndex(of: 0),
              let value = String(bytes: bytes.prefix(end), encoding: .utf8),
              UUID(uuidString: value) != nil else { return nil }
        return value
    }()

    package init(executable: URL, root: URL, legacyXrayExecutable: URL? = nil,
                 upgradeStaging: Bool = false,
                 beforeAuxiliaryLaunch: ((String) throws -> Void)? = nil) {
        self.executable = executable
        self.root = root
        journalURL = root.appendingPathComponent(upgradeStaging ? "mihomo-upgrade-runtime.json" : "mihomo-resident.json")
        self.legacyXrayExecutable = legacyXrayExecutable ?? root.appendingPathComponent("xray")
        self.beforeAuxiliaryLaunch = beforeAuxiliaryLaunch
        probeBudget = HarborProxySharedProbeBudget(root: root)
    }

    package var hasState: Bool { journal != nil || fm.fileExists(atPath: journalURL.path) }
    package var intendedPort: Int? { journal?.httpPort }
    package var operationInProgress: Bool { mutating || activeSelections != 0 }
    package var resumesAtLogin: Bool { journal?.resumeAtLogin == true }
    package var loginResumeSuppressed: Bool {
        guard journal?.resumeAtLogin == false, let saved = journal?.bootSession,
              let current = Self.currentBootSession else { return false }
        return saved != current
    }

    package func setResumeAtLogin(_ enabled: Bool) throws {
        guard !operationInProgress, var record = journal, !record.stopping else {
            throw invalid("常驻代理正在执行其他操作")
        }
        record.resumeAtLogin = enabled
        record.bootSession = Self.currentBootSession
        try save(record)
    }

    package var snapshot: Snapshot? {
        guard let journal, !journal.stopping, let identity = journal.identity,
              isLive(identity), controller != nil, selections != nil,
              HarborLoopbackTCP.isListening(journal.httpPort),
              HarborLoopbackTCP.isListening(journal.httpPort + 1) else { return nil }
        return .init(pid: identity.pid, httpPort: journal.httpPort, selectedID: journal.selectedID,
                     selectedEndpointSignature: journal.selectedID.flatMap { journal.catalog.signatures?[$0] },
                     catalogRevision: journal.catalog.digest, routingPolicy: journal.routingPolicy,
                     auxiliaryRouteID: journal.auxiliary.flatMap { $0.id == journal.selectedID ? $0.relayRouteID : nil },
                     automaticCandidateCount: journal.catalog.automaticIDs?.count,
                     automaticNodeID: journal.selectedID == HarborMihomoCatalog.automaticSelectionID
                        ? automaticNodeID.flatMap { journal.catalog.automaticIDs?.contains($0) == true ? $0 : nil }
                        : nil,
                     requestedAutomaticIDs: journal.catalog.requestedAutomaticIDs)
    }

    private func directory(_ record: Journal) -> URL {
        root.appendingPathComponent("resident-\(record.directoryID.uuidString)", isDirectory: true)
    }

    private func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    private func invalid(_ message: String = "常驻代理运行记录无效") -> HarborProxyError { .invalid(message) }

    private func secureDirectory(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid(),
              (info.st_mode & S_IFMT) == S_IFDIR, (info.st_mode & 0o077) == 0 else {
            throw invalid("代理运行目录权限不安全")
        }
    }

    private func save(_ record: Journal) throws {
        let data = try JSONEncoder().encode(record)
        try HarborProxyPrivateFile.replace(data, at: journalURL)
        journal = record
    }

    private func isLive(_ identity: HarborProcessIdentity) -> Bool {
        guard identity.isCurrent else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let count = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, $0, size)
        }
        // A zombie retains its kernel identity until its parent reaps it,
        // but owns no sockets and cannot execute or be killed again.
        return count == size ? info.pbi_status != UInt32(SZOMB) && identity.isCurrent : identity.isCurrent
    }

    private func portsFree(_ record: Journal) -> Bool {
        [record.httpPort, record.httpPort + 1, record.controllerPort]
            .allSatisfy { !HarborLoopbackTCP.isListening($0) }
    }

    private func expectedProviderNames(_ catalog: Catalog) -> Set<String> {
        if catalog.ids.isEmpty { return ["harbor-provider-empty"] }
        return Set(catalog.ids.map(HarborMihomoCatalog.internalName(forID:)))
    }

    private func expectedAutomaticNames(_ catalog: Catalog) -> Set<String> {
        guard let ids = catalog.automaticIDs else { return [] }
        if ids.isEmpty { return [HarborMihomoCatalog.noAutomaticCandidate] }
        return Set(ids.map { HarborMihomoCatalog.automaticName(forID: $0, signature: catalog.signatures?[$0]) })
    }

    private func readProvider(_ record: Journal) throws -> (Data, Catalog) {
        let data = try HarborProxyPrivateFile.read(directory(record).appendingPathComponent("harbor-nodes.json"),
                                                   limit: 16 * 1024 * 1024)
        let hash = digest(data)
        guard let matched = [record.catalog, record.pendingCatalog].compactMap({ $0 }).first(where: { $0.digest == hash }),
              matched.ids.count <= 10000, Set(matched.ids).count == matched.ids.count,
              (matched.automaticIDs?.count ?? 0) <= HarborMihomoCatalog.automaticCandidateLimit,
              let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = document["proxies"] as? [[String: Any]]
        else { throw invalid("Provider 文件与运行记录不一致") }
        let expected = expectedProviderNames(matched).union(expectedAutomaticNames(matched))
        guard proxies.count == expected.count,
              Set(proxies.compactMap { $0["name"] as? String }) == expected
        else { throw invalid("Provider 文件与运行记录不一致") }
        return (data, matched)
    }

    /// Starts on explicitly supplied loopback ports, never applies macOS
    /// system proxy settings. A launch intent is written before spawning.
    package func start(nodes: [HarborProxyNode], selectedID: String?,
                       httpPort: Int, controllerPort: Int,
                       ruleMode: Bool, forcedDomains: [String],
                       localHostAddresses: [String: [String]] = [:],
                       relayRoute: HarborVPNGateResidentRoute? = nil, resumeAtLogin: Bool? = nil,
                       directDomains: [String]? = nil, directMode: Bool? = nil,
                       requestedAutomaticIDs: [String]? = nil) async throws {
        let automatic = selectedID == HarborMihomoCatalog.automaticSelectionID
        guard !operationInProgress, !hasState, nodes.count <= 10000,
              selectedID == nil || automatic || nodes.contains(where: { $0.id == selectedID }),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw invalid("常驻内核启动条件不满足")
        }
        guard nodes.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 256 &&
            $0.id != HarborMihomoCatalog.automaticSelectionID }) else {
            throw invalid("节点标识无效")
        }
        guard !nodes.contains(where: {
            HarborGatewayConfiguration.conflictsWithLocalListener(host: $0.host, port: $0.port,
                httpPort: httpPort, hosts: localHostAddresses, controllerPort: controllerPort)
        }) else { throw invalid("节点指向 Harbor 的本地代理入口") }
        guard Set(nodes.map(\.id)).count == nodes.count else { throw invalid("节点 ID 重复") }
        let selected = nodes.first(where: { $0.id == selectedID })
        let requiresRelay = selected.map {
            $0.protocolName == "openvpn" ||
                (HarborIndependentWARP.isBuiltIn($0) && !HarborWARPWireGuardProfile.isImportedNode($0))
        } == true
        guard requiresRelay == (relayRoute != nil) else { throw invalid() }
        let plan: HarborVPNGateAuxiliaryConfiguration.Plan?
        if let selected, (try? HarborMihomoCatalog.outbound(for: selected)) == nil {
            plan = try auxiliaryPlan(selected, httpPort: httpPort, controllerPort: controllerPort, relayRoute: relayRoute)
        } else {
            plan = nil
        }
        let proxies = try nodes.map { node in
            if node.id == selectedID, let plan { return plan.outbound }
            return try HarborMihomoCatalog.outbound(for: node)
        }
        let (provider, catalog) = try renderProvider(proxies, ids: nodes.map(\.id),
            signatures: Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.endpointSignature) }),
            auxiliaryID: plan == nil ? nil : selectedID, requestedAutomaticIDs: requestedAutomaticIDs)
        guard !automatic || catalog.automaticIDs?.isEmpty == false else {
            throw invalid("当前没有可参与自动选点的节点")
        }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        let config = try HarborMihomoCatalog.configuration(httpPort: httpPort,
            controllerPort: controllerPort, secret: secret, ruleMode: ruleMode,
            forcedDomains: forcedDomains, localHostAddresses: localHostAddresses,
            directDomains: directDomains ?? [], directMode: directMode == true, automaticEnabled: automatic)
        var record = Journal(directoryID: UUID(), httpPort: httpPort, controllerPort: controllerPort,
            configurationDigest: digest(config), catalog: catalog, selectedID: selectedID,
            routingPolicy: .init(ruleMode: ruleMode, forcedDomains: forcedDomains,
                localHostAddresses: localHostAddresses, directDomains: directDomains, directMode: directMode,
                automaticEnabled: automatic),
            auxiliary: plan.flatMap { plan in
                selected.map { .init(id: $0.id, signature: $0.endpointSignature,
                    port: plan.port, configurationDigest: digest(plan.configuration), relayRouteID: relayRoute?.routeID) }
            },
            resumeAtLogin: resumeAtLogin, bootSession: Self.currentBootSession,
            coordinatedAutomaticProbes: automatic ? true : nil)
        guard portsFree(record) else { throw invalid("常驻内核监听端口已被占用") }
        mutating = true
        defer { mutating = false }
        try secureDirectory(root)
        let run = directory(record)
        try fm.createDirectory(at: run, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try HarborProxyPrivateFile.write(config, to: run.appendingPathComponent("config.json"))
            try HarborProxyPrivateFile.write(provider, to: run.appendingPathComponent("harbor-nodes.json"))
            if ruleMode && directMode != true {
                for (name, source) in [("GeoIP.dat", "geoip.dat"), ("GeoSite.dat", "geosite.dat")] {
                    let asset = root.appendingPathComponent(source)
                    guard fm.fileExists(atPath: asset.path) else { throw invalid("地区分流资源缺失") }
                    try fm.createSymbolicLink(at: run.appendingPathComponent(name), withDestinationURL: asset)
                }
            }
            if let plan { try writeAuxiliaryFiles(plan, record: record) }
            try save(record)
            if plan != nil { try await launchAuxiliary(&record) }
            try await launch(&record, secret: secret)
        } catch {
            if journal != nil {
                // Preserve recovery evidence if a verified process cannot stop.
                try? await stopInternal()
            } else {
                try? fm.removeItem(at: run)
            }
            throw error
        }
    }

    /// Both filtered Providers read one atomic file. Only the opt-in
    /// automatic Provider owns a bounded native health check.
    private func renderProvider(_ input: [[String: Any]], ids: [String],
                                signatures: [String: String], auxiliaryID: String?,
                                modern: Bool = true, requestedAutomaticIDs: [String]? = nil) throws -> (Data, Catalog) {
        if let requestedAutomaticIDs {
            guard requestedAutomaticIDs.count <= HarborMihomoCatalog.automaticCandidateLimit,
                  Set(requestedAutomaticIDs).count == requestedAutomaticIDs.count,
                  requestedAutomaticIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }) else {
                throw invalid("自动组选点范围无效")
            }
        }
        let requested = requestedAutomaticIDs.map(Set.init)
        let names = Dictionary(uniqueKeysWithValues: ids.map {
            (HarborMihomoCatalog.internalName(forID: $0), $0)
        })
        var proxies = input.filter { proxy in
            proxy["name"].flatMap { $0 as? String }.map { names[$0] != nil } == true
        }
        guard proxies.count == ids.count else { throw invalid("Provider 节点不完整") }
        if proxies.isEmpty { proxies = [["name": "harbor-provider-empty", "type": "reject"]] }
        var automaticIDs: [String]? = nil
        if modern {
            let eligible = proxies.lazy.compactMap { proxy -> (String, [String: Any])? in
                guard let name = proxy["name"] as? String, let id = names[name], id != auxiliaryID,
                      requested?.contains(id) != false,
                      let type = proxy["type"] as? String,
                      HarborMihomoCatalog.permitsAutomaticProbes(protocolName: type),
                      !self.isInternalAuxiliaryProxy(proxy) else { return nil }
                var copy = proxy
                copy["name"] = HarborMihomoCatalog.automaticName(forID: id, signature: signatures[id])
                return (id, copy)
            }
            let candidates = Array(eligible.prefix(HarborMihomoCatalog.automaticCandidateLimit))
            automaticIDs = candidates.map(\.0)
            if candidates.isEmpty {
                proxies.append(["name": HarborMihomoCatalog.noAutomaticCandidate, "type": "reject"])
            } else {
                proxies.append(contentsOf: candidates.map(\.1))
            }
        }
        let data = try JSONSerialization.data(withJSONObject: ["proxies": proxies],
            options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 16 * 1024 * 1024 else { throw invalid("Provider 超过安全大小限制") }
        return (data, .init(ids: ids, digest: digest(data), signatures: signatures, automaticIDs: automaticIDs,
                            requestedAutomaticIDs: requestedAutomaticIDs))
    }

    private func isInternalAuxiliaryProxy(_ proxy: [String: Any]) -> Bool {
        guard proxy["type"] as? String == "socks5", let server = proxy["server"] as? String,
              HarborGatewayConfiguration.isLoopback(server), let port = proxy["port"] as? Int,
              (19600...19999).contains(port) else { return false }
        return (proxy["username"] as? String)?.utf8.count == 44 &&
            (proxy["password"] as? String)?.utf8.count == 44
    }

    private func auxiliaryDirectory(_ record: Journal, slot: UUID?) -> URL {
        guard let slot else { return directory(record) }
        return directory(record).appendingPathComponent("auxiliary-\(slot.uuidString)", isDirectory: true)
    }

    private func auxiliaryFile(_ record: Journal, underlay: Bool = false) -> URL {
        let auxiliary = underlay ? record.underlay : record.auxiliary
        return auxiliaryDirectory(record, slot: auxiliary?.slot)
            .appendingPathComponent(underlay ? "xray-underlay.json" : "xray-auxiliary.json")
    }

    private func writeAuxiliaryFiles(_ plan: HarborVPNGateAuxiliaryConfiguration.Plan, record: Journal) throws {
        if let slot = record.auxiliary?.slot {
            let folder = auxiliaryDirectory(record, slot: slot)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try secureDirectory(folder)
        }
        try HarborProxyPrivateFile.replace(plan.configuration, at: auxiliaryFile(record))
    }

    private func auxiliaryPlan(_ node: HarborProxyNode, httpPort: Int, controllerPort: Int,
                               relayRoute: HarborVPNGateResidentRoute? = nil, reservedPorts: [Int] = []) throws
        -> HarborVPNGateAuxiliaryConfiguration.Plan {
        guard let relayRoute else { throw invalid("此节点不能由 Mihomo 直接连接") }
        if case .xray = relayRoute { throw invalid("当前版本仅支持 Mihomo 底层") }
        let protected = Set([httpPort, httpPort + 1, controllerPort] + reservedPorts)
        guard fm.isExecutableFile(atPath: executable.path),
              let port = (19600...19799).shuffled().first(where: {
                  !protected.contains($0) && !HarborLoopbackTCP.isListening($0) &&
                  !(node.port == $0 && HarborGatewayConfiguration.isLoopback(node.host))
              }) else { throw invalid("Mihomo 辅助核心或隔离端口不可用") }
        return try HarborVPNGateAuxiliaryConfiguration.make(node: node, route: relayRoute, port: port,
            protectedPorts: protected)
    }

    private func auxiliaryExecutable(_ aux: Auxiliary) -> URL {
        aux.relayRouteID == nil ? legacyXrayExecutable : executable
    }

    private func auxiliaryArguments(_ record: Journal, _ aux: Auxiliary, underlay: Bool = false) -> [String] {
        aux.relayRouteID == nil ? ["run", "-config", auxiliaryFile(record, underlay: underlay).path] :
            ["-d", auxiliaryDirectory(record, slot: aux.slot).appendingPathComponent("relay-runtime").path,
             "-f", auxiliaryFile(record).path]
    }

    private func auxiliaryAccount(_ document: [String: Any], _ aux: Auxiliary) -> [String: String]? {
        if aux.relayRouteID != nil {
            guard document["allow-lan"] as? Bool == false, document["bind-address"] as? String == "127.0.0.1",
                  document["socks-port"] as? Int == aux.port,
                  document["port"] == nil, document["mixed-port"] == nil, document["external-controller"] == nil,
                  document["tun"] == nil, document["listeners"] == nil,
                  (document["skip-auth-prefixes"] as? [String]) == [],
                  let auth = document["authentication"] as? [String], auth.count == 1,
                  let entry = auth.first, let colon = entry.firstIndex(of: ":"),
                  let proxies = document["proxies"] as? [[String: Any]], (1...2).contains(proxies.count),
                  ["openvpn", "masque"].contains(proxies.first?["type"] as? String ?? ""),
                  proxies.first?["name"] as? String == "selected",
                  (document["rules"] as? [String])?.last == "MATCH,selected"
            else { return nil }
            if proxies.first?["type"] as? String == "masque" {
                guard proxies.count == 1, aux.id == HarborIndependentWARP.nodeID,
                      aux.relayRouteID?.hasPrefix("warp:") == true else { return nil }
            }
            if proxies.count == 2 {
                guard let dialer = proxies[0]["dialer-proxy"] as? String,
                      ["underlay", "warp"].contains(dialer), proxies[1]["name"] as? String == dialer,
                      proxies[1]["dialer-proxy"] == nil else { return nil }
            } else if proxies[0]["dialer-proxy"] != nil { return nil }
            return ["user": String(entry[..<colon]), "pass": String(entry[entry.index(after: colon)...])]
        }
        guard let inbounds = document["inbounds"] as? [[String: Any]], inbounds.count == 1,
              let inbound = inbounds.first, inbound["listen"] as? String == "127.0.0.1",
              inbound["port"] as? Int == aux.port, inbound["protocol"] as? String == "socks",
              let settings = inbound["settings"] as? [String: Any], settings["auth"] as? String == "password",
              let accounts = settings["accounts"] as? [[String: String]], accounts.count == 1,
              let outbounds = document["outbounds"] as? [[String: Any]], outbounds.count == 1,
              ["vless", "vmess", "trojan", "shadowsocks"].contains(outbounds.first?["protocol"] as? String ?? ""),
              outbounds.first?["tag"] as? String == "proxy" else { return nil }
        return accounts.first
    }

    private func validateAuxiliary(_ record: Journal, underlay: Bool = false) throws -> Data {
        guard let aux = underlay ? record.underlay : record.auxiliary,
              (underlay ? (19800...19999) : (19600...19799)).contains(aux.port),
              !underlay || aux.relayRouteID == nil,
              aux.port != record.httpPort, aux.port != record.httpPort + 1, aux.port != record.controllerPort,
              !aux.id.isEmpty, aux.id.utf8.count <= 256, aux.signature.utf8.count == 64,
              let data = try? HarborProxyPrivateFile.read(auxiliaryFile(record, underlay: underlay), limit: 512 * 1024),
              digest(data) == aux.configurationDigest,
              let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let account = auxiliaryAccount(document, aux), account["user"]?.utf8.count == 44,
              account["pass"]?.utf8.count == 44
        else { throw invalid("辅助核心配置与运行记录不一致") }
        try secureDirectory(auxiliaryDirectory(record, slot: aux.slot))
        if !underlay, let route = aux.relayRouteID, route.hasPrefix("xray-underlay:") {
            guard let base = record.underlay,
                  base.slot == aux.slot,
                  route == "xray-underlay:" + base.id + ":" + base.signature,
                  let proxies = document["proxies"] as? [[String: Any]], proxies.count == 2,
                  let proxy = proxies.last, proxy["type"] as? String == "socks5",
                  proxy["server"] as? String == "127.0.0.1", proxy["port"] as? Int == base.port,
                  let baseConfig = try JSONSerialization.jsonObject(with: validateAuxiliary(record, underlay: true)) as? [String: Any],
                  let baseAccount = auxiliaryAccount(baseConfig, base),
                  proxy["username"] as? String == baseAccount["user"],
                  proxy["password"] as? String == baseAccount["pass"] else { throw invalid("底层辅助配置不一致") }
        } else if !underlay, record.underlay != nil { throw invalid("存在未关联底层辅助配置") }
        return data
    }

    private func auxiliaryProviderMatches(_ record: Journal) -> Bool {
        guard let aux = record.auxiliary, record.catalog.signatures?[aux.id] == aux.signature,
              let config = try? validateAuxiliary(record),
              let document = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
              let account = auxiliaryAccount(document, aux),
              let (provider, _) = try? readProvider(record),
              let catalog = try? JSONSerialization.jsonObject(with: provider) as? [String: Any],
              let proxies = catalog["proxies"] as? [[String: Any]],
              let proxy = proxies.first(where: { $0["name"] as? String == HarborMihomoCatalog.internalName(forID: aux.id) })
        else { return false }
        return proxy["type"] as? String == "socks5" && proxy["server"] as? String == "127.0.0.1" &&
            proxy["port"] as? Int == aux.port && proxy["username"] as? String == account["user"] &&
            proxy["password"] as? String == account["pass"]
    }

    private func auxiliaryAlive(_ aux: Auxiliary) -> Bool {
        guard let identity = aux.identity, isLive(identity), identity.matchesExecutable(at: auxiliaryExecutable(aux)) else { return false }
        return HarborLoopbackTCP.isListening(aux.port)
    }

    private func launchAuxiliary(_ record: inout Journal) async throws {
        _ = try validateAuxiliary(record)
        guard var aux = record.auxiliary, !HarborLoopbackTCP.isListening(aux.port),
              aux.identity.map(isLive) != true else { throw invalid("辅助端口被占用") }
        guard record.underlay == nil, let route = aux.relayRouteID, !route.hasPrefix("xray-underlay:") else {
            throw invalid("当前版本仅启动 Mihomo")
        }
        try beforeAuxiliaryLaunch?(aux.id)
        let child = Process()
        child.currentDirectoryURL = auxiliaryDirectory(record, slot: aux.slot)
        if aux.relayRouteID != nil {
            let runtime = auxiliaryDirectory(record, slot: aux.slot).appendingPathComponent("relay-runtime", isDirectory: true)
            try fm.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try secureDirectory(runtime)
        }
        var environment = ProcessInfo.processInfo.environment.filter {
            !["http_proxy", "https_proxy", "all_proxy", "no_proxy"].contains($0.key.lowercased())
        }
        environment.removeValue(forKey: "XRAY_LOCATION_ASSET")
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        let diagnostics = HarborAuxiliaryLogCapture(destination: root.appendingPathComponent("vpngate-engine-diagnostics.log"),
            nodeID: aux.id, port: aux.port)
        child.standardOutput = diagnostics.pipe
        child.standardError = diagnostics.pipe
        do {
            auxiliaryProcesses[aux.port] = child
            auxiliaryDiagnostics[aux.port] = diagnostics
            aux.identity = try await launchMihomoProcess(child, arguments: auxiliaryArguments(record, aux))
            diagnostics.closeWriter()
            record.auxiliary = aux
            try save(record)
            let deadline = ContinuousClock.now + .seconds(5)
            while child.isRunning, ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if auxiliaryAlive(aux) { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw invalid("Mihomo 隔离监听未就绪")
        } catch {
            if await HarborProxyCommand.stop(child) {
                auxiliaryProcesses.removeValue(forKey: aux.port)
                auxiliaryDiagnostics.removeValue(forKey: aux.port)
            }
            throw error
        }
    }

    private func findAuxiliaryIdentity(_ record: Journal, auxiliary: Auxiliary, underlay: Bool) async throws
        -> HarborProcessIdentity? {
        let expected = ([auxiliaryExecutable(auxiliary).path]
            + auxiliaryArguments(record, auxiliary, underlay: underlay)).joined(separator: " ")
        let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axww", "-o", "uid=", "-o", "pid=", "-o", "ppid=", "-o", "command="],
            timeout: 3, outputLimit: 2_000_000)
        guard result.status == 0 else { throw invalid() }
        let matches = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { line -> HarborProcessIdentity? in
                let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
                guard fields.count == 4, UInt32(fields[0]) == getuid(), fields[2] == "1",
                      fields[3] == expected, let pid = Int32(fields[1]),
                      let identity = HarborProcessIdentity.capture(pid: pid),
                      identity.matchesExecutable(at: auxiliaryExecutable(auxiliary)) else { return nil }
                return identity
            }
        guard matches.count <= 1 else { throw invalid("发现重复辅助进程") }
        return matches.first
    }

    private func adoptAuxiliaryIdentity(_ record: inout Journal, underlay: Bool = false) async throws {
        guard var aux = underlay ? record.underlay : record.auxiliary else { return }
        _ = try validateAuxiliary(record, underlay: underlay)
        if aux.identity == nil {
            aux.identity = try await findAuxiliaryIdentity(record, auxiliary: aux, underlay: underlay)
            if underlay { record.underlay = aux } else { record.auxiliary = aux }
            try save(record)
        }
        if let identity = aux.identity, isLive(identity) {
            guard identity.matchesExecutable(at: auxiliaryExecutable(aux)) else { throw invalid() }
        }
        if auxiliaryProcesses[aux.port]?.processIdentifier != aux.identity?.pid {
            auxiliaryProcesses.removeValue(forKey: aux.port)
            auxiliaryDiagnostics.removeValue(forKey: aux.port)
        }
    }

    private func stopAuxiliaryProcess(_ aux: Auxiliary, in record: Journal, underlay: Bool) async throws {
        if let child = auxiliaryProcesses[aux.port] {
            guard await HarborProxyCommand.stop(child) else { throw invalid("辅助核心未退出") }
        } else {
            let identity: HarborProcessIdentity?
            if let saved = aux.identity { identity = saved }
            else { identity = try await findAuxiliaryIdentity(record, auxiliary: aux, underlay: underlay) }
            if let identity, isLive(identity) {
                guard identity.matchesExecutable(at: auxiliaryExecutable(aux)), identity.isCurrent else { throw invalid() }
                _ = Darwin.kill(identity.pid, SIGTERM)
                for _ in 0..<30 where isLive(identity) { try await Task.sleep(for: .milliseconds(50)) }
                if isLive(identity), identity.isCurrent {
                    _ = Darwin.kill(identity.pid, SIGKILL)
                    for _ in 0..<40 where isLive(identity) { try await Task.sleep(for: .milliseconds(50)) }
                }
                guard !isLive(identity) else { throw invalid("辅助核心未退出") }
            }
        }
        // The process may have exited just before its listening socket is
        // observed as closed. Bound this confirmation to the retirement
        // path; never wait in the native selector or kill another owner.
        let releaseDeadline = ContinuousClock.now + .seconds(1)
        while HarborLoopbackTCP.isListening(aux.port) && ContinuousClock.now < releaseDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !HarborLoopbackTCP.isListening(aux.port) else { throw invalid("辅助端口尚未释放") }
        auxiliaryProcesses.removeValue(forKey: aux.port)
        auxiliaryDiagnostics.removeValue(forKey: aux.port)
    }

    private func removeAuxiliaryFiles(_ record: Journal) {
        if let slot = record.auxiliary?.slot ?? record.underlay?.slot {
            try? fm.removeItem(at: auxiliaryDirectory(record, slot: slot))
        } else {
            try? fm.removeItem(at: auxiliaryFile(record))
            try? fm.removeItem(at: auxiliaryFile(record, underlay: true))
            try? fm.removeItem(at: directory(record).appendingPathComponent("relay-runtime"))
        }
    }

    private func retireAuxiliary(_ record: inout Journal, underlay: Bool = false) async throws {
        let retiring = record
        guard retiring.auxiliary != nil || retiring.underlay != nil else { return }
        if !underlay, let aux = retiring.auxiliary { try await stopAuxiliaryProcess(aux, in: retiring, underlay: false) }
        if let base = retiring.underlay { try await stopAuxiliaryProcess(base, in: retiring, underlay: true) }
        record.underlay = nil
        if !underlay { record.auxiliary = nil }
        try save(record)
        if underlay, retiring.auxiliary != nil {
            try? fm.removeItem(at: auxiliaryFile(retiring, underlay: true))
        } else {
            removeAuxiliaryFiles(retiring)
        }
    }

    private func retirePreviousAuxiliary(_ record: inout Journal) async throws {
        guard let previous = record.previousAuxiliary else { return }
        var retiring = record
        retiring.auxiliary = previous.primary
        retiring.underlay = previous.underlay
        if let aux = retiring.auxiliary { try await stopAuxiliaryProcess(aux, in: retiring, underlay: false) }
        if let base = retiring.underlay { try await stopAuxiliaryProcess(base, in: retiring, underlay: true) }
        record.previousAuxiliary = nil
        try save(record)
        removeAuxiliaryFiles(retiring)
    }

    /// Use a Provider entry as well as the selected ID to tell apart two
    /// instances of the same relay node with different underlays.
    private func recoverSelectedAuxiliary(_ record: inout Journal) throws {
        guard let previous = record.previousAuxiliary,
              let old = previous.primary, old.id == record.selectedID,
              record.auxiliary?.id != old.id || !auxiliaryProviderMatches(record) else { return }
        var restored = record
        restored.auxiliary = old
        restored.underlay = previous.underlay
        guard auxiliaryProviderMatches(restored) else { return }
        restored.previousAuxiliary = .init(primary: record.auxiliary, underlay: record.underlay)
        try save(restored)
        record = restored
    }

    private func launchMihomoProcess(_ child: Process, arguments: [String]) async throws -> HarborProcessIdentity {
        // Apply the application scheduling policy to the data plane.
        child.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
        child.arguments = ["-a", executable.path] + arguments
        try child.run()

        // taskpolicy execs Mihomo in place. Record the PID only after the executable changes.
        do {
            let deadline = ContinuousClock.now + .seconds(2)
            while child.isRunning, ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if let identity = HarborProcessIdentity.capture(pid: child.processIdentifier),
                   identity.matchesExecutable(at: executable) { return identity }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw invalid("无法确认 Mihomo 进程身份")
        } catch {
            _ = await HarborProxyCommand.stop(child)
            throw error
        }
    }

    private func launch(_ record: inout Journal, secret: String) async throws {
        guard portsFree(record) else { throw invalid("常驻内核端口已占用") }
        let run = directory(record)
        let child = Process()
        child.currentDirectoryURL = run
        child.environment = ProcessInfo.processInfo.environment.filter {
            !["http_proxy", "https_proxy", "all_proxy", "no_proxy"].contains($0.key.lowercased())
        }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        process = child
        record.identity = try await launchMihomoProcess(child,
            arguments: ["-d", run.path, "-f", run.appendingPathComponent("config.json").path])
        try save(record)
        let api = try HarborMihomoController(port: record.controllerPort, secret: secret)
        controller = api
        try await waitReady(record, api: api)
        try await waitForProvider(record.catalog, policy: record.routingPolicy, api: api)
        let requested = record.selectedID
        try await restoreSelected(record, api: api)
        try await reconcile(&record, api: api)
        guard record.selectedID == requested else { throw invalid("内核未确认初始节点") }
        selections = HarborMihomoSelectionQueue(controller: api)
    }

    private func waitReady(_ record: Journal, api: HarborMihomoController) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while record.identity.map(isLive) == true, ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if HarborLoopbackTCP.isListening(record.httpPort), HarborLoopbackTCP.isListening(record.httpPort + 1),
               HarborLoopbackTCP.isListening(record.controllerPort), (try? await api.selected()) != nil { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw invalid("常驻内核未就绪")
    }

    private func waitForProvider(_ catalog: Catalog, policy: HarborMihomoResidentPolicy?,
                                 api: HarborMihomoController) async throws {
        let automatic = policy?.automaticEnabled == true
        let standard = expectedProviderNames(catalog).union(automatic ? ["REJECT", HarborMihomoCatalog.automaticGroup] : ["REJECT"])
        let automaticNames = expectedAutomaticNames(catalog)
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if (try? await api.selectorMembers()) == standard {
                if !automatic { return }
                if (try? await api.members(of: HarborMihomoCatalog.automaticGroup)) == automaticNames { return }
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw invalid("节点 Provider 未完整载入")
    }

    private func updateProviders(_ api: HarborMihomoController, policy: HarborMihomoResidentPolicy?) async throws {
        try await api.updateProvider()
        if policy?.automaticEnabled == true {
            try await api.updateProvider(named: HarborMihomoCatalog.automaticProvider)
            // Mihomo caches the winning adapter for ten seconds. Clear that
            // cache after replacement so removed outbounds stop taking traffic.
            try await api.resetAutomaticSelection()
        }
    }

    private func selectedID(_ name: String?, in record: Journal) -> String? {
        if name == HarborMihomoCatalog.automaticGroup, record.routingPolicy?.automaticEnabled == true {
            return HarborMihomoCatalog.automaticSelectionID
        }
        return record.catalog.ids.first { HarborMihomoCatalog.internalName(forID: $0) == name }
    }

    private func reconcile(_ record: inout Journal, api: HarborMihomoController) async throws {
        let actual = try await api.selected()
        record.selectedID = selectedID(actual, in: record)
        guard record.selectedID != nil || actual == "REJECT" else { throw invalid("内核选择与节点目录不一致") }
        try save(record)
    }

    package func refreshAutomaticSelection() async {
        guard !operationInProgress, let record = journal, let controller,
              record.selectedID == HarborMihomoCatalog.automaticSelectionID else { return }
        let generation = selectionGeneration
        guard let name = try? await controller.selected(in: HarborMihomoCatalog.automaticGroup),
              !operationInProgress, selectionGeneration == generation,
              journal?.selectedID == record.selectedID, journal?.catalog.digest == record.catalog.digest else { return }
        automaticNodeID = record.catalog.automaticIDs?.first {
            HarborMihomoCatalog.automaticName(forID: $0, signature: record.catalog.signatures?[$0]) == name
        }
    }

    package func inspectActiveRoutes() async throws -> [HarborProxyRouteObservation] {
        guard snapshot != nil, let controller else { throw invalid("常驻代理尚未就绪") }
        return try await controller.activeRoutes()
    }

    /// URLTest still chooses the node. Only its sampling is scheduled here so
    /// manual, background and daemon probes all share the same request slots.
    package func scheduleAutomaticProbe() {
        guard !operationInProgress, let record = journal, let controller,
              record.selectedID == HarborMihomoCatalog.automaticSelectionID,
              record.coordinatedAutomaticProbes == true,
              record.identity.map(isLive) == true, let ids = record.catalog.automaticIDs else { return }
        let names = ids.map { HarborMihomoCatalog.automaticName(forID: $0, signature: record.catalog.signatures?[$0]) }
        if names != automaticProbeNames {
            resetAutomaticProbe()
            automaticProbeNames = names
        }
        guard !names.isEmpty, activeDelays == 0, automaticProbeTask == nil, .now >= automaticProbeDue else { return }
        automaticProbeTask = Task { [weak self] in
            await self?.probeAutomaticCandidates(names: names, controller: controller, identity: record.identity)
        }
    }

    private func resetAutomaticProbe() {
        automaticProbeTask?.cancel()
        automaticProbeNames = []
        automaticProbeCursor = 0
        automaticProbeDue = .now
    }

    private func probeAutomaticCandidates(names: [String], controller: HarborMihomoController,
                                           identity: HarborProcessIdentity?) async {
        defer { automaticProbeTask = nil }
        func current() -> Bool {
            !Task.isCancelled && automaticProbeNames == names && journal?.identity == identity &&
                journal?.selectedID == HarborMihomoCatalog.automaticSelectionID &&
                journal?.coordinatedAutomaticProbes == true
        }
        let first = automaticProbeCursor
        while current(), !operationInProgress, activeDelays == 0, automaticProbeCursor < names.count {
            let pending = names[automaticProbeCursor...].prefix(HarborProxySharedProbeBudget.automaticParallelism)
            let count = await withTaskGroup(of: Void.self) { group in
                var scheduled = 0
                for name in pending {
                    guard let lease = try? probeBudget.tryAcquire() else { break }
                    group.addTask {
                        defer { withExtendedLifetime(lease) {} }
                        _ = try? await controller.delay(name: name, url: HarborMihomoCatalog.automaticProbeURL,
                            timeoutMilliseconds: 3_000, providerName: HarborMihomoCatalog.automaticProvider)
                    }
                    scheduled += 1
                }
                await group.waitForAll()
                return scheduled
            }
            guard current() else { return }
            automaticProbeCursor += count
            if count == 0 { break }
        }
        guard current() else { return }
        if automaticProbeCursor > first, !operationInProgress {
            try? await controller.resetAutomaticSelection()
        }
        guard current() else { return }
        if automaticProbeCursor == names.count {
            automaticProbeCursor = 0
            automaticProbeDue = .now + .seconds(300)
        } else {
            automaticProbeDue = .now + .seconds(15)
        }
    }

    /// Adopt an existing exact process identity. Only restart the same
    /// configuration when its previous process has gone and ports are free.
    /// Never discover or stop an unrelated process based on a port alone.
    package func prepareForRetirement() async throws {
        try await recover(restartIfMissing: false, preparingToStop: true)
    }

    package func recover(restartIfMissing: Bool = true) async throws {
        try await recover(restartIfMissing: restartIfMissing, preparingToStop: false)
    }

    private func recover(restartIfMissing: Bool, preparingToStop: Bool) async throws {
        guard !operationInProgress, hasState, snapshot == nil else { return }
        mutating = true
        defer { mutating = false }
        try secureDirectory(root)
        var record = try JSONDecoder().decode(Journal.self, from:
            HarborProxyPrivateFile.read(journalURL, limit: 8 * 1024 * 1024))
        guard record.version == 1, (1024...65534).contains(record.httpPort),
              (1024...65535).contains(record.controllerPort),
              record.controllerPort != record.httpPort, record.controllerPort != record.httpPort + 1 else { throw invalid() }
        if record.stopping, !fm.fileExists(atPath: directory(record).path), portsFree(record),
           record.identity.map(isLive) != true, record.auxiliary == nil, record.underlay == nil,
           record.previousAuxiliary == nil {
            try fm.removeItem(at: journalURL)
            journal = nil
            return
        }
        try secureDirectory(directory(record))
        let configFile = directory(record).appendingPathComponent("config.json")
        let config = try HarborProxyPrivateFile.read(configFile, limit: 1024 * 1024)
        let configHash = digest(config)
        let pendingRouting = record.pendingRouting
        guard (configHash == record.configurationDigest || configHash == pendingRouting?.digest),
              let json = try JSONSerialization.jsonObject(with: config) as? [String: Any],
              let secret = json["secret"] as? String,
              json["external-controller"] as? String == "127.0.0.1:\(record.controllerPort)",
              json["port"] as? Int == record.httpPort, json["socks-port"] as? Int == record.httpPort + 1,
              json["allow-lan"] as? Bool == false, json["bind-address"] as? String == "127.0.0.1"
        else { throw invalid("常驻配置与运行记录不一致") }
        let (_, matched) = try readProvider(record)
        let hadPendingUpdate = record.pendingCatalog != nil
        // The file is the durable commit intent. If a crash interrupted an
        // online update, apply exactly the digest-matched version again.
        if let pendingRouting, configHash == pendingRouting.digest {
            record.configurationDigest = pendingRouting.digest
            record.routingPolicy = pendingRouting.policy
        }
        let providers = json["proxy-providers"] as? [String: [String: Any]]
        let automaticHealth = providers?[HarborMihomoCatalog.automaticProvider]?["health-check"] as? [String: Any]
        record.coordinatedAutomaticProbes = automaticHealth?["enable"] as? Bool == false &&
            automaticHealth?["url"] == nil ? true : nil
        resetAutomaticProbe()
        record.catalog = matched
        let auxiliaryPorts = [record.auxiliary, record.underlay, record.previousAuxiliary?.primary,
                              record.previousAuxiliary?.underlay].compactMap { $0?.port }
        guard Set(auxiliaryPorts).count == auxiliaryPorts.count else { throw invalid("辅助端口记录冲突") }
        try recoverSelectedAuxiliary(&record)
        if let id = record.selectedID {
            if id == HarborMihomoCatalog.automaticSelectionID {
                guard record.routingPolicy?.automaticEnabled == true, matched.automaticIDs != nil else { throw invalid() }
            } else {
                guard matched.ids.contains(id) else { throw invalid() }
            }
        }
        journal = record
        if preparingToStop {
            if record.identity == nil { record.identity = try await findOrphan(record) }
            journal = record
            return
        }
        // A crash within the same boot must still recover the running
        // connection. A new boot with explicit opt-out must not spawn it.
        if loginResumeSuppressed { return }
        record.bootSession = Self.currentBootSession ?? record.bootSession
        if record.identity == nil {
            // Recover the narrow crash interval between spawn and PID commit.
            record.identity = try await findOrphan(record)
        }
        journal = record
        if record.underlay != nil { try await adoptAuxiliaryIdentity(&record, underlay: true) }
        if record.auxiliary != nil { try await adoptAuxiliaryIdentity(&record) }
        else if record.underlay != nil { try await retireAuxiliary(&record, underlay: true) }
        if process?.processIdentifier != record.identity?.pid { process = nil }
        if let controller { await controller.close() }
        controller = nil
        selections = nil
        if record.stopping { try await stopInternal(); return }
        if restartIfMissing, let aux = record.auxiliary, record.selectedID == aux.id, auxiliaryProviderMatches(record) {
            try? await ensureAuxiliaryRunning(&record)
        }
        if let identity = record.identity, isLive(identity) {
            guard identity.matchesExecutable(at: executable) else { throw invalid() }
            let api = try HarborMihomoController(port: record.controllerPort, secret: secret)
            controller = api
            try await waitReady(record, api: api)
            if pendingRouting != nil {
                try await api.reloadConfiguration(file: configFile)
                try await waitReady(record, api: api)
            } else if hadPendingUpdate { try await updateProviders(api, policy: record.routingPolicy) }
            try await waitForProvider(record.catalog, policy: record.routingPolicy, api: api)
            // An interrupted routing update never authorizes a new node.
            if pendingRouting != nil {
                try await restoreSelected(record, api: api)
            } else if try await api.selected() == "REJECT", let id = record.selectedID {
                try await api.select(HarborMihomoCatalog.selectionName(id))
            }
            record.pendingRouting = nil
            record.pendingCatalog = nil
            try await reconcile(&record, api: api)
            try recoverSelectedAuxiliary(&record)
            selections = HarborMihomoSelectionQueue(controller: api)
            return
        }
        guard restartIfMissing else { return }
        guard portsFree(record) else { throw invalid("旧监听端口仍被占用，拒绝重复启动") }
        guard record.restarts.count < 3 else { throw RecoveryFailure.restartLimit }
        record.restarts.append(.now)
        record.identity = nil
        try save(record)
        try await launch(&record, secret: secret)
        record.pendingRouting = nil
        record.pendingCatalog = nil
        try save(record)
    }

    private func findOrphan(_ record: Journal) async throws -> HarborProcessIdentity? {
        let run = directory(record)
        let expected = executable.path + " -d " + run.path + " -f " + run.appendingPathComponent("config.json").path
        let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axww", "-o", "uid=", "-o", "pid=", "-o", "ppid=", "-o", "command="],
            timeout: 3, outputLimit: 2_000_000)
        guard result.status == 0 else { throw invalid() }
        let matches = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { line -> HarborProcessIdentity? in
                let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
                guard fields.count == 4, UInt32(fields[0]) == getuid(), fields[2] == "1",
                      fields[3] == expected, let pid = Int32(fields[1]),
                      let identity = HarborProcessIdentity.capture(pid: pid),
                      identity.matchesExecutable(at: executable) else { return nil }
                return identity
            }
        guard matches.count <= 1 else { throw invalid("发现重复常驻内核") }
        return matches.first
    }

    private func ensureAuxiliaryRunning(_ record: inout Journal) async throws {
        guard record.underlay == nil, let existing = record.auxiliary,
              let route = existing.relayRouteID, !route.hasPrefix("xray-underlay:") else { return }
        guard !auxiliaryAlive(existing) else { return }
        var auxiliary = existing
        guard auxiliary.identity.map(isLive) != true, !HarborLoopbackTCP.isListening(auxiliary.port) else {
            throw invalid("辅助端口尚未释放")
        }
        auxiliary.restarts = auxiliary.restarts.filter { (0..<300).contains(Date.now.timeIntervalSince($0)) }
        guard auxiliary.restarts.count < 3 else { throw invalid("辅助内核恢复次数已达上限") }
        auxiliary.restarts.append(.now)
        auxiliary.identity = nil
        record.auxiliary = auxiliary
        try save(record)
        try await launchAuxiliary(&record)
    }

    /// Attach an isolated authenticated Mihomo relay for OpenVPN or MASQUE.
    /// Ordinary selections use the resident native selector.
    package func selectCompatibility(node: HarborProxyNode, closeOld: Bool = true,
                                     relayRoute: HarborVPNGateResidentRoute? = nil) async throws
        -> HarborMihomoSelectionQueue.Result {
        guard !operationInProgress, snapshot != nil, var record = journal,
              node.id != HarborMihomoCatalog.automaticSelectionID,
              let controller, let relayRoute,
              node.protocolName == "openvpn" || (HarborIndependentWARP.isBuiltIn(node) && !HarborWARPWireGuardProfile.isImportedNode(node)) else {
            throw invalid("兼容节点或常驻核心未就绪")
        }
        if case .xray = relayRoute { throw invalid("当前版本仅支持 Mihomo 底层") }
        mutating = true
        defer { mutating = false }
        let name = HarborMihomoCatalog.internalName(for: node)
        if let old = record.auxiliary, old.id == node.id && old.signature == node.endpointSignature,
           old.relayRouteID == relayRoute.routeID, auxiliaryProviderMatches(record) {
            try await ensureAuxiliaryRunning(&record)
        } else {
            guard record.selectedID != node.id || record.catalog.signatures?[node.id] == node.endpointSignature else {
                throw invalid("当前兼容节点配置已变化，请先选择其他节点")
            }
            try recoverSelectedAuxiliary(&record)
            if let previous = record.previousAuxiliary {
                if let old = previous.primary, old.id == record.selectedID,
                   (old.id != record.auxiliary?.id || !auxiliaryProviderMatches(record)) {
                    throw invalid("当前辅助线路还未确认，请稍后切换")
                }
                if !closeOld, let old = previous.primary,
                   try await controller.hasConnections(using: HarborMihomoCatalog.internalName(forID: old.id),
                       startedBefore: previous.switchedAt) {
                    throw invalid("上一个辅助节点正在结束旧连接，请稍后切换")
                }
                try await retirePreviousAuxiliary(&record)
            }
            let plan = try auxiliaryPlan(node, httpPort: record.httpPort, controllerPort: record.controllerPort,
                relayRoute: relayRoute, reservedPorts: [record.auxiliary?.port, record.underlay?.port].compactMap { $0 })
            let original = record
            let slot: UUID? = original.auxiliary != nil || original.underlay != nil ? UUID() : nil
            var staged = record
            staged.underlay = nil
            staged.auxiliary = .init(id: node.id, signature: node.endpointSignature, port: plan.port,
                configurationDigest: digest(plan.configuration), relayRouteID: relayRoute.routeID, slot: slot)
            if original.auxiliary != nil || original.underlay != nil {
                staged.previousAuxiliary = .init(primary: original.auxiliary, underlay: original.underlay)
            }
            do {
                try writeAuxiliaryFiles(plan, record: staged)
                try save(staged)
            } catch {
                removeAuxiliaryFiles(staged)
                throw error
            }
            record = staged
            do {
                try await launchAuxiliary(&record)
                let (previous, _) = try readProvider(record)
                guard let document = try JSONSerialization.jsonObject(with: previous) as? [String: Any],
                      let proxies = document["proxies"] as? [[String: Any]] else { throw invalid() }
                let oldNames = Set([name, record.selectedID.map(HarborMihomoCatalog.internalName(forID:))].compactMap { $0 })
                let removedNames = Set(proxies.compactMap { proxy -> String? in
                    guard let existing = proxy["name"] as? String,
                          existing == name || (isInternalAuxiliaryProxy(proxy) && !oldNames.contains(existing))
                    else { return nil }
                    return existing
                })
                let retained = proxies.filter { !removedNames.contains($0["name"] as? String ?? "") }
                let removedIDs = record.catalog.ids.filter { removedNames.contains(HarborMihomoCatalog.internalName(forID: $0)) }
                let removed = Set(removedIDs).union([node.id])
                let ids = record.catalog.ids.filter { !removed.contains($0) } + [node.id]
                guard ids.count <= 10000 else { throw invalid("节点目录超过上限") }
                var signatures = record.catalog.signatures ?? [:]
                for id in removed { signatures.removeValue(forKey: id) }
                signatures[node.id] = node.endpointSignature
                let (data, next) = try renderProvider(retained + [plan.outbound], ids: ids,
                    signatures: signatures, auxiliaryID: node.id, modern: record.catalog.automaticIDs != nil,
                    requestedAutomaticIDs: record.catalog.requestedAutomaticIDs)
                try await commitProvider(data, next: next, previous: previous, record: &record, controller: controller)
            } catch {
                if journal?.pendingCatalog == nil {
                    // No selector write has been sent; the original helper can
                    // keep serving while only the failed candidate is retired.
                    let attempted = AuxiliaryChain(primary: record.auxiliary, underlay: record.underlay)
                    record.auxiliary = original.auxiliary
                    record.underlay = original.underlay
                    record.previousAuxiliary = attempted
                    if (try? save(record)) != nil { try? await retirePreviousAuxiliary(&record) }
                }
                throw error
            }
        }
        guard record.catalog.ids.contains(node.id) else { throw invalid("兼容出站未载入") }
        do {
            try await controller.select(name)
            try await reconcile(&record, api: controller)
            guard record.selectedID == node.id else {
                return .failed(actual: try? await controller.selected())
            }
            if record.previousAuxiliary != nil {
                record.previousAuxiliary?.switchedAt = .now
                try save(record)
            }
            if closeOld { await selections?.scheduleCleanup(excluding: name) }
            return .selected(name)
        } catch {
            if (try? await reconcile(&record, api: controller)) != nil {
                try? recoverSelectedAuxiliary(&record)
            }
            return .failed(actual: try? await controller.selected())
        }
    }

    /// No work for a native-only core. When switching away from compatibility,
    /// old TCP flows may drain in smooth mode; then stop and remove the helper.
    /// A dead selected helper may restart, never choose a different outbound.
    package func maintainAuxiliary() async {
        guard !operationInProgress, snapshot != nil, var record = journal,
              let controller else { return }
        // Reset the retry budget only after a live core has run stably, not
        // merely because the failed launches have become old.
        if !record.restarts.isEmpty, let identity = record.identity,
           Date.now.timeIntervalSince1970 - Double(identity.startSeconds) >= 300 {
            record.restarts = []
            try? save(record)
        }
        guard record.auxiliary != nil || record.underlay != nil || record.previousAuxiliary != nil else { return }
        mutating = true
        defer { mutating = false }
        do {
            try recoverSelectedAuxiliary(&record)
            if var previous = record.previousAuxiliary {
                if let old = previous.primary {
                    if old.id == record.selectedID {
                        guard old.id == record.auxiliary?.id, auxiliaryProviderMatches(record) else { return }
                        // After process adoption the exact commit time can
                        // be unknown. Use the first confirmed observation.
                        if previous.switchedAt == nil {
                            previous.switchedAt = .now
                            record.previousAuxiliary = previous
                            try save(record)
                        }
                    }
                    // If the same public ID still exists in both chains, the
                    // publication time identifies the old connections.
                    let cutoff = old.id == record.auxiliary?.id ? previous.switchedAt : nil
                    guard try await !controller.hasConnections(
                        using: HarborMihomoCatalog.internalName(forID: old.id), startedBefore: cutoff) else { return }
                }
                let oldID = previous.primary?.id
                try await retirePreviousAuxiliary(&record)
                if let oldID, oldID != record.auxiliary?.id, oldID != record.selectedID {
                    try await removeRetiredAuxiliaryOutbound(oldID, record: &record, controller: controller)
                }
            }
        } catch { return }
        guard let aux = record.auxiliary else {
            // A crash or failed retirement can leave only the dependency.
            // Keep retrying its owned shutdown without touching the main core.
            try? await retireAuxiliary(&record, underlay: true)
            return
        }
        if record.selectedID == aux.id {
            if auxiliaryProviderMatches(record) { try? await ensureAuxiliaryRunning(&record) }
            return
        }
        let name = HarborMihomoCatalog.internalName(forID: aux.id)
        guard (try? await controller.hasConnections(using: name)) == false else { return }
        do {
            try await retireAuxiliary(&record)
            try await removeRetiredAuxiliaryOutbound(aux.id, record: &record, controller: controller)
        } catch {
            // Keep any uncertain process ownership record. Do not restart
            // Mihomo or disturb the native route to retire an auxiliary.
        }
    }

    private func removeRetiredAuxiliaryOutbound(_ id: String, record: inout Journal,
                                               controller: HarborMihomoController) async throws {
        guard record.catalog.ids.contains(id) else { return }
        let (previous, _) = try readProvider(record)
        guard let document = try JSONSerialization.jsonObject(with: previous) as? [String: Any],
              let proxies = document["proxies"] as? [[String: Any]] else { throw invalid() }
        var signatures = record.catalog.signatures ?? [:]
        signatures.removeValue(forKey: id)
        let (data, next) = try renderProvider(proxies, ids: record.catalog.ids.filter { $0 != id },
            signatures: signatures, auxiliaryID: record.auxiliary?.id, modern: record.catalog.automaticIDs != nil,
            requestedAutomaticIDs: record.catalog.requestedAutomaticIDs)
        try await commitProvider(data, next: next, previous: previous, record: &record, controller: controller)
    }

    package func select(id: String, closeOld: Bool = true) async throws -> HarborMihomoSelectionQueue.Result {
        let available = id == HarborMihomoCatalog.automaticSelectionID
            ? journal?.routingPolicy?.automaticEnabled == true && journal?.catalog.automaticIDs?.isEmpty == false
            : journal?.catalog.ids.contains(id) == true
        guard !mutating, snapshot != nil, let selections, available else {
            throw invalid("常驻内核或节点未就绪")
        }
        selectionGeneration &+= 1
        let generation = selectionGeneration
        activeSelections += 1
        defer { activeSelections -= 1 }
        let result = await selections.submit(HarborMihomoCatalog.selectionName(id), closeOld: closeOld)
        guard generation == selectionGeneration, var record = journal else { return .superseded }
        switch result {
        case .selected:
            if record.selectedID != id {
                automaticNodeID = nil
                resetAutomaticProbe()
            }
            record.selectedID = id
        case .failed(let actual):
            record.selectedID = selectedID(actual, in: record)
        case .superseded: return result
        }
        // Only persist the latest confirmed selection, never the full catalog.
        do { try save(record) } catch {
            // The kernel already switched; retain the real in-memory choice
            // and surface the persistence failure instead of claiming rollback.
            journal = record
            throw error
        }
        return result
    }

    private func restoreSelected(_ record: Journal, api: HarborMihomoController) async throws {
        let expected = HarborMihomoCatalog.selectionName(record.selectedID)
        if try await api.selected() != expected { try await api.select(expected) }
        guard try await api.selected() == expected else { throw invalid("路由热更新后当前节点未确认") }
    }

    private func ensureRoutingAssets(_ record: Journal) throws {
        for (name, source) in [("GeoIP.dat", "geoip.dat"), ("GeoSite.dat", "geosite.dat")] {
            let asset = root.appendingPathComponent(source)
            guard fm.fileExists(atPath: asset.path) else { throw invalid("地区分流资源缺失") }
            let link = directory(record).appendingPathComponent(name)
            var info = stat()
            if lstat(link.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFLNK,
                      try fm.destinationOfSymbolicLink(atPath: link.path) == asset.path
                else { throw invalid("地区分流资源链接不匹配") }
            } else {
                guard errno == ENOENT else { throw invalid("地区分流资源不可访问") }
                try fm.createSymbolicLink(at: link, withDestinationURL: asset)
            }
        }
    }

    /// Rebuild only the routing configuration with the same listeners, secret
    /// and Provider. Journal the digest before replacing the file, so a crash
    /// at any point replays the exact intended configuration, not a new node.
    package func updateRouting(_ policy: HarborMihomoResidentPolicy) async throws {
        guard !operationInProgress, snapshot != nil, var record = journal,
              record.pendingRouting == nil, record.pendingCatalog == nil, let controller
        else { throw invalid("常驻内核正在执行其他操作") }
        if record.routingPolicy == policy,
           policy.automaticEnabled != true || record.coordinatedAutomaticProbes == true { return }
        guard policy.automaticEnabled == true || record.selectedID != HarborMihomoCatalog.automaticSelectionID else {
            throw invalid("请先选择一个普通节点")
        }
        mutating = true
        defer { mutating = false }
        if policy.automaticEnabled == true, record.catalog.automaticIDs == nil {
            // Older journals use an unfiltered manual Provider. Reload its
            // configuration before adding the new candidate records.
            let previousPolicy = record.routingPolicy ?? .init(
                ruleMode: policy.ruleMode, forcedDomains: policy.forcedDomains,
                localHostAddresses: policy.localHostAddresses, directDomains: policy.directDomains, directMode: policy.directMode)
            try await applyRouting(previousPolicy, record: &record, controller: controller)
            let (previous, _) = try readProvider(record)
            guard let document = try JSONSerialization.jsonObject(with: previous) as? [String: Any],
                  let proxies = document["proxies"] as? [[String: Any]] else { throw invalid() }
            let (data, next) = try renderProvider(proxies, ids: record.catalog.ids,
                signatures: record.catalog.signatures ?? [:], auxiliaryID: record.auxiliary?.id,
                requestedAutomaticIDs: record.catalog.requestedAutomaticIDs)
            try await commitProvider(data, next: next, previous: previous, record: &record, controller: controller)
        }
        if policy.automaticEnabled == true, record.catalog.automaticIDs?.isEmpty != false,
           record.routingPolicy?.automaticEnabled != true {
            throw invalid("当前没有可参与自动选点的节点")
        }
        try await applyRouting(policy, record: &record, controller: controller)
    }

    private func applyRouting(_ policy: HarborMihomoResidentPolicy, record: inout Journal,
                              controller: HarborMihomoController) async throws {
        let file = directory(record).appendingPathComponent("config.json")
        let previous = try HarborProxyPrivateFile.read(file, limit: 1024 * 1024)
        guard digest(previous) == record.configurationDigest,
              let json = try JSONSerialization.jsonObject(with: previous) as? [String: Any],
              let secret = json["secret"] as? String else { throw invalid() }
        if policy.localHostAddresses != record.routingPolicy?.localHostAddresses {
            let (provider, _) = try readProvider(record)
            guard let document = try JSONSerialization.jsonObject(with: provider) as? [String: Any],
                  let proxies = document["proxies"] as? [[String: Any]] else { throw invalid() }
            guard !proxies.contains(where: { proxy in
                guard !isInternalAuxiliaryProxy(proxy), let server = proxy["server"] as? String,
                      let port = proxy["port"] as? Int else { return false }
                return HarborGatewayConfiguration.conflictsWithLocalListener(host: server, port: port,
                    httpPort: record.httpPort, hosts: policy.localHostAddresses, controllerPort: record.controllerPort)
            }) else { throw invalid("hosts 映射使节点指向 Harbor 的本地代理入口") }
        }
        let data = try HarborMihomoCatalog.configuration(httpPort: record.httpPort,
            controllerPort: record.controllerPort, secret: secret, ruleMode: policy.ruleMode,
            forcedDomains: policy.forcedDomains, localHostAddresses: policy.localHostAddresses,
            directDomains: policy.directDomains ?? [], directMode: policy.directMode == true,
            automaticEnabled: policy.automaticEnabled == true)
        if policy.ruleMode && policy.directMode != true { try ensureRoutingAssets(record) }
        let original = record
        record.pendingRouting = .init(digest: digest(data), policy: policy)
        try save(record)
        // Delay responses from the old configuration must not be published.
        do {
            try HarborProxyPrivateFile.replace(data, at: file)
            try await controller.reloadConfiguration(file: file)
            try await waitReady(record, api: controller)
            try await waitForProvider(record.catalog, policy: policy, api: controller)
            try await restoreSelected(record, api: controller)
            record.configurationDigest = digest(data)
            record.routingPolicy = policy
            record.coordinatedAutomaticProbes = policy.automaticEnabled
            record.pendingRouting = nil
            resetAutomaticProbe()
            try save(record)
        } catch {
            let updateError = error
            do {
                try HarborProxyPrivateFile.replace(previous, at: file)
                try await controller.reloadConfiguration(file: file)
                try await waitReady(original, api: controller)
                try await waitForProvider(original.catalog, policy: original.routingPolicy, api: controller)
                try await restoreSelected(original, api: controller)
                try save(original)
                record = original
            } catch {
                // Retain the pending digest. The next recovery reconciles
                // the on-disk file with the same authenticated controller.
                selections = nil
                throw error
            }
            throw updateError
        }
    }

    package func update(nodes incoming: [HarborProxyNode], requestedAutomaticIDs: [String]? = nil) async throws {
        guard !operationInProgress, snapshot != nil, var record = journal, let controller else {
            throw invalid("常驻内核正在执行其他操作")
        }
        mutating = true
        defer { mutating = false }
        guard !incoming.contains(where: {
            HarborGatewayConfiguration.conflictsWithLocalListener(host: $0.host, port: $0.port,
                httpPort: record.httpPort, hosts: record.routingPolicy?.localHostAddresses ?? [:],
                controllerPort: record.controllerPort)
        }) else { throw invalid("节点指向 Harbor 的本地代理入口") }
        let (previous, _) = try readProvider(record)
        guard let old = try JSONSerialization.jsonObject(with: previous) as? [String: Any],
              let oldProxies = old["proxies"] as? [[String: Any]] else { throw invalid() }
        let fixedID = record.selectedID == HarborMihomoCatalog.automaticSelectionID ? record.auxiliary?.id : record.selectedID
        let pinned = fixedID.flatMap { id in
            oldProxies.first { $0["name"] as? String == HarborMihomoCatalog.internalName(forID: id) }
        }
        if let fixedID, fixedID == record.selectedID, pinned == nil { throw invalid() }
        let others = incoming.filter { $0.id != fixedID && $0.id != record.auxiliary?.id }
        let ids = others.map(\.id) + (pinned != nil ? [fixedID].compactMap { $0 } : [])
        guard ids.count <= 10000, Set(ids).count == ids.count,
              ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 &&
                  $0 != HarborMihomoCatalog.automaticSelectionID }) else { throw invalid() }
        let proxies = try others.map(HarborMihomoCatalog.outbound) + [pinned].compactMap { $0 }
        var signatures = Dictionary(uniqueKeysWithValues: others.map { ($0.id, $0.endpointSignature) })
        if let fixedID, pinned != nil { signatures[fixedID] = record.catalog.signatures?[fixedID] }
        let (data, next) = try renderProvider(proxies, ids: ids, signatures: signatures,
            auxiliaryID: record.auxiliary?.id, modern: record.catalog.automaticIDs != nil,
            requestedAutomaticIDs: requestedAutomaticIDs)
        try await commitProvider(data, next: next, previous: previous, record: &record, controller: controller)
    }

    private func commitProvider(_ data: Data, next: Catalog, previous: Data, record: inout Journal,
                                controller: HarborMihomoController) async throws {
        if next.digest == record.catalog.digest {
            if next.signatures != record.catalog.signatures || next.requestedAutomaticIDs != record.catalog.requestedAutomaticIDs {
                record.catalog = next
                try save(record)
            }
            return
        }
        let original = record
        let selectedID = record.selectedID
        let file = directory(record).appendingPathComponent("harbor-nodes.json")
        record.pendingCatalog = next
        try save(record)
        do {
            try HarborProxyPrivateFile.replace(data, at: file)
            try await updateProviders(controller, policy: record.routingPolicy)
            try await waitForProvider(next, policy: record.routingPolicy, api: controller)
            guard try await controller.selected() == HarborMihomoCatalog.selectionName(selectedID) else {
                throw invalid("订阅更新后当前节点状态不一致")
            }
            record.catalog = next
            record.pendingCatalog = nil
            automaticNodeID = nil
            if next.automaticIDs != original.catalog.automaticIDs || next.automaticIDs?.contains(where: {
                next.signatures?[$0] != original.catalog.signatures?[$0]
            }) == true { resetAutomaticProbe() }
            try save(record)
        } catch {
            let updateError = error
            do {
                try HarborProxyPrivateFile.replace(previous, at: file)
                try await updateProviders(controller, policy: original.routingPolicy)
                try await waitForProvider(original.catalog, policy: original.routingPolicy, api: controller)
                try await restoreSelected(original, api: controller)
                try save(original)
                record = original
            } catch {
                // Keep the pending catalog journal for reconciliation.
                // Do not publish an unverified runtime as ready.
                selections = nil
                throw error
            }
            throw updateError
        }
    }

    package func delay(id: String, url: URL, timeoutMilliseconds: Int = 5000,
                       expectedStatus: Int? = 204, endpointSignature: String? = nil) async throws -> Int {
        guard !mutating, activeDelays < HarborProxyLatencyPolicy.probeRequestLimit else { throw DelayFailure.busy }
        guard let controller, selections != nil,
              let record = journal, let identity = record.identity, isLive(identity),
              !record.stopping else { throw DelayFailure.unavailable }
        guard id != HarborIndependentWARP.nodeID, id != record.auxiliary?.id,
              id != record.previousAuxiliary?.primary?.id, record.catalog.ids.contains(id),
              endpointSignature == nil || record.catalog.signatures?[id] == endpointSignature,
              includesSameProbeNode(id, as: record.catalog, in: record) else {
            throw DelayFailure.configurationChanged
        }
        activeDelays += 1
        defer { activeDelays -= 1 }
        let deadline = ContinuousClock.now + .seconds(2)
        var permit: HarborProxySharedProbeBudget.Lease?
        while .now < deadline, !Task.isCancelled, !mutating {
            permit = try? probeBudget.tryAcquire()
            if permit != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let permit else { throw DelayFailure.busy }
        defer { withExtendedLifetime(permit) {} }
        guard let current = journal, current.identity == identity, !current.stopping,
              includesSameProbeNode(id, as: record.catalog, in: current) else { throw DelayFailure.configurationChanged }
        let value: Int
        do {
            value = try await controller.delay(name: HarborMihomoCatalog.internalName(forID: id),
                url: url, timeoutMilliseconds: timeoutMilliseconds, expectedStatus: expectedStatus)
        } catch HarborMihomoController.DelayError.unexpectedStatus {
            throw DelayFailure.unexpectedStatus
        } catch let error as HarborMihomoController.ControllerError where error.status == 504 || error.status == 503 {
            throw DelayFailure.targetFailed
        } catch {
            throw DelayFailure.unavailable
        }
        guard let current = journal, current.identity == identity, !current.stopping,
              includesSameProbeNode(id, as: record.catalog, in: current) else {
            throw DelayFailure.configurationChanged
        }
        return value
    }

    private func includesSameProbeNode(_ id: String, as original: Catalog, in record: Journal) -> Bool {
        func matches(_ catalog: Catalog) -> Bool {
            if let signature = original.signatures?[id] { return catalog.signatures?[id] == signature }
            return catalog.digest == original.digest
        }
        return matches(record.catalog) && (record.pendingCatalog.map(matches) ?? true)
    }

    package func stop() async throws {
        guard !operationInProgress else { throw invalid("常驻内核正在执行其他操作") }
        mutating = true
        defer { mutating = false }
        try await stopInternal()
    }

    private func stopInternal() async throws {
        resetAutomaticProbe()
        guard var record = journal else {
            guard !hasState else { throw invalid("请先核对常驻运行记录") }
            return
        }
        record.stopping = true
        try save(record)
        if let process {
            guard await HarborProxyCommand.stop(process) else { throw invalid("常驻内核未能安全退出") }
        } else if let identity = record.identity, isLive(identity) {
            guard identity.matchesExecutable(at: executable) else { throw invalid() }
            _ = Darwin.kill(identity.pid, SIGTERM)
            for _ in 0..<30 where isLive(identity) { try await Task.sleep(for: .milliseconds(50)) }
            // A recovered core may need a forced shutdown. Re-check the
            // kernel identity immediately before signalling the same PID.
            if isLive(identity) && identity.isCurrent {
                _ = Darwin.kill(identity.pid, SIGKILL)
                for _ in 0..<40 where isLive(identity) { try await Task.sleep(for: .milliseconds(50)) }
            }
            guard !isLive(identity) else { throw invalid("常驻内核未能安全退出") }
        }
        for _ in 0..<20 where !portsFree(record) { try await Task.sleep(for: .milliseconds(50)) }
        guard portsFree(record) else { throw invalid("常驻内核监听端口尚未释放") }
        try await retirePreviousAuxiliary(&record)
        try await retireAuxiliary(&record)
        if let controller { await controller.close() }
        try fm.removeItem(at: directory(record))
        try fm.removeItem(at: journalURL)
        process = nil
        controller = nil
        selections = nil
        automaticNodeID = nil
        journal = nil
    }
}
