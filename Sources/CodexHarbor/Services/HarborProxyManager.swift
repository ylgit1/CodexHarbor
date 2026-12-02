import AppKit
import CodexHarborCore
import CryptoKit
import Foundation
import Network
import Darwin
import Security
import ServiceManagement
import SystemConfiguration

private struct VPNGateFeedReceipt: Codable, Equatable, Sendable {
    static let currentParserVersion = 2

    let url: URL
    let digest: Data
    let pathID: String
    let checkedAt: Date
    let parserVersion: Int?
}

private struct SavedNativeSelection: Codable, Equatable, Sendable {
    let nodeID: String
    let endpointSignature: String
}

private struct HarborProxyState: Codable, Equatable, Sendable {
    var nodes: [HarborProxyNode] = []
    var subscriptions: [HarborProxySubscription] = []
    var selectedID: String?
    // Optional so existing encrypted configurations continue to decode.
    var vpnGateUnderlayNodeID: String?
    var vpnGateConnectionPreference: HarborVPNGateConnectionPreference?
    var vpnGateFetchThroughCurrentProxy: Bool?
    var ordinaryProbeURL: String?
    var vpnGateFeeds: [String: VPNGateFeedReceipt]?
    // Optional fields preserve existing encrypted state on upgrade.
    var warpAccount: HarborWARPAccount?
    var warpEndpoint: HarborWARPEndpoint?
    var warpProbeEndpoints: [String: HarborWARPEndpoint]?
    var wireGuardEndpointCandidates: [String]?
    var routingRules = true
    var routingMode: HarborProxyRoutingMode?
    // Optional so existing Keychain JSON decodes without losing saved subscriptions.
    var forcedProxyDomains: [String]?
    var directProxyDomains: [String]?
    // Optional to preserve existing Keychain configurations on upgrade.
    var httpListenPort: Int?
    var autoManageSystemProxy: Bool?
    var resumeConnectionOnLaunch: Bool?
    var resumeNativeSelectionOnLaunch: Bool?
    var lastNativeSelection: SavedNativeSelection?
    var connectionIntentActive: Bool?
    var keepProxyOnGUIQuit: Bool?
    var switchMode: HarborProxySwitchMode?
    var automaticScope: HarborProxyAutomaticScope?
    var subscriptionUpdatedAt: [String: Date]?
    var subscriptionAutoRefresh: Bool?
    var scheduledLatencyEnabled: Bool?
    var latencyAfterSubscriptionRefresh: Bool?
    var lastScheduledLatencyAt: Date?
    var probeLimits: HarborProxyProbeLimits?
    var probeNetworkFingerprint: String?
    var probeNetworkChangedAt: Date?
    var retainedRuntimeNodeIDs: Set<String>?
    // Optional for backwards-compatible decoding of encrypted existing state.
    var nodeServerLocations: [String: HarborProxyIPLocation]?
    var nodeServerResolvedAt: [String: Date]?
    var nodeNetworkEvidence: [String: HarborProxyNetworkEvidence]?
    // Per-node observed exit, never indexed by shared server IP.
    var nodeExitLocations: [String: HarborProxyExitLocation]?
    var nodeExitNetworkEvidence: [String: HarborProxyNetworkEvidence]?
    // Optional so older encrypted state remains decodable after latency
    // results become durable.
    var probeResults: [String: HarborProxyProbeResult]?
    var lastVPNGateUnderlayProbeRouteID: String?
    var downloadResults: [String: HarborProxyDownloadObservation]?
    // A probe made with the former HTTPS/curl method cannot be compared with
    // v2rayN-style SOCKS real-ping results.
    var realPingMethodVersion: Int?
}
@MainActor
private struct HarborProxyProcessRecord: Codable {
    var pid: Int32
    var configPath: String
    var executablePath: String
    var underlay: HarborProxyUnderlayRecord?
    var warpEndpoint: HarborWARPEndpoint?
}

private struct HarborProxyUnderlayRecord: Codable {
    var pid: Int32
    var configPath: String
    var executablePath: String
    var httpPort: Int
    var nodeID: String
}

private enum HarborProxyKeychain {
    private static var legacyQuery: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.codexharbor.v2rayn-replacement",
        kSecAttrAccount as String: "settings"
    ] }
    private static var keyQuery: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.codexharbor.proxy-state-key",
        kSecAttrAccount as String: "v2"
    ] }

    static func loadLegacy() throws -> HarborProxyState? {
        var q = Self.legacyQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw HarborProxyError.invalid("暂时无法读取旧版代理配置，请解锁钥匙串后重试")
        }
        return try JSONDecoder().decode(HarborProxyState.self, from: data)
    }

    static func encryptionKey(create: Bool) throws -> SymmetricKey {
        var q = Self.keyQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        guard create, status == errSecItemNotFound else {
            let message = status == errSecItemNotFound
                ? "钥匙串中找不到原来的代理密钥，原配置已保留。"
                : "无法访问代理密钥。请解锁登录钥匙串后重试；原配置已保留。"
            throw HarborProxyError.invalid(message)
        }

        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw HarborProxyError.invalid("无法生成代理配置加密密钥")
        }
        let data = Data(bytes)
        var insert = Self.keyQuery
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        if addStatus == errSecDuplicateItem { return try encryptionKey(create: false) }
        guard addStatus == errSecSuccess else {
            throw HarborProxyError.invalid("无法保存代理配置加密密钥")
        }
        return SymmetricKey(data: data)
    }
}

/// Event-driven SystemConfiguration observer. It keeps the cached ownership
/// snapshot current even when another proxy app changes macOS settings while
/// Codex Harbor remains frontmost.
private final class HarborSystemProxyChangeMonitor: @unchecked Sendable {
    private var store: SCDynamicStore?
    private var source: CFRunLoopSource?
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard store == nil else { return }
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let monitor = Unmanaged<HarborSystemProxyChangeMonitor>
                .fromOpaque(info).takeUnretainedValue()
            monitor.onChange()
        }
        guard let store = SCDynamicStoreCreate(
            nil,
            "com.codexharbor.proxy-state-monitor" as CFString,
            callback,
            &context
        ) else { return }
        let patterns = [
            "Setup:/Network/Service/.*/Proxies",
            "State:/Network/Global/Proxies",
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6"
        ] as CFArray
        guard SCDynamicStoreSetNotificationKeys(store, nil, patterns),
              let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) else { return }
        self.store = store
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }
}

@MainActor
final class HarborProxyManager: ObservableObject {
    static let shared = HarborProxyManager()
    static let favoriteNodeIDsKey = "com.codexharbor.proxy.favoriteNodeIDs"
    @Published private(set) var nodes: [HarborProxyNode] = []
    @Published private(set) var subscriptions: [HarborProxySubscription] = []
    @Published private(set) var selectedID: String?
    /// Runtime identity is separate from the desired/saved profile; the UI
    /// must never call a merely selected node "connected".
    @Published private(set) var activeNodeID: String?
    @Published private(set) var automaticMemberID: String?
    @Published private(set) var automaticCandidateCount: Int?
    @Published private(set) var automaticScope: HarborProxyAutomaticScope = .all
    @Published private(set) var lastSwitchFailure: String?
    var automaticSelected: Bool { activeNodeID == HarborMihomoCatalog.automaticSelectionID }
    var automaticMember: HarborProxyNode? { nodes.first { $0.id == automaticMemberID } }

    var canSelectAutomatic: Bool {
        configurationLoaded && mihomoInstalled && (!running || hasMihomoRuntime) &&
            !requiresRecovery && nodes.contains {
                HarborMihomoCatalog.permitsAutomaticProbes(protocolName: $0.protocolName)
            }
    }
    var automaticScopeTitle: String { automaticScopeTitle(for: automaticScope) }
    var canInspectRouting: Bool { mihomoState?.ready == true && !shuttingDownConnection }
    var connectedEngineName: String? {
        guard running else { return nil }
        if mihomoState?.ready == true { return "Mihomo" }
        if let gatewayBackend { return gatewayBackend.primary.kind == .mihomo ? "Mihomo" : "Xray（待迁移）" }
        return adoptedPID != nil ? "Xray（待迁移）" : nil
    }

    func automaticScopeTitle(for scope: HarborProxyAutomaticScope) -> String {
        switch scope {
        case .all: "全部普通节点"
        case .favorites: "我的收藏"
        case .subscription(let id):
            subscriptions.first { $0.id == id }?.name ?? "已移除的订阅"
        }
    }

    func automaticScopeHasCandidates(_ scope: HarborProxyAutomaticScope) -> Bool {
        let favorites = scope == .favorites ? favoriteNodeIDs : []
        return nodes.contains {
            scope.includes($0, favorites: favorites) &&
                HarborMihomoCatalog.permitsAutomaticProbes(protocolName: $0.protocolName)
        }
    }

    func favoriteNodesDidChange() {
        if automaticScope == .favorites { markMihomoCatalogPending() }
    }

    func inspectRouting() async throws -> [HarborProxyRouteObservation] {
        guard canInspectRouting else { throw HarborProxyError.invalid("请先连接一个节点") }
        let routes = try await HarborProxyAgentClient.shared.inspectMihomoRoutes()
        try Task.checkCancellation()
        let profiles = nodes
        let activeSignatures = mihomoCatalogSignatures
        return await Task.detached(priority: .utility) {
            var needed = Set(routes.flatMap(\.chains).filter { $0.hasPrefix("harbor-") })
            var labels: [String: String] = [
                "DIRECT": "直连", "REJECT": "拒绝",
                HarborMihomoCatalog.selector: "代理", HarborMihomoCatalog.automaticGroup: "自动选点"
            ]
            let hasAutomaticNames = needed.contains { $0.hasPrefix(HarborMihomoCatalog.automaticPrefix) }
            for node in profiles where !needed.isEmpty {
                let name = HarborMihomoCatalog.internalName(for: node)
                if needed.remove(name) != nil { labels[name] = node.displayName }
                if hasAutomaticNames {
                    let alias = HarborMihomoCatalog.automaticName(forID: node.id,
                        signature: activeSignatures[node.id] ?? node.endpointSignature)
                    if needed.remove(alias) != nil { labels[alias] = node.displayName }
                }
            }
            for name in needed { labels[name] = "已移除或未识别的节点" }
            return routes.map { route in
                var item = route
                item.chains = route.chains.reversed().map { labels[$0] ?? $0 }
                return item
            }
        }.value
    }
    @Published private(set) var connectionPhase: HarborConnectionPhase = .stopped
    @Published private(set) var running = false
    @Published private(set) var healthy = false
    @Published private(set) var checkingConnectivity = false
    @Published private(set) var residentConnectivitySummary: String?
    @Published private(set) var warpExitIP: String?
    @Published private(set) var busy = false
    @Published private(set) var systemManaged = false
    @Published private(set) var autoManageSystemProxy = false
    @Published private(set) var systemProxyChangeError: String?
    @Published private(set) var systemProxyChanging = false
    @Published private(set) var status = "已关闭"
    @Published private(set) var detail = ""
    @Published private(set) var localPort: Int?
    @Published private(set) var configuredHTTPPort = HarborProxyPortPolicy.defaultHTTPPort
    @Published private(set) var switchingNodeID: String?
    private let connectionCoordinator = HarborConnectionCoordinator()
    private var activationInProgress = false
    private var connectionTransition = false
    private var shuttingDownConnection = false
    private var quittingApplication = false
    /// Cancels only the isolated preconnection check; it never stops the
    /// currently active proxy or changes macOS network settings.
    private var activationPreflightCancellation: HarborLatencyCancellation?
    @Published private(set) var probeResults: [String: HarborProxyProbeResult] = [:]
    @Published private(set) var nodeServerLocations: [String: HarborProxyIPLocation] = [:]
    @Published private(set) var nodeNetworkEvidence: [String: HarborProxyNetworkEvidence] = [:]
    @Published private(set) var nodeExitLocations: [String: HarborProxyExitLocation] = [:]
    @Published private(set) var nodeExitNetworkEvidence: [String: HarborProxyNetworkEvidence] = [:]
    @Published private(set) var lastSuccessfulHealthCheckAt: Date?
    private var exitClassificationTask: Task<Void, Never>?
    private var exitObservationTask: Task<Void, Never>?
    private var exitObservationCancellation: HarborLatencyCancellation?
    private var exitClassificationCancellation: HarborLatencyCancellation?
    private var exitClassificationKey: String?
    @Published private(set) var exitGeoUpdating = false
    @Published private(set) var exitGeoCleaningUp = false
    @Published private(set) var exitGeoSummary = ""
    @Published private(set) var exitGeoUnrecognizedIDs: Set<String> = []
    @Published private(set) var exitGeoFailureReasons: [String: String] = [:]
    @Published private(set) var exitGeoCompleted = 0
    @Published private(set) var exitGeoTotal = 0
    struct WARPEndpointResult: Identifiable {
        let endpoint: String
        let milliseconds: Int?
        let failure: String?
        var id: String { endpoint }
    }
    @Published private(set) var warpEndpointResults: [WARPEndpointResult] = []
    @Published private(set) var downloadResults: [String: HarborProxyDownloadObservation] = [:]
    private var warpEndpointResultSignature: String?
    private var warpEndpointCheckedAt: Date?
    private var warpEndpointTesting = false
    @Published private(set) var latencyTesting = false
    @Published private(set) var latencyStopping = false
    @Published private(set) var latencySummary = ""
    @Published private(set) var latencyBatchIDs: Set<String> = []
    @Published private(set) var installingCore = false
    @Published private(set) var latencyCurrentID: String?
    @Published private(set) var latencyTestingIDs: Set<String> = []
    @Published private(set) var latencyCompleted = 0
    @Published private(set) var latencyTotal = 0
    @Published private(set) var probeLimits = HarborProxyProbeLimits()
    private var latencyCancellation: HarborLatencyCancellation?
    @Published private(set) var subscriptionUpdatedAt: [String: Date] = [:]
    @Published private(set) var refreshingSubscriptionID: String?
    @Published private(set) var residentCatalogPending = false
    private var catalogChange: UInt64 = 0
    private var catalogRetryAfter = ContinuousClock.now
    @Published private(set) var subscriptionAutoRefresh = true
    @Published private(set) var scheduledLatencyEnabled = false
    @Published private(set) var latencyAfterSubscriptionRefresh = false
    private enum AutomaticLatencyTrigger { case schedule, subscription }
    private var automaticLatencyTrigger: AutomaticLatencyTrigger?
    private var automaticLatencyRunning = false
    private var automaticLatencyTimer: Task<Void, Never>?
    private var pendingSubscriptionProbeIDs: Set<String> = []
    private let latencySchedulingStartedAt = Date.now
    private static let scheduledLatencyInterval: TimeInterval = 6 * 60 * 60
    private var subscriptionRefreshTimer: Task<Void, Never>?
    private var subscriptionRetryAfter: [String: Date] = [:]
    private let subscriptionSchedulingStartedAt = Date.now
    var canRefreshSubscription: Bool {
        configurationLoaded && refreshingSubscriptionID == nil && !busy && !connectionTransition && !shuttingDownConnection
    }
    @Published private(set) var routingMode: HarborProxyRoutingMode = .rules
    @Published private(set) var forcedProxyDomains = HarborProxyDomainRules.defaults
    @Published private(set) var directProxyDomains: [String] = []
    @Published private(set) var systemRoutingWarning: String?
    private var systemBypassSyncFailed = false
    @Published private(set) var requiresRecovery = false
    @Published private(set) var systemProxyDescription = "未启用"
    @Published private(set) var configurationLoaded = false
    @Published private(set) var configurationLoadError: String?
    @Published private(set) var configurationSaveError: String?
    @Published private(set) var loginServiceDescription = "尚未检查后台授权"
    @Published private(set) var loginServiceEnabled = false
    @Published private(set) var loginServiceChanging = false
    @Published private(set) var guiLoginEnabled = false
    @Published private(set) var switchMode: HarborProxySwitchMode = .immediate
    @Published private(set) var vpnGateConnectionPreference: HarborVPNGateConnectionPreference = .direct
    @Published private(set) var ordinaryProbeTarget = HarborProxyRealPingTarget.validatedHTTPS(
        HarborNodeLatencyTester.realPingURL.absoluteString) ?? HarborProxyRealPingTarget.defaultURL
    @Published private(set) var resumeNativeSelectionOnLaunch = false
    @Published private(set) var probeNetworkChangedAt = Date.distantPast
    private var store = HarborProxyState()
    private let persistence: HarborProxyStateFile<HarborProxyState>
    private var persistenceGeneration = 0
    private var persistenceTask: Task<Void, Never>?
    private var pendingSave: (state: HarborProxyState, generation: Int)?
    private var geoRefreshTask: Task<Void, Never>?
    private var exitGeoTask: Task<Void, Never>?
    private var exitGeoBatchGeneration: UUID?
    private var exitGeoCancellation: HarborLatencyCancellation?
    private var exitGeoManualGeneration: UUID?
    private var exitGeoWatchdog: Task<Void, Never>?
    private var exitGeoPendingIDs = Set<String>()
    private var exitGeoInFlightIDs = Set<String>()
    private var exitGeoForcedIDs = Set<String>()
    private var exitGeoManualIDs = Set<String>()
    private var exitGeoManualSucceeded = 0
    private var exitGeoManualNotStarted = 0
    private var exitGeoAttemptedAt: [String: Date] = [:]
    private var exitGeoFailureCounts: [String: Int] = [:]
    private var exitGeoRetryTask: Task<Void, Never>?
    private var nodeServerResolvedAt: [String: Date] = [:]
    private var lastActiveHealthCheckAt: Date?
    private var child: Process?
    private var adoptedPID: Int32?
    private var configPath: URL?
    private var underlayChild: Process?
    private var adoptedUnderlayPID: Int32?
    private var underlayConfigPath: URL?
    private var underlayPort: Int?
    private var vpnGateUnderlayNodeID: String?
    private var activeWARPProfile: HarborWARPProfile?
    private var activePolicy: RoutingPolicy?
    private let runtimeSupervisor = HarborRuntimeEngineSupervisor()
    private lazy var priorMihomoStage = HarborPriorMihomoStage(root: root)
    private var localGateway: HarborAgentGateway?
    private var mihomoState: HarborMihomoResidentSnapshot?
    var mihomoWaitingForNode: Bool { mihomoState?.ready == true && mihomoState?.selectedID == nil }
    private var mihomoObservedExitIP: String?
    private var mihomoCatalogSignatures: [String: String] = [:]
    private var mihomoCatalogRevision: Data?
    private var hasMihomoRuntime: Bool {
        mihomoState != nil || FileManager.default.fileExists(atPath: HarborProxyAgentConstants.mihomoJournalURL.path)
    }
    private var gatewayBackend: GatewayBackend?
    private var drainingBackends: [GatewayBackend] = []
    private var migrationGateway: HarborAgentGateway?
    private var gatewayHealthPolicy = HarborProxyHealthPolicy()
    private var gatewayRecoveryTask: Task<Void, Never>?
    private var gatewayRecoveryToken = UUID()
    private var networkPathMonitor: NWPathMonitor?
    private var networkOnline = true
    private var warpRegistrationTask: Task<HarborWARPAccount, Error>?
    private var warpRegistrationID: UUID?
    private var vpnGateDownloadCancellation: HarborLatencyCancellation?
    private var vpnGateClassificationCancellation: HarborLatencyCancellation?
    private var vpnGateClassificationTask: Task<Void, Never>?
    private var bootstrapped = false
    private var bootstrapping = false
    private var bootstrapRetryTask: Task<Void, Never>?
    private var bootstrapRetryCount = 0
    /// Bounded, non-sensitive startup tracing for diagnosing fixed-port recovery.
    private func startupTrace(_ stage: String) {
        let note = [
            "stage": stage,
            "time": ISO8601DateFormatter().string(from: .now),
            "selectedNodeAvailable": selectedNode != nil ? "yes" : "no",
            "nodeCount": String(nodes.count),
            "hasRecoveryRecord": HarborSystemProxy.hasBackup ? "yes" : "no",
            "ownsSystemProxy": HarborSystemProxy.isOwned() ? "yes" : "no",
            "hasProcessRecord": FileManager.default.fileExists(atPath: runtimeRecordURL.path) ? "yes" : "no",
            "configuredPort": String(configuredHTTPPort)
        ]
        let value = note.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        try? Data((value + "\n").utf8).write(
            to: root.appendingPathComponent("startup-diagnostics.txt"), options: .atomic
        )
    }
    /// Used to prevent a delayed health probe from updating a newer node.
    private var connectionGeneration: UInt64 = 0
    private var healthTask: Task<Void, Never>?
    private var activeHealthCancellation: HarborLatencyCancellation?
    /// Cheap process-only check, started only while Xray runs. Handles adoption
    /// of a previous process, where Process.terminationHandler is unavailable.
    private var livenessTask: Task<Void, Never>?
    private var intentionallyStoppingCore = false
    private var runtimeRecordURL: URL { root.appendingPathComponent("active-process.json") }
    private var legacyMigrationURL: URL { root.appendingPathComponent("legacy-migration.json") }

    private struct LegacyMigration: Codable {
        let oldPort: Int
        let stagingPort: Int
        let targetPort: Int
        let wasManaged: Bool
    }
    /// Private, local-only Xray warnings. Refreshed for each new Xray process;
    /// never included in the public app logs or remote MCP payloads.
    private var runtimeErrorLogURL: URL { root.appendingPathComponent("xray-runtime-warnings.log") }
    private let maxRuntimeErrorLogBytes: UInt64 = 512 * 1024
    private let retainedRuntimeErrorTailBytes: UInt64 = 64 * 1024
    private let root: URL
    private var appActivationObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var systemProxyMonitor: HarborSystemProxyChangeMonitor?

    private struct RoutingPolicy: Equatable, Sendable {
        let ruleMode: Bool
        let forcedDomains: [String]
        let localHostAddresses: [String: [String]]
        var directDomains: [String] = []
        var directMode = false
        var automaticEnabled = false

        var resident: HarborMihomoResidentPolicy {
            .init(ruleMode: ruleMode, forcedDomains: forcedDomains, localHostAddresses: localHostAddresses,
                  directDomains: directDomains, directMode: directMode, automaticEnabled: automaticEnabled)
        }
        var legacyHostAddresses: [String: [String]] {
            localHostAddresses.mapValues { $0.filter(HarborIPAddress.isLocal) }.filter { !$0.value.isEmpty }
        }
        var localHosts: [String] { legacyHostAddresses.keys.sorted() }

        static func read(mode: HarborProxyRoutingMode, forcedDomains: [String], directDomains: [String],
                         automaticEnabled: Bool) async -> Self {
            await Task.detached(priority: .utility) {
                let file = URL(fileURLWithPath: "/etc/hosts")
                let bytes = (try? FileHandle(forReadingFrom: file)).flatMap { handle -> Data? in
                    defer { try? handle.close() }
                    return try? handle.read(upToCount: 65_536)
                }
                let addresses = bytes.map {
                    HarborProxyDomainRules.localHostAddresses(
                        in: String(decoding: $0, as: UTF8.self), forced: forcedDomains, includePublicAddresses: true)
                } ?? [:]
                return Self(ruleMode: mode == .rules, forcedDomains: forcedDomains,
                            localHostAddresses: addresses, directDomains: directDomains, directMode: mode == .direct, automaticEnabled: automaticEnabled)
            }.value
        }

    }

    private func desiredRoutingPolicy(enableAutomatic: Bool = false) async -> RoutingPolicy {
        await RoutingPolicy.read(mode: routingMode, forcedDomains: forcedProxyDomains,
            directDomains: directProxyDomains,
            automaticEnabled: enableAutomatic || mihomoState?.routingPolicy?.automaticEnabled == true)
    }

    private struct VPNGatePath: Sendable {
        let base: HarborProxyNode?
        var residentRoute: HarborVPNGateResidentRoute {
            base.map(HarborVPNGateResidentRoute.native) ?? .direct
        }
        var probeUnderlay: HarborMihomoProbeConfiguration.Underlay { base.map(HarborMihomoProbeConfiguration.Underlay.native) ?? .direct }
        var id: String { residentRoute.routeID }
        func issue(for relay: HarborProxyNode) -> HarborProxyProbeIssue? {
            guard let base, relay.network.lowercased() == "udp" else { return nil }
            return HarborMihomoCatalog.supportsUDP(through: base) ? nil : .udpUnsupported
        }
    }
    private struct GatewayBackend {
        let nodeID: String
        let endpointSignature: String
        var observedExitIP: String?
        let primary: HarborRuntimeEngineSupervisor.Engine
        let underlay: HarborRuntimeEngineSupervisor.Engine?
        let underlayID: String?
        let warp: HarborWARPProfile?
        let warpExitIP: String?
        let policy: RoutingPolicy
        var nativeUnderlaySignature: String? = nil

        func agentRoute() throws -> HarborProxyAgentRoute {
            let engines = [primary] + (underlay.map { [$0] } ?? [])
            let records = engines.compactMap(\.agentRecord)
            guard records.count == engines.count else { throw HarborProxyError.invalid("代理内核身份未确认") }
            for engine in engines { engine.managedByAgent = true }
            return .init(nodeID: nodeID, endpointSignature: endpointSignature, primaryID: primary.id,
                underlayID: underlay?.id, underlayNodeID: underlayID, warpEndpoint: warp?.endpoint,
                ruleMode: policy.ruleMode, forcedDomains: policy.forcedDomains,
                localHostAddresses: policy.legacyHostAddresses, observedExitIP: observedExitIP, engines: records,
                nativeUnderlaySignature: nativeUnderlaySignature)
        }

        var engineIDs: Set<UUID> {
            Set([primary.id] + (underlay.map { [$0.id] } ?? []))
        }

        var alive: Bool {
            primary.isAlive && primary.configurationUnchanged
                && (underlay.map { $0.isAlive && $0.configurationUnchanged } ?? true)
        }
    }

    var selectedNode: HarborProxyNode? { nodes.first { $0.id == selectedID } }
    var canMaintainResidentProxy: Bool {
        configurationLoaded && (running || bootstrapping || activationInProgress || connectionTransition
                                || shuttingDownConnection)
    }
    var activeNode: HarborProxyNode? { nodes.first { $0.id == activeNodeID } }
    var currentVerifiedExitIP: String? {
        guard running, healthy, let activeNode else { return nil }
        if mihomoState != nil { return mihomoObservedExitIP }
        if HarborIndependentWARP.isBuiltIn(activeNode) { return warpExitIP }
        if let gatewayBackend { return gatewayBackend.observedExitIP }
        return observedExit(for: activeNode)?.ip
    }
    private var activeVPNGateBase: HarborProxyNode?

    func setVPNGateConnectionPreference(_ preference: HarborVPNGateConnectionPreference) {
        guard canRefreshSubscription, !latencyTesting, !exitGeoUpdating, !activationInProgress,
              !connectionTransition, !shuttingDownConnection else { return }
        guard vpnGateConnectionPreference != preference else { return }
        vpnGateConnectionPreference = preference
        persist()
        detail = preference == .currentNode && vpnGateCurrentNodeName == nil
            ? "请先连接一个普通代理节点，再使用这条 VPN Gate 路线" : "VPN Gate 路线已更新"
    }

    var vpnGateCurrentNodeName: String? { currentVPNGateBase?.displayName }

    private var currentVPNGateBase: HarborProxyNode? {
        guard let state = mihomoState, state.ready, let id = state.selectedID else { return nil }
        if activeNode?.protocolName == "openvpn", let base = activeVPNGateBase,
           base.protocolName != "wireguard", state.auxiliaryRouteID == VPNGatePath(base: base).id {
            return base
        }
        let automatic = id == HarborMihomoCatalog.automaticSelectionID
        guard let node = automatic ? automaticMember : activeNode,
              node.protocolName != "openvpn",
              node.protocolName != "wireguard",
              (try? HarborMihomoCatalog.outbound(for: node)) != nil else { return nil }
        let signature = automatic ? mihomoCatalogSignatures[node.id] : state.selectedEndpointSignature
        return signature == node.endpointSignature ? node : nil
    }

    private var preferredVPNGatePath: VPNGatePath? {
        switch vpnGateConnectionPreference {
        case .direct: VPNGatePath(base: nil)
        case .currentNode: currentVPNGateBase.map { VPNGatePath(base: $0) }
        }
    }

    private var vpnGatePathUnavailable: String {
        if activePathUsesWARP {
            return "当前 WARP 连接不支持作为隔离测试的底层。请选择普通节点或直连"
        }
        return "请先连接一个普通代理节点，或将 VPN Gate 路线改为「直连」"
    }

    private var currentVPNGateRouteID: String? {
        guard activeNode?.protocolName == "openvpn" else { return nil }
        if let state = mihomoState { return state.auxiliaryRouteID }
        if let backend = gatewayBackend, let signature = backend.nativeUnderlaySignature,
           let id = backend.underlayID {
            return id == HarborIndependentWARP.nodeID ? "wireguard:" + signature : "underlay:" + id + ":" + signature
        }
        if underlayPort != nil, let vpnGateUnderlayNodeID { return "underlay:" + vpnGateUnderlayNodeID }
        return activeWARPProfile?.routeID ?? "direct"
    }

    private var activePathUsesWARP: Bool {
        guard running else { return false }
        let route = currentVPNGateRouteID ?? ""
        return activeNodeID == HarborIndependentWARP.nodeID || route.hasPrefix("wireguard:") || route.hasPrefix("warp:")
    }

    struct MeasurementScope: Sendable {
        let activeID: String?
        let activeRouteID: String?
        let changedAt: Date
        let preferredVPNGateRouteID: String
        let vpnGateDisplayRouteID: String?
        let ordinaryTarget: String

        func accepts(_ result: HarborProxyProbeResult, for node: HarborProxyNode) -> Bool {
            guard let date = result.effectiveRealCheckedAt, date >= changedAt else { return false }
            guard node.protocolName == "openvpn" else { return result.measurementTarget == ordinaryTarget }
            return result.probeRouteID == preferredVPNGateRouteID
        }

        func accepts(_ result: HarborProxyDownloadObservation, for node: HarborProxyNode) -> Bool {
            result.endpointSignature == node.endpointSignature && result.checkedAt >= changedAt &&
                (node.protocolName != "openvpn" || result.pathID == preferredVPNGateRouteID)
        }

        func verifiedExit(_ exit: HarborProxyExitLocation?, for node: HarborProxyNode,
                          resolvedIP: String?) -> HarborProxyIPLocation? {
            guard let exit, exit.observedAt >= changedAt,
                  node.id != activeID || exit.probeRouteID == activeRouteID else { return nil }
            if node.protocolName == "openvpn", node.id != activeID,
               exit.probeRouteID != preferredVPNGateRouteID { return nil }
            return exit.verifiedLocation(for: node, resolvedServerIP: resolvedIP)
        }
    }

    var measurementScope: MeasurementScope {
        let routeID = preferredVPNGatePath?.id
        return MeasurementScope(activeID: activeNodeID, activeRouteID: currentVPNGateRouteID,
            changedAt: probeNetworkChangedAt, preferredVPNGateRouteID: routeID ?? "underlay:unavailable",
            vpnGateDisplayRouteID: routeID ?? store.lastVPNGateUnderlayProbeRouteID,
            ordinaryTarget: ordinaryProbeTarget.absoluteString)
    }

    func setOrdinaryProbeTarget(_ value: String) throws {
        guard configurationLoaded, !latencyTesting else { throw HarborProxyError.invalid("请先结束当前测速") }
        guard let target = HarborProxyRealPingTarget.validatedHTTPS(value.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw HarborProxyError.invalid("请输入有效的 HTTPS 测速地址") }
        ordinaryProbeTarget = target
        persist()
    }

    func isUsable(_ result: HarborProxyProbeResult, for node: HarborProxyNode) -> Bool {
        result.isUsable() && measurementScope.accepts(result, for: node)
    }

    func isUnavailable(_ result: HarborProxyProbeResult, for node: HarborProxyNode) -> Bool {
        result.isConfirmedUnavailable && measurementScope.accepts(result, for: node)
    }

    var hasImportedWARPProfile: Bool {
        nodes.contains(where: HarborWARPWireGuardProfile.isImportedNode)
    }

    private var canEditInactiveProxyProfiles: Bool {
        mihomoWaitingForNode || (!running && !hasMihomoRuntime)
    }

    /// Only an explicit file import replaces the selected WARP identity.
    /// Existing MASQUE credentials remain in the encrypted settings.
    func importWARPWireGuardProfile() {
        guard configurationLoaded, canEditInactiveProxyProfiles, !busy, !latencyTesting,
              !activationInProgress, !connectionTransition, !shuttingDownConnection else {
            detail = "请先安全断开代理，再导入 WARP WireGuard 配置"
            return
        }
        let panel = NSOpenPanel()
        panel.title = "导入 WARP WireGuard Profile"
        panel.prompt = "导入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 16385), data.count <= 16384,
                  let text = String(data: data, encoding: .utf8) else {
                throw HarborProxyError.invalid("WireGuard Profile 文件无效或超过大小限制")
            }
            let profile = try HarborWARPWireGuardProfile(importing: text)
            let imported = try profile.node()
            guard canEditInactiveProxyProfiles, !activationInProgress, !connectionTransition else {
                throw HarborProxyError.invalid("代理状态已变化，请断开后重新导入")
            }
            nodes.removeAll { $0.id == HarborIndependentWARP.nodeID }
            nodes.append(imported)
            markMihomoCatalogPending()
            store.wireGuardEndpointCandidates = nil
            warpEndpointResults = []
            warpEndpointResultSignature = nil
            probeResults.removeValue(forKey: imported.id)
            nodeExitLocations.removeValue(forKey: imported.id)
            nodeExitNetworkEvidence.removeValue(forKey: imported.id)
            warpExitIP = nil
            persist()
            detail = "已导入 WireGuard 配置，尚未进行真实 WARP 握手验证"
        } catch {
            detail = "WireGuard Profile 导入失败；原配置已保留"
        }
    }

    func useLegacyWARPIdentity() {
        guard configurationLoaded, hasImportedWARPProfile, canEditInactiveProxyProfiles,
              !busy, !latencyTesting, !activationInProgress, !connectionTransition, !shuttingDownConnection else { return }
        // The imported identity is removed only on this explicit user action.
        nodes.removeAll { $0.id == HarborIndependentWARP.nodeID }
        nodes.append(HarborIndependentWARP.node)
        markMihomoCatalogPending()
        store.wireGuardEndpointCandidates = nil
        warpEndpointResults = []
        warpEndpointResultSignature = nil
        probeResults.removeValue(forKey: HarborIndependentWARP.nodeID)
        nodeExitLocations.removeValue(forKey: HarborIndependentWARP.nodeID)
        nodeExitNetworkEvidence.removeValue(forKey: HarborIndependentWARP.nodeID)
        warpExitIP = nil
        persist()
        detail = "已恢复原 WARP MASQUE 配置模式"
    }

    /// Only tests the user's explicit candidates (including the current one).
    /// No discovery requests or profile mutation during measurement.
    func chooseWARPEndpointCandidates() async {
        guard configurationLoaded, mihomoInstalled, !busy, !latencyTesting,
              canEditInactiveProxyProfiles, !activationInProgress, !connectionTransition, !shuttingDownConnection,
              let source = nodes.first(where: HarborWARPWireGuardProfile.isImportedNode),
              let profile = try? HarborWARPWireGuardProfile.decode(node: source) else { return }
        let alert = NSAlert()
        alert.messageText = "WARP Endpoint 手动优选"
        alert.informativeText = "输入已知 Endpoint，使用逗号分隔。含当前 Endpoint 最多 5 个；IPv6 使用 [地址]:端口。只测速，不自动切换。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.stringValue = (store.wireGuardEndpointCandidates ?? [profile.endpointText]).prefix(5).joined(separator: ", ")
        alert.accessoryView = field
        alert.addButton(withTitle: "测试")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn,
              !latencyTesting, !busy, canEditInactiveProxyProfiles,
              !activationInProgress, !connectionTransition, !shuttingDownConnection,
              nodes.first(where: HarborWARPWireGuardProfile.isImportedNode)?.endpointSignature == source.endpointSignature
        else { return }
        let profiles: [HarborWARPWireGuardProfile]
        do { profiles = try profile.endpointCandidates(field.stringValue) }
        catch { detail = "Endpoint 格式无效或超过 5 个，原配置未修改"; return }

        let endpoints = profiles.map(\.endpointText)
        if endpoints == store.wireGuardEndpointCandidates,
           let checked = warpEndpointCheckedAt, checked >= probeNetworkChangedAt,
           (0..<300).contains(Date.now.timeIntervalSince(checked)),
           warpEndpointResultSignature == source.endpointSignature,
           warpEndpointResults.count == endpoints.count {
            latencySummary = "显示最近 5 分钟的 WARP Endpoint 验证结果"
            return
        }
        store.wireGuardEndpointCandidates = endpoints
        warpEndpointResults = []
        warpEndpointResultSignature = nil
        persist()

        let cancellation = HarborLatencyCancellation()
        let epoch = connectionCoordinator.networkEpoch
        latencyCancellation = cancellation
        latencyTesting = true
        latencyStopping = false
        latencyTotal = profiles.count
        latencyCompleted = 0
        latencyBatchIDs = [source.id]
        latencySummary = "正在隔离测试 WARP Endpoint"
        warpEndpointTesting = true
        defer {
            warpEndpointTesting = false
            latencyTesting = false
            latencyStopping = false
            latencyBatchIDs = []
            latencyTestingIDs = []
            latencyCurrentID = nil
            latencyCancellation = nil
        }
        var results: [WARPEndpointResult] = []
        for profile in profiles {
            guard !cancellation.isCancelled, !Task.isCancelled else { break }
            guard let node = try? profile.node(),
                  let batch = await HarborMihomoProbeBatch.start(nodes: [node], root: root,
                    cancellation: cancellation, exposeProxy: true) else { break }
            var latency: Int?
            var failure: String?
            if let port = batch.proxyPort {
                let task = Task { await HarborWARPConnectivity.check(httpPort: port) }
                let observer = cancellation.observe { task.cancel() }
                let verified = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                if let observer { cancellation.removeObserver(observer) }
                if verified.verified {
                    let report = await batch.measure(node, timeoutMilliseconds: 5_000, target: ordinaryProbeTarget)
                    latency = report.milliseconds
                    failure = report.failure
                } else {
                    failure = verified.reason
                }
            }
            guard await batch.close() else {
                latencySummary = "WARP 测速资源尚未完全回收，暂不应用结果"
                return
            }
            guard !cancellation.isCancelled, !Task.isCancelled else { break }
            results.append(.init(endpoint: profile.endpointText, milliseconds: latency, failure: failure))
            latencyCompleted += 1
        }
        guard epoch == connectionCoordinator.networkEpoch,
              nodes.first(where: HarborWARPWireGuardProfile.isImportedNode)?.endpointSignature == source.endpointSignature else {
            latencySummary = "网络或 WARP 配置已变化，测试结果已作废"
            return
        }
        warpEndpointResults = results.sorted {
            ($0.milliseconds ?? Int.max, $0.endpoint) < ($1.milliseconds ?? Int.max, $1.endpoint)
        }
        warpEndpointResultSignature = source.endpointSignature
        warpEndpointCheckedAt = .now
        latencySummary = cancellation.isCancelled ? "WARP Endpoint 测试已取消，保留完成结果"
            : "WARP Endpoint 测试：验证 \(results.count)/\(profiles.count)，通过 \(results.filter { $0.milliseconds != nil }.count)"
    }

    /// Apply only a completed measurement belonging to this identity.
    /// The currently running data plane is never reconfigured by this action.
    func applyWARPEndpoint(_ endpoint: String) {
        guard configurationLoaded, canEditInactiveProxyProfiles, !busy, !latencyTesting,
              !activationInProgress, !connectionTransition, !shuttingDownConnection,
              let index = nodes.firstIndex(where: HarborWARPWireGuardProfile.isImportedNode),
              let checked = warpEndpointCheckedAt, checked >= probeNetworkChangedAt,
              (0..<300).contains(Date.now.timeIntervalSince(checked)),
              nodes[index].endpointSignature == warpEndpointResultSignature,
              warpEndpointResults.contains(where: { $0.endpoint == endpoint && $0.milliseconds != nil }),
              let profile = try? HarborWARPWireGuardProfile.decode(node: nodes[index]),
              let replacement = try? profile.replacingEndpoint(endpoint).node()
        else { detail = "请先断开代理，并使用当前配置重新测试 Endpoint"; return }
        guard replacement.endpointSignature != nodes[index].endpointSignature else { return }
        var updated = nodes[index]
        updated.host = replacement.host
        updated.port = replacement.port
        updated.credential = replacement.credential
        nodes[index] = updated
        markMihomoCatalogPending()
        probeResults.removeValue(forKey: updated.id)
        nodeExitLocations.removeValue(forKey: updated.id)
        nodeExitNetworkEvidence.removeValue(forKey: updated.id)
        warpEndpointResults = []
        warpEndpointResultSignature = nil
        warpExitIP = nil
        persist()
        detail = "WARP Endpoint 已保存，下次连接使用；账号及密钥保持不变"
    }

    /// Enrollment is only used by the explicit legacy MASQUE connection path.
    func createLegacyWARPCredentials() async {
        guard configurationLoaded, canEditInactiveProxyProfiles, !busy, !latencyTesting,
              !activationInProgress, !connectionTransition, !shuttingDownConnection,
              !hasImportedWARPProfile else { return }
        if store.warpAccount != nil { detail = "已有 MASQUE 凭据，未重新注册"; return }
        busy = true
        defer { busy = false }
        do {
            _ = try await ensureWARPAccount(cancellation: HarborLatencyCancellation())
            if store.warpEndpoint == nil { store.warpEndpoint = HarborWARPEndpoint(host: "162.159.198.2") }
            persist()
            detail = "MASQUE 凭据已保存，尚未连接或验证出口"
        } catch { detail = "MASQUE 凭据创建失败：" + error.localizedDescription }
    }

    private func ensureWARPAccount(
        cancellation: HarborLatencyCancellation
    ) async throws -> HarborWARPAccount {
        let epoch = connectionCoordinator.networkEpoch
        guard mihomoInstalled else { throw HarborProxyError.invalid("请从安装包恢复内置 Mihomo 内核") }
        if store.warpAccount == nil {
            detail = "首次准备独立筛选通道，正在生成本机凭据"
            if warpRegistrationTask == nil {
                warpRegistrationID = UUID()
                warpRegistrationTask = Task { try await HarborWARPRegistration.register() }
            }
            guard let task = warpRegistrationTask, let id = warpRegistrationID else { throw CancellationError() }
            defer {
                if warpRegistrationID == id {
                    warpRegistrationTask = nil
                    warpRegistrationID = nil
                }
            }
            let account = try await task.value
            guard !shuttingDownConnection, networkOnline, epoch == connectionCoordinator.networkEpoch else {
                throw CancellationError()
            }
            if store.warpAccount == nil {
                store.warpAccount = account
                persist()
            }
        }
        guard !cancellation.isCancelled, !Task.isCancelled, !shuttingDownConnection,
              networkOnline, epoch == connectionCoordinator.networkEpoch,
              let account = store.warpAccount else { throw CancellationError() }
        try account.validate()
        return account
    }

    private func runningConfigMatches(_ id: String, path: URL?) -> Bool {
        if let state = mihomoState {
            guard state.ready, state.selectedID == id else { return false }
            if id == HarborMihomoCatalog.automaticSelectionID { return state.routingPolicy?.automaticEnabled == true }
            return state.selectedEndpointSignature != nil &&
                nodes.first(where: { $0.id == id })?.endpointSignature == state.selectedEndpointSignature
        }
        if let gatewayBackend {
            return gatewayBackend.nodeID == id && gatewayBackend.primary.configuration == path
                && gatewayBackend.alive && nodes.first(where: { $0.id == id })?.endpointSignature == gatewayBackend.endpointSignature
        }
        guard let node = nodes.first(where: { $0.id == id }),
              let path, let data = try? Data(contentsOf: path) else { return false }
        return HarborIndependentWARP.isBuiltIn(node)
            ? activeWARPProfile.map {
                HarborWARPConfig.matches(configuration: data, profile: $0,
                                        httpPort: gatewayBackend?.primary.port ?? localPort ?? configuredHTTPPort)
              } ?? false
            : node.protocolName == "openvpn"
            ? HarborMihomoConfig.matches(configuration: data, node: node,
                                         underlaySocksPort: underlayPort.map { $0 + 1 },
                                         warpProfile: activeWARPProfile)
            : false
    }

    var switchLogURL: URL { root.appendingPathComponent("proxy-switch-diagnostics.log") }
    private lazy var proxyDiagnostics = HarborProxyDiagnostics(destination: switchLogURL)

    private func reportSwitchFailure(_ id: String, stage: String, message: String, userInitiated: Bool) {
        detail = message
        if userInitiated { lastSwitchFailure = message }
        proxyAudit("switch_failed", nodeID: id, note: "stage=\(stage)")
    }

    /// Structured, bounded audit. Node IDs are hashed; error text, endpoints,
    /// subscription URLs and credentials never enter the journal.
    private func proxyAudit(_ event: String, nodeID: String? = nil, note: String = "",
                            category explicitCategory: HarborProxyErrorCategory? = nil) {
        let marker = nodeID.map { id in
            SHA256.hash(data: Data(id.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
        var fields = HarborProxyDiagnosticEvent.fields(from: note)
        fields["pid"] = String(child?.processIdentifier ?? adoptedPID ?? 0)
        fields["port"] = String(localPort ?? 0)
        let category: HarborProxyErrorCategory?
        if let explicitCategory { category = explicitCategory }
        else {
            switch event {
            case "underlay_listener_failed": category = .underlayUnavailable
            case "health_identity_mismatch", "runtime_config_mismatch", "periodic_identity_mismatch":
                category = .configurationIdentityMismatch
            case "health_failed", "gateway_candidate_failed", "switch_preflight_failed":
                category = .httpsUnreachable
            case "gateway_backend_unavailable", "unexpected_xray_exit", "startup_failed":
                category = .engineStartFailed
            case "gateway_port_migration_failed", "rollback_system_proxy_failed": category = .systemProxyConflict
            case "vpngate_warp_unavailable": category = .warpUnavailable
            case "gateway_recovery_failed", "rollback_failed", "switch_failed": category = .recoveryFailed
            case "old_stop_failed": category = .cleanupFailed
            default: category = nil
            }
        }
        let transaction = connectionCoordinator.current
        let elapsed = transaction.map { value -> Int in
            let parts = value.startedAt.duration(to: .now).components
            return max(0, Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
        }
        proxyDiagnostics.append(HarborProxyDiagnosticEvent(
            event: event, transactionID: transaction?.id, generation: transaction?.generation ?? connectionGeneration,
            engineID: gatewayBackend?.primary.id, nodeHash: marker,
            engineType: gatewayBackend?.primary.kind.rawValue ?? (mihomoState == nil ? nil : "mihomo"),
            connectionState: connectionPhase, networkEpoch: connectionCoordinator.networkEpoch,
            errorCategory: category, failureStage: event.hasSuffix("_failed") || category != nil ? fields["stage"] : nil,
            durationMilliseconds: elapsed,
            retryCount: gatewayHealthPolicy.recoveryAttempts, fields: fields))
    }

    var mihomoInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("mihomo").path)
    }

    func supportsCore(for node: HarborProxyNode) -> Bool {
        availableCores()(node)
    }

    private func availableCores() -> (HarborProxyNode) -> Bool {
        let native = mihomoInstalled
        return { node in
            guard native else { return false }
            if node.protocolName == "openvpn" {
                return (try? HarborNativeOpenVPN.outbound(for: node, name: "check", allowLegacyDefaults: true)) != nil
            }
            return HarborIndependentWARP.isBuiltIn(node) || (try? HarborMihomoCatalog.outbound(for: node)) != nil
        }
    }

    /// Restores the packaged runtime without downloading or changing system proxy.
    func repairBundledMihomo() async {
        guard configurationLoaded, !busy, !latencyTesting, !exitGeoUpdating, !exitGeoCleaningUp,
              !installingCore, !running, child == nil, !connectionTransition, !bootstrapping,
              !HarborSystemProxy.hasBackup,
              !FileManager.default.fileExists(atPath: runtimeRecordURL.path) else {
            detail = "请先清理连接，等后台操作结束后再修复内核"
            return
        }
        await prepareBundledRuntimes(repair: true)
        if !bootstrapped, mihomoInstalled { await bootstrap() }
    }

    private func prepareBundledRuntimes(repair: Bool = false) async {
        guard !busy, !running, !installingCore, !shuttingDownConnection else { return }
        busy = true
        installingCore = true
        if repair { detail = "正在从安装包校验并修复内核" }
        defer {
            busy = false
            installingCore = false
        }
        do {
            try await prepareMihomoFiles(repair: repair)
            if repair { detail = "已修复内置 Mihomo" }
        } catch { detail = error.localizedDescription }
    }

    private func prepareMihomoFiles(repair: Bool = false, retainExecutable: Bool = false) async throws {
        let root = root
        try await Task.detached(priority: .utility) {
            try HarborMihomoInstaller.preparePrivateRoot(root)
            let source = try HarborMihomoInstaller.bundledSource()
            if !retainExecutable, repair || !HarborMihomoInstaller.matchesBundle(at: root, source: source) {
                try HarborMihomoInstaller.installBundled(into: root, source: source)
            }
            try HarborMihomoInstaller.installBundledGeoData(into: root, beside: source, repair: repair)
            try HarborMihomoInstaller.prepareDataDirectory(root: root)
        }.value
    }

    /// Reconcile the persisted ownership snapshot immediately before a node
    /// operation. If another client (for example v2rayN) has replaced every
    /// Harbor listener, discard only Harbor's marker and leave that proxy
    /// untouched. If macOS still points to Harbor, preserve the listener while
    /// the core reloads so network access is never cut mid-switch.
    private func prepareSystemProxyForActivation() async -> Bool? {
        guard HarborSystemProxy.hasBackup else {
            systemManaged = false
            refreshSystemProxyState()
            return false
        }
        if HarborSystemProxy.isOwned() {
            systemManaged = true
            refreshSystemProxyState()
            return true
        }
        if localGateway != nil, !HarborSystemProxy.activeUsesManagedListener {
            // Leave inactive-service records intact. The active service may
            // belong to another application; enable() checks it independently.
            systemManaged = false
            refreshSystemProxyState()
            return false
        }
        do {
            try await HarborSystemProxy.restore()
            systemManaged = false
            refreshSystemProxyState()
            return false
        } catch {
            systemManaged = false
            refreshSystemProxyState()
            detail = "无法核对系统代理状态：" + error.localizedDescription
            return nil
        }
    }

    private func startSystemProxyMonitoring() {
        guard appActivationObserver == nil, wakeObserver == nil, systemProxyMonitor == nil else { return }
        let monitor = HarborSystemProxyChangeMonitor { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshSystemProxyState(synchronizeOwnership: true)
                self?.refreshProbeNetwork()
            }
        }
        monitor.start()
        systemProxyMonitor = monitor
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in self?.updateNetworkAvailability(online) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.codexharbor.proxy.network-path", qos: .utility))
        networkPathMonitor = pathMonitor
        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSystemProxyState(synchronizeOwnership: true)
                if let activeNode = self.activeNode {
                    self.enqueueExitGeoRefresh(for: [activeNode])
                }
                await self.retryDueFailedNodes()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSystemProxyState(synchronizeOwnership: true)
                self.lastActiveHealthCheckAt = nil
                await self.reconcileCoreLiveness()
                if let activeNode = self.activeNode {
                    self.enqueueExitGeoRefresh(for: [activeNode])
                }
                await self.retryDueFailedNodes()
            }
        }
    }

    private func updateNetworkAvailability(_ online: Bool) {
        guard online != networkOnline else { return }
        networkOnline = online
        gatewayHealthPolicy.networkChanged(online: online)
        cancelGatewayRecovery(reset: false)
        activeHealthCancellation?.cancel()
        connectionCoordinator.networkChanged()
        cancelActiveExitClassification()
        gatewayBackend?.observedExitIP = nil
        mihomoObservedExitIP = nil
        warpExitIP = nil
        activationPreflightCancellation?.cancel()
        if configurationLoaded {
            invalidateNetworkMeasurements()
            persist()
        }
        if !online {
            if running || localGateway != nil {
                healthy = false
                checkingConnectivity = false
                connectionPhase = .offline
                status = "网络离线 · 已暂停恢复"
            }
        } else if running {
            healthy = false
            lastActiveHealthCheckAt = nil
            connectionPhase = .degraded
            if gatewayBackend != nil { scheduleGatewayRecovery(.recheck(afterSeconds: 0)) }
        }
        refreshProbeNetwork()
    }

    private func cancelGatewayRecovery(reset: Bool) {
        gatewayRecoveryToken = UUID()
        gatewayRecoveryTask?.cancel()
        gatewayRecoveryTask = nil
        if reset { gatewayHealthPolicy.recordHealthy() }
    }

    private func scheduleGatewayRecovery(_ action: HarborProxyHealthPolicy.Action) {
        guard gatewayRecoveryTask == nil, networkOnline, !shuttingDownConnection,
              let nodeID = activeNodeID, localGateway != nil else { return }
        let delay: Int
        switch action {
        case .none: return
        case .recheck(let seconds), .recover(let seconds), .cooldown(let seconds):
            delay = seconds
        }
        let token = UUID()
        gatewayRecoveryToken = token
        let generation = connectionGeneration
        if case .cooldown = action {
            connectionPhase = .failed
            status = "代理恢复失败 · 退避中"
            detail = "将在 \(delay) 秒后重新尝试当前节点"
        }
        gatewayRecoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.gatewayRecoveryToken == token else { return }
            self.gatewayRecoveryTask = nil
            guard self.networkOnline, !self.shuttingDownConnection, !Task.isCancelled,
                  self.connectionGeneration == generation, self.activeNodeID == nodeID else { return }
            if self.connectionTransition || self.activationInProgress || self.busy || self.checkingConnectivity {
                // Retry only after other operations finish; never enqueue a
                // recovery ahead of a newer explicit user request.
                if !self.connectionCoordinator.hasPending {
                    let deferred: HarborProxyHealthPolicy.Action
                    switch action {
                    case .recheck: deferred = .recheck(afterSeconds: 5)
                    case .recover: deferred = .recover(afterSeconds: 5)
                    case .cooldown: deferred = .cooldown(afterSeconds: 5)
                    case .none: deferred = .none
                    }
                    self.scheduleGatewayRecovery(deferred)
                }
                return
            }
            if case .recheck = action, self.coreProcessAlive {
                await self.verify()
                return
            }
            if case .cooldown = action { self.gatewayHealthPolicy.cooldownElapsed() }
            guard self.gatewayHealthPolicy.beginRecovery() else {
                self.scheduleGatewayRecovery(self.gatewayHealthPolicy.recoveryFailed())
                return
            }
            self.connectionPhase = .recovering
            self.status = "正在恢复当前节点"
            self.proxyAudit("gateway_recovery_started", nodeID: nodeID,
                            note: "attempt=\(self.gatewayHealthPolicy.recoveryAttempts)")
            await self.queueActivation(nodeID, restart: true, userInitiated: false)
            guard !self.shuttingDownConnection, !Task.isCancelled,
                  self.gatewayRecoveryToken == token,
                  self.connectionGeneration == generation,
                  self.activeNodeID == nodeID, !self.healthy else { return }
            self.proxyAudit("gateway_recovery_failed", nodeID: nodeID)
            self.scheduleGatewayRecovery(self.gatewayHealthPolicy.recoveryFailed())
        }
    }

    private func refreshProbeNetwork() {
        guard configurationLoaded, let route = HarborSystemProxy.currentNetworkFingerprintInput() else { return }
        let key = Data(SHA256.hash(data: Data(route.utf8))).base64EncodedString()
        guard store.probeNetworkFingerprint != key else { return }
        if store.probeNetworkFingerprint != nil {
            connectionCoordinator.networkChanged()
            gatewayHealthPolicy.networkChanged(online: networkOnline)
            cancelGatewayRecovery(reset: false)
            cancelActiveExitClassification()
            gatewayBackend?.observedExitIP = nil
            mihomoObservedExitIP = nil
            activeHealthCancellation?.cancel()
            activationPreflightCancellation?.cancel()
            invalidateNetworkMeasurements()
            if running {
                healthy = false
                lastActiveHealthCheckAt = nil
                connectionPhase = networkOnline ? .degraded : .offline
                if gatewayBackend != nil { scheduleGatewayRecovery(.recheck(afterSeconds: 0)) }
            }
        }
        store.probeNetworkFingerprint = key
        persist()
    }

    private func invalidateNetworkMeasurements() {
        probeNetworkChangedAt = .now
        warpEndpointResults = []
        warpEndpointResultSignature = nil
        warpEndpointCheckedAt = nil
        cancelLatencyTests()
        vpnGateDownloadCancellation?.cancel()
        vpnGateClassificationCancellation?.cancel()
        vpnGateClassificationTask?.cancel()
        cancelAllExitGeoWork()
        nodeServerResolvedAt.removeAll()
        scheduleGeoIPRefresh()
    }

    /// SystemConfiguration reads are intentionally centralized here instead
    /// of being repeated from SwiftUI computed properties during every render.
    private func refreshSystemProxyState(synchronizeOwnership: Bool = false) {
        let hasBackup = HarborSystemProxy.hasBackup
        let owned = hasBackup && HarborSystemProxy.isOwned()
        let usesManagedListener = hasBackup && HarborSystemProxy.currentUsesManagedListener
        if synchronizeOwnership {
            systemManaged = owned
            if owned, hasMihomoRuntime, !systemBypassSyncFailed {
                showSystemRoutingConflicts(HarborSystemProxy.activeBypassConflicts(
                    forcedDomains: activePolicy?.forcedDomains ?? forcedProxyDomains))
            } else if !owned {
                systemBypassSyncFailed = false
                showSystemRoutingConflicts([])
            }
        }
        requiresRecovery = HarborProxyRecoveryPolicy.requiresRecovery(
            hasBackup: hasBackup,
            isRunning: running,
            isSystemManaged: systemManaged,
            ownsSystemProxy: owned,
            currentUsesManagedListener: usesManagedListener
        )
        systemProxyDescription = HarborSystemProxy.activeProxyDescription()
    }

    private func restoreFailedSystemProxy(port: Int) async {
        let resident = hasMihomoRuntime
        guard (resident || networkOnline), !healthy, !connectionTransition, !activationInProgress,
              !shuttingDownConnection, HarborSystemProxy.ownedHTTPPort == port else { return }
        connectionTransition = true
        defer {
            connectionTransition = false
            refreshSystemProxyState(synchronizeOwnership: true)
        }
        do {
            let restored = try await (resident ? HarborSystemProxy.restoreDeadManagedListener(port)
                                               : HarborSystemProxy.restoreFailedListener(port))
            if restored {
                detail = "当前代理不可用，已恢复原 macOS 网络设置"
                proxyAudit("system_proxy_restored_on_failure", nodeID: activeNodeID)
            }
        } catch {
            detail = "当前代理不可用，系统代理恢复失败：" + error.localizedDescription
            proxyAudit("system_proxy_restore_failed", nodeID: activeNodeID, note: "code=\((error as NSError).code)")
        }
    }

    private init() {
        NSLog("HarborProxy lifecycle: manager init")
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexHarbor/NetworkProxy", isDirectory: true)
        self.root = root
        persistence = HarborProxyStateFile(
            url: root.appendingPathComponent("proxy-settings-v2.enc"), emptyState: HarborProxyState(),
            legacyState: HarborProxyKeychain.loadLegacy, keyProvider: HarborProxyKeychain.encryptionKey
        )
    }

    func retryConfigurationLoad() async {
        bootstrapRetryCount = 0
        await bootstrap(retryConfiguration: true)
        await refreshCommunitySourcesIfNeeded()
    }

    func bootstrap(retryConfiguration: Bool = false) async {
        guard !bootstrapped, !bootstrapping, !quittingApplication, !shuttingDownConnection,
              retryConfiguration || configurationLoadError == nil else { return }
        NSLog("HarborProxy lifecycle: bootstrap entered")
        bootstrapping = true
        connectionPhase = .preparing
        status = "正在启动 Mihomo"
        detail = status
        defer {
            bootstrapping = false
            scheduleSubscriptionRefresh()
            scheduleAutomaticLatency()
        }
        startSystemProxyMonitoring()
        refreshSystemProxyState(synchronizeOwnership: true)
        let probeRoot = root
        var resident: HarborProxyAgentSnapshot?
        refreshLoginServiceStatus()
        if (FileManager.default.fileExists(atPath: HarborProxyAgentConstants.journalURL.path)
            || FileManager.default.fileExists(atPath: HarborProxyAgentConstants.mihomoJournalURL.path))
            && !HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) {
            do {
                resident = try await HarborProxyAgentClient.shared.inspect()
                bootstrapRetryCount = 0
            }
            catch {
                connectionPhase = .recovering
                detail = "正在确认独立代理服务，暂缓清理运行记录：" + error.localizedDescription
                proxyAudit("resident_startup_unavailable", note: "code=\((error as NSError).code)")
                if let port = HarborSystemProxy.ownedHTTPPort,
                   !portListening(port) || !portListening(port + 1) {
                    await restoreFailedSystemProxy(port: port)
                }
                switch error {
                case is HarborProxyAgentTransport.Failure,
                     HarborProxyAgentClient.Failure.remote("AGENT_STARTING"),
                     HarborProxyAgentClient.Failure.registrationFailed:
                    scheduleBootstrapRetry()
                default:
                    connectionPhase = .failed
                    configurationLoadError = detail
                }
                return
            }
        }
        var protectedPaths = Set((resident?.engines ?? []).flatMap { [$0.configurationPath, $0.directoryPath] })
        for id in (resident?.pendingLaunchPorts ?? [:]).keys {
            let file = probeRoot.appendingPathComponent("probe-runtime-\(id.uuidString).json")
            protectedPaths.insert(file.path)
            protectedPaths.insert(file.deletingPathExtension().appendingPathExtension("data").path)
        }
        await HarborWARPTunnel.cleanupOrphans(root: probeRoot, protectedPaths: protectedPaths)
        await HarborProbeFiles.cleanOrphans(root: probeRoot, protectedPaths: protectedPaths)
        if !configurationLoaded {
            configurationLoadError = nil
            do {
                let state = try await persistence.load()
                store = state
                nodes = state.nodes
                nodeServerLocations = state.nodeServerLocations ?? [:]
                nodeNetworkEvidence = state.nodeNetworkEvidence ?? [:]
                nodeServerResolvedAt = state.nodeServerResolvedAt ?? [:]
                nodeExitLocations = state.nodeExitLocations ?? [:]
                nodeExitNetworkEvidence = state.nodeExitNetworkEvidence ?? [:]
                probeResults = state.probeResults ?? [:]
                if store.lastVPNGateUnderlayProbeRouteID == nil {
                    store.lastVPNGateUnderlayProbeRouteID = nodes.lazy
                        .filter { $0.security.hasPrefix("vpngate-") }
                        .compactMap { self.probeResults[$0.id] }
                        .filter { $0.probeRouteID?.hasPrefix("underlay:") == true }
                        .max { ($0.effectiveRealCheckedAt ?? .distantPast) < ($1.effectiveRealCheckedAt ?? .distantPast) }?.probeRouteID
                }
                downloadResults = state.downloadResults ?? [:]
                subscriptions = state.subscriptions
                subscriptionUpdatedAt = state.subscriptionUpdatedAt ?? [:]
                subscriptionAutoRefresh = state.subscriptionAutoRefresh ?? true
                scheduledLatencyEnabled = state.scheduledLatencyEnabled == true
                latencyAfterSubscriptionRefresh = state.latencyAfterSubscriptionRefresh == true
                if let last = state.lastScheduledLatencyAt, last > .now { store.lastScheduledLatencyAt = .now }
                probeLimits = (state.probeLimits ?? HarborProxyProbeLimits()).bounded()
                probeNetworkChangedAt = state.probeNetworkChangedAt ?? .distantPast
                vpnGateUnderlayNodeID = state.vpnGateUnderlayNodeID
                vpnGateConnectionPreference = state.vpnGateFetchThroughCurrentProxy == true
                    ? .currentNode : (state.vpnGateConnectionPreference ?? .direct)
                if let url = state.ordinaryProbeURL.flatMap(HarborProxyRealPingTarget.validatedHTTPS) {
                    ordinaryProbeTarget = url
                }
                routingMode = state.routingMode ?? (state.routingRules ? .rules : .global)
                autoManageSystemProxy = state.autoManageSystemProxy ?? false
                resumeNativeSelectionOnLaunch = state.resumeNativeSelectionOnLaunch == true
                switchMode = state.switchMode ?? .immediate
                automaticScope = state.automaticScope ?? .all
                configuredHTTPPort = (try? HarborProxyPortPolicy.validate(
                    httpPort: state.httpListenPort ?? HarborProxyPortPolicy.defaultHTTPPort
                )) ?? HarborProxyPortPolicy.defaultHTTPPort
                forcedProxyDomains = (try? HarborProxyDomainRules.normalized(
                    state.forcedProxyDomains ?? HarborProxyDomainRules.defaults
                )) ?? HarborProxyDomainRules.defaults
                directProxyDomains = (try? HarborProxyDomainRules.normalized(state.directProxyDomains ?? [])) ?? []
                let favorites = favoriteNodeIDs
                let distinct = HarborProxyNodeDeduplication.coalesce(
                    nodes, withinSubscriptions: true
                ) { node in
                    if node.id == selectedID { return 8 }
                    if node.id == vpnGateUnderlayNodeID { return 4 }
                    if favorites.contains(node.id) { return 2 }
                    return probeResults[node.id]?.succeeded == true ? 1 : 0
                }
                let removedDuplicates = distinct.nodes.count < nodes.count
                if removedDuplicates {
                    mergeDuplicateMetadata(distinct.replacementIDs, keeping: distinct.nodes)
                    nodes = distinct.nodes
                }
                // Built-in WARP requires no subscriptions and is not auto-selected.
                nodes.removeAll {
                    $0.id == HarborIndependentWARP.nodeID &&
                    !HarborIndependentWARP.isBuiltIn($0)
                }
                if !nodes.contains(where: HarborIndependentWARP.isBuiltIn) {
                    nodes.append(HarborIndependentWARP.node)
                }
                configurationLoaded = true
                refreshProbeNetwork()
                var namesChanged = false
                for subscription in subscriptions {
                    namesChanged = refreshAutomaticNames(for: subscription.id) || namesChanged
                }
                if namesChanged || removedDuplicates { persist() }
            } catch let error as HarborProxyError {
                configurationLoadError = error.localizedDescription
                return
            } catch {
                configurationLoadError = "代理配置暂时无法读取，原文件已保留。"
                return
            }
        }
        startSystemProxyMonitoring()
        refreshSystemProxyState(synchronizeOwnership: true)
        startupTrace("bootstrap-entered")
        guard !shuttingDownConnection else { return }
        if priorMihomoStage.exists || hasMihomoRuntime || HarborSystemProxy.hasBackup ||
            FileManager.default.fileExists(atPath: runtimeRecordURL.path) ||
            FileManager.default.fileExists(atPath: legacyMigrationURL.path) ||
            resident.map({ !$0.gateways.isEmpty || !$0.engines.isEmpty || !($0.pendingLaunchPorts ?? [:]).isEmpty }) == true {
            detail = "正在关闭上次留下的代理"
            connectionTransition = true
            let released = await releaseOwnedProxy(recovered: resident)
            connectionTransition = false
            guard released else {
                connectionPhase = .failed
                scheduleBootstrapRetry()
                return
            }
        }

        guard !shuttingDownConnection else { return }
        await prepareBundledRuntimes()
        guard !shuttingDownConnection else { return }
        selectedID = nil
        pruneRetiredProfiles(keeping: [vpnGateUnderlayNodeID])
        do {
            guard mihomoInstalled else { throw HarborProxyError.invalid("Mihomo 内核或地区资源未就绪") }
            let agent = try await HarborProxyAgentClient.shared.ensureMihomoAgent(requiringIdleStart: true)
            guard !shuttingDownConnection else { return }
            guard agent.gateways.isEmpty, agent.engines.isEmpty,
                  (agent.pendingLaunchPorts ?? [:]).isEmpty, agent.mihomoResident == nil else {
                throw HarborProxyError.invalid("上一次运行尚未清理")
            }
            let policy = await desiredRoutingPolicy()
            guard !shuttingDownConnection else { return }
            _ = try await startMihomo(policy: policy, selectedID: nil)
            startLivenessMonitoring()
            bootstrapped = true
            bootstrapRetryCount = 0
            startupTrace("mihomo-ready")
            if resumeNativeSelectionOnLaunch, !activationInProgress,
               let saved = store.lastNativeSelection,
               nodes.contains(where: { $0.id == saved.nodeID && $0.endpointSignature == saved.endpointSignature &&
                   HarborMihomoCatalog.permitsAutomaticProbes(protocolName: $0.protocolName) }) {
                await queueActivation(saved.nodeID, restart: false, userInitiated: false)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !shuttingDownConnection else { return }
            connectionPhase = .failed
            status = "Mihomo 启动失败"
            detail = error.localizedDescription
            switch error {
            case is HarborProxyAgentTransport.Failure,
                 HarborProxyAgentClient.Failure.remote("AGENT_STARTING"),
                 HarborProxyAgentClient.Failure.registrationFailed:
                scheduleBootstrapRetry()
            default: break
            }
        }
        scheduleGeoIPRefresh()
        scheduleLegacyRealPingRetest()
    }

    private func scheduleBootstrapRetry() {
        guard bootstrapRetryTask == nil, !shuttingDownConnection else { return }
        guard bootstrapRetryCount < 10 else {
            connectionPhase = .failed
            configurationLoadError = "代理服务多次未响应，请重新读取代理配置。"
            return
        }
        bootstrapRetryCount += 1
        let delay = min(8, bootstrapRetryCount)
        bootstrapRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.bootstrapRetryTask = nil
            guard !self.shuttingDownConnection else { return }
            await self.bootstrap()
        }
    }

    private func residentBackend(_ route: HarborProxyAgentRoute) -> GatewayBackend? {
        guard let primary = runtimeSupervisor.engine(route.primaryID) else { return nil }
        let base = route.underlayID.flatMap { runtimeSupervisor.engine($0) }
        guard route.underlayID == nil || base != nil else { return nil }
        let warp = route.warpEndpoint.flatMap { endpoint in
            store.warpAccount.map { HarborWARPProfile(account: $0, endpoint: endpoint) }
        }
        return GatewayBackend(nodeID: route.nodeID, endpointSignature: route.endpointSignature,
            observedExitIP: route.observedExitIP, primary: primary, underlay: base,
            underlayID: route.underlayNodeID, warp: warp,
            warpExitIP: route.nodeID == HarborIndependentWARP.nodeID ? route.observedExitIP : nil,
            policy: RoutingPolicy(ruleMode: route.ruleMode, forcedDomains: route.forcedDomains,
                                  localHostAddresses: route.localHostAddresses),
            nativeUnderlaySignature: route.nativeUnderlaySignature)
    }

    // MARK: - Network Proxy 3.0 resident data plane

    /// Only the Agent's actual selection may update the visible runtime.
    private func adoptMihomoState(_ state: HarborMihomoResidentSnapshot) {
        let previous = mihomoState
        if state.catalogRevision != mihomoCatalogRevision {
            mihomoCatalogSignatures.removeAll()
            mihomoCatalogRevision = state.catalogRevision
        }
        mihomoState = state
        if previous?.ready != true, state.ready {
            residentCatalogPending = true
            catalogRetryAfter = .now
        }
        if automaticMemberID != state.automaticNodeID { automaticMemberID = state.automaticNodeID }
        if automaticCandidateCount != state.automaticCandidateCount { automaticCandidateCount = state.automaticCandidateCount }
        let changed = previous?.pid != state.pid || previous?.selectedID != state.selectedID ||
            previous?.selectedEndpointSignature != state.selectedEndpointSignature || previous?.ready != state.ready ||
            previous?.auxiliaryRouteID != state.auxiliaryRouteID ||
            previous?.automaticNodeID != state.automaticNodeID
        running = true // A retained recovery record still needs explicit stop.
        if let port = state.httpPort {
            localPort = port
            configuredHTTPPort = port
        }
        if let policy = state.routingPolicy {
            activePolicy = RoutingPolicy(ruleMode: policy.ruleMode, forcedDomains: policy.forcedDomains,
                                         localHostAddresses: policy.localHostAddresses, directDomains: policy.directDomains ?? [],
                                         directMode: policy.directMode == true, automaticEnabled: policy.automaticEnabled == true)
        } else {
            activePolicy = nil
        }
        if state.ready {
            activeNodeID = state.selectedID
            if let id = state.selectedID, nodes.contains(where: { $0.id == id }) { selectedID = id }
        }
        if changed || !state.ready || state.selectedID.map({ !runningConfigMatches($0, path: nil) }) == true {
            if changed {
                connectionGeneration &+= 1
                mihomoObservedExitIP = nil
                warpExitIP = nil
                activeHealthCancellation?.cancel()
                cancelActiveExitClassification()
                lastSuccessfulHealthCheckAt = nil
            }
            healthy = false
            residentConnectivitySummary = nil
            checkingConnectivity = false
            lastActiveHealthCheckAt = nil
            if mihomoWaitingForNode {
                connectionPhase = .stopped
                status = "Mihomo 就绪"
                detail = "请选择节点连接"
            } else {
                connectionPhase = networkOnline ? (state.ready ? .degraded : .recovering) : .offline
                status = state.ready ? "节点已切换 · 待网络验证" : "常驻内核正在恢复"
                detail = state.recoveryError == nil ? status : "常驻内核恢复未确认，请检查连接或安全停止"
            }
            if state.recoveryError == "RESIDENT_RESTART_LIMIT" {
                connectionPhase = .failed
                status = "自动重启已暂停"
                detail = "常驻内核已达到重启上限，请清理连接后重新启用"
            }
        }
        refreshSystemProxyState(synchronizeOwnership: true)
    }

    private func nativeCatalog(excluding removedIDs: Set<String> = [], hostOverrides: [String: [String]]? = nil)
        async throws -> (nodes: [HarborProxyNode], signatures: [String: String], requestedAutomaticIDs: [String]?) {
        let source = nodes
        let port = localPort ?? configuredHTTPPort
        let hosts = hostOverrides ?? activePolicy?.localHostAddresses ?? [:]
        let scope = automaticScope
        let favorites = scope == .favorites ? favoriteNodeIDs : []
        return try await Task.detached(priority: .utility) {
            let supported = source.filter {
                !removedIDs.contains($0.id) &&
                    !HarborGatewayConfiguration.conflictsWithLocalListener(host: $0.host, port: $0.port,
                        httpPort: port, hosts: hosts) && (try? HarborMihomoCatalog.outbound(for: $0)) != nil
            }
            guard supported.count <= 10000 else {
                throw HarborProxyError.invalid("原生节点目录超过常驻核心上限")
            }
            let bytes = try JSONEncoder().encode(supported)
            // Leave room for the RPC envelope and routing policy.
            guard bytes.count < HarborProxyCatalogTransfer.totalLimit - 65536 else {
                throw HarborProxyError.invalid("原生节点目录超过分片传输总量上限，未修改当前连接")
            }
            let signatures = Dictionary(supported.map { ($0.id, $0.endpointSignature) },
                uniquingKeysWith: { first, _ in first })
            let requestedIDs = scope == .all ? nil : Array(supported.lazy.filter {
                scope.includes($0, favorites: favorites) &&
                    HarborMihomoCatalog.permitsAutomaticProbes(protocolName: $0.protocolName)
            }.prefix(HarborMihomoCatalog.automaticCandidateLimit).map(\.id))
            return (supported, signatures, requestedIDs)
        }.value
    }

    private func rememberMihomoCatalog(_ signatures: [String: String], state: HarborMihomoResidentSnapshot) {
        mihomoCatalogSignatures = signatures
        if let id = state.selectedID {
            // The Agent deliberately retains the old active endpoint on a
            // subscription update, even if the incoming node uses the same ID.
            mihomoCatalogSignatures[id] = state.selectedEndpointSignature
        }
        mihomoCatalogRevision = state.catalogRevision
    }

    @discardableResult
    private func synchronizeMihomoCatalog(excluding removedIDs: Set<String> = [],
                                         requireAutomaticCandidates: Bool = false) async throws -> HarborMihomoResidentSnapshot {
        guard mihomoState?.ready == true, !shuttingDownConnection else {
            throw HarborProxyError.invalid("常驻代理尚未就绪")
        }
        let previousTransition = connectionTransition
        connectionTransition = true
        defer { connectionTransition = previousTransition }
        let change = catalogChange
        let catalog = try await nativeCatalog(excluding: removedIDs)
        guard !shuttingDownConnection, mihomoState?.ready == true else { throw CancellationError() }
        if requireAutomaticCandidates, catalog.requestedAutomaticIDs?.isEmpty == true {
            throw HarborProxyError.invalid("所选范围没有可参与自动选点的节点")
        }
        let state = try await HarborProxyAgentClient.shared.updateMihomo(
            nodes: catalog.nodes, requestedAutomaticIDs: catalog.requestedAutomaticIDs)
        adoptMihomoState(state)
        guard state.requestedAutomaticIDs == catalog.requestedAutomaticIDs else {
            throw HarborProxyError.invalid("后台服务未确认自动选点范围")
        }
        rememberMihomoCatalog(catalog.signatures, state: state)
        if removedIDs.isEmpty, change == catalogChange { residentCatalogPending = false }
        return state
    }

    private func markMihomoCatalogPending() {
        catalogChange &+= 1
        if hasMihomoRuntime {
            residentCatalogPending = true
            catalogRetryAfter = .now
        }
    }

    private func applyPendingMihomoCatalog() async {
        guard configurationLoaded, residentCatalogPending, mihomoState?.ready == true, !busy,
              !activationInProgress, !connectionTransition, !shuttingDownConnection,
              .now >= catalogRetryAfter else { return }
        catalogRetryAfter = .now + .seconds(10)
        do { _ = try await synchronizeMihomoCatalog() }
        catch { proxyAudit("resident_catalog_pending") }
    }

    private func startMihomo(policy: RoutingPolicy, selectedID: String?,
                             auxiliaryNode: HarborProxyNode? = nil,
                             relayRoute: HarborVPNGateResidentRoute? = nil,
                             transactionValid: () -> Bool = { true }) async throws -> HarborMihomoResidentSnapshot {
        let port = configuredHTTPPort
        guard !portListening(port), !portListening(port + 1),
              !HarborSystemProxy.referencesListener(port) else {
            throw HarborProxyError.invalid("固定代理端口正在使用")
        }
        guard let controlPort = (19400...19599).first(where: {
            $0 != port && $0 != port + 1 && !portListening($0)
        }) else { throw HarborProxyError.invalid("没有可用的本地控制端口") }
        let change = catalogChange
        let catalog = try await nativeCatalog(hostOverrides: policy.localHostAddresses)
        guard !shuttingDownConnection, transactionValid() else { throw CancellationError() }
        let profiles = catalog.nodes + (auxiliaryNode.map { [$0] } ?? [])
        connectionPhase = .preparing
        let state = try await HarborProxyAgentClient.shared.startMihomo(nodes: profiles,
            selectedID: selectedID, httpPort: port, controllerPort: controlPort, ruleMode: policy.ruleMode,
            forcedDomains: policy.forcedDomains, localHostAddresses: policy.localHostAddresses,
            relayRoute: relayRoute, resumeAtLogin: false, directDomains: policy.directDomains,
            directMode: policy.directMode, requestedAutomaticIDs: catalog.requestedAutomaticIDs)
        adoptMihomoState(state)
        guard state.requestedAutomaticIDs == catalog.requestedAutomaticIDs else {
            throw HarborProxyError.invalid("后台服务未确认自动选点范围")
        }
        rememberMihomoCatalog(catalog.signatures, state: state)
        if change == catalogChange { residentCatalogPending = false }
        return state
    }

    private func activateMihomo(_ node: HarborProxyNode?, policy: RoutingPolicy, userInitiated: Bool,
                                transactionValid: () -> Bool,
                                relayRoute: HarborVPNGateResidentRoute? = nil) async {
        let client = HarborProxyAgentClient.shared
        let id = node?.id ?? HarborMihomoCatalog.automaticSelectionID
        let signature = node?.endpointSignature
        let compatibility = node.map { (try? HarborMihomoCatalog.outbound(for: $0)) == nil } ?? false
        let closeOld = switchMode == .immediate
        do {
            let state: HarborMihomoResidentSnapshot
            if hasMihomoRuntime {
                guard let existing = mihomoState, existing.ready, !existing.operationInProgress else {
                    reportSwitchFailure(id, stage: "resident_readiness", message: "常驻代理尚未就绪，请稍后重试",
                                        userInitiated: userInitiated)
                    return
                }
                if node == nil {
                    // Publish the current catalog before opening the native group.
                    _ = try await synchronizeMihomoCatalog(requireAutomaticCandidates: true)
                    guard transactionValid() else { return }
                }
                if activePolicy != policy || node == nil {
                    let applied = try await client.updateMihomoRouting(policy: policy.resident)
                    adoptMihomoState(applied)
                    guard transactionValid() else { return }
                }
                if existing.selectedID == id && existing.selectedEndpointSignature != signature {
                    detail = "当前节点配置已变化，请先切换其他节点或断开后重新连接"
                    return
                }
                if let node, !compatibility, existing.selectedID != id,
                   mihomoCatalogSignatures[id] != node.endpointSignature {
                    _ = try await synchronizeMihomoCatalog()
                }
                guard transactionValid() else { return }
                if !compatibility, mihomoState?.selectedID == id &&
                    mihomoState?.selectedEndpointSignature == signature, let existing = mihomoState {
                    state = existing
                } else {
                    let reply: HarborProxyAgentReply
                    if compatibility, let node {
                        reply = try await client.selectMihomoCompatibility(node: node, closeOld: closeOld, relayRoute: relayRoute)
                    } else {
                        reply = try await client.selectMihomo(id: id, closeOld: closeOld)
                    }
                    guard let actual = reply.snapshot?.mihomoResident else {
                        throw HarborProxyAgentClient.Failure.invalidReply
                    }
                    // A newer click may have arrived while XPC was in flight.
                    // Publish the actual runtime, not the obsolete requested ID.
                    adoptMihomoState(actual)
                    guard reply.selectionSuperseded != true, actual.ready,
                          actual.selectedID == id,
                          actual.selectedEndpointSignature == signature,
                          actual.auxiliaryRouteID == relayRoute?.routeID else {
                        throw HarborProxyAgentClient.Failure.invalidReply
                    }
                    state = actual
                }
            } else {
                guard await prepareSystemProxyForActivation() != nil, transactionValid() else { return }
                let port = configuredHTTPPort
                // A dead previous listener can leave an owned macOS snapshot.
                // Restore only Harbor's own settings before starting a new core.
                if HarborSystemProxy.ownedHTTPPort == port,
                   !portListening(port), !portListening(port + 1) {
                    try await HarborSystemProxy.restore()
                    refreshSystemProxyState(synchronizeOwnership: true)
                }
                guard transactionValid() else { return }
                if compatibility && relayRoute == nil {
                    throw HarborProxyError.invalid("当前兼容节点无法无损转换")
                }
                state = try await startMihomo(policy: policy, selectedID: id,
                    auxiliaryNode: compatibility ? node : nil, relayRoute: relayRoute, transactionValid: transactionValid)
            }
            adoptMihomoState(state)
            guard runningConfigMatches(id, path: nil), state.auxiliaryRouteID == relayRoute?.routeID else {
                throw HarborProxyAgentClient.Failure.invalidReply
            }
            switch relayRoute {
            case .native(let base): activeVPNGateBase = base
            default: activeVPNGateBase = nil
            }
            proxyAudit("switch_committed", nodeID: id, note: "stage=resident_selection")
            startLivenessMonitoring()
            guard transactionValid() else { return }
            if autoManageSystemProxy && !systemManaged {
                await applySystemProxy(policy: policy)
            }
            guard transactionValid() else { return }
            store.lastNativeSelection = node.flatMap { candidate in
                guard relayRoute == nil, HarborMihomoCatalog.permitsAutomaticProbes(protocolName: candidate.protocolName)
                else { return nil }
                return SavedNativeSelection(nodeID: candidate.id, endpointSignature: candidate.endpointSignature)
            }
            persist()
            scheduleMihomoHealth(interactive: userInitiated)
        } catch {
            // A timeout is not evidence that a mutation did not occur.
            if let snapshot = try? await client.inspect(), let actual = snapshot.mihomoResident {
                adoptMihomoState(actual)
                startLivenessMonitoring()
                if transactionValid() { scheduleMihomoHealth(interactive: false) }
            } else if hasMihomoRuntime {
                running = true
                healthy = false
                connectionPhase = .recovering
                startLivenessMonitoring()
            }
            if transactionValid() {
                if !running { connectionPhase = .failed }
                reportSwitchFailure(id, stage: "resident_selection", message: "切换未确认 · " + error.localizedDescription,
                                    userInitiated: userInitiated)
            }
        }
    }

    private func scheduleMihomoHealth(interactive: Bool) {
        healthTask?.cancel()
        activeHealthCancellation?.cancel()
        guard let state = mihomoState, state.ready, state.selectedID != nil, let port = state.httpPort,
              networkOnline, !shuttingDownConnection else { return }
        let generation = connectionGeneration
        checkingConnectivity = true
        healthTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.connectionGeneration == generation else { return }
            await self.finishMihomoHealth(port: port, generation: generation, interactive: interactive,
                                          cancellation: HarborLatencyCancellation())
        }
    }

    /// Test actual HTTP and SOCKS entry traffic, not merely a listener or a
    /// Provider delay response. The verification host is forced through the selector.
    private func finishMihomoHealth(port: Int, generation: UInt64, interactive: Bool,
                                    cancellation: HarborLatencyCancellation) async {
        guard generation == connectionGeneration, networkOnline, !shuttingDownConnection,
              let id = mihomoState?.selectedID, runningConfigMatches(id, path: nil) else {
            checkingConnectivity = false
            return
        }
        activeHealthCancellation = cancellation
        let epoch = connectionCoordinator.networkEpoch
        defer {
            if activeHealthCancellation === cancellation {
                activeHealthCancellation = nil
                if generation == connectionGeneration { checkingConnectivity = false }
            }
        }
        let targets = [HarborNodeLatencyTester.openVPNVerificationURL, URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!]
        let isOpenVPN = activeNode?.protocolName == "openvpn"
        var warmed = true
        if isOpenVPN && !healthy {
            connectionPhase = .validating
            status = "VPN Gate 节点已选中 · 隧道握手中"
            detail = "正在等待 OpenVPN 建立隧道"
            proxyAudit("vpngate_warmup_started", nodeID: id, note: "stage=handshake")
            let deadline = ContinuousClock.now + .seconds(32)
            var attempt = 0
            warmed = false
            while ContinuousClock.now < deadline {
                guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
                      activeNodeID == id, !Task.isCancelled, !cancellation.isCancelled,
                      networkOnline, !shuttingDownConnection else { return }
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let seconds = min(12, max(1, Int(remaining.seconds)))
                attempt += 1
                warmed = await gatewayAnyHTTPSProbe(port: port, socks: false, targets: targets,
                    timeout: seconds, cancellation: cancellation)
                guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
                      activeNodeID == id, !Task.isCancelled, !cancellation.isCancelled else { return }
                proxyAudit("vpngate_warmup_attempt", nodeID: id,
                           note: "stage=handshake attempt=\(attempt) passed=\(warmed)")
                if warmed { break }
                if ContinuousClock.now >= deadline { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            proxyAudit(warmed ? "vpngate_warmup_passed" : "vpngate_warmup_failed",
                       nodeID: id, note: "stage=handshake attempt=\(attempt)")
        }
        guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
              !Task.isCancelled, !cancellation.isCancelled, activeNodeID == id else { return }
        var httpOK = false
        var socksOK = false
        if warmed {
            let timeout = isOpenVPN ? 12 : 5
            async let http = gatewayAnyHTTPSProbe(port: port, socks: false, targets: targets, timeout: timeout, cancellation: cancellation)
            async let socks = gatewayAnyHTTPSProbe(port: port + 1, socks: true, targets: targets, timeout: timeout, cancellation: cancellation)
            (httpOK, socksOK) = await (http, socks)
        }
        let importedWARP = activeNode.map { HarborWARPWireGuardProfile.isImportedNode($0) || HarborIndependentWARP.isBuiltIn($0) } == true
        let warpReport = importedWARP && httpOK && socksOK && !Task.isCancelled && !cancellation.isCancelled
            ? await HarborWARPConnectivity.check(httpPort: port) : nil
        guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
              !Task.isCancelled, !cancellation.isCancelled, !shuttingDownConnection,
              localPort == port, activeNodeID == id, networkOnline else { return }
        lastActiveHealthCheckAt = .now
        let ready = (try? await HarborProxyAgentClient.shared.inspect())?.mihomoResident
        guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
              !Task.isCancelled, !cancellation.isCancelled, !shuttingDownConnection else { return }
        if let ready { adoptMihomoState(ready) }
        guard generation == connectionGeneration else { return }
        let httpStatus = httpOK ? "HTTP 可达" : "HTTP 未通过"
        let socksStatus = socksOK ? "SOCKS5 可达" : "SOCKS5 未通过"
        residentConnectivitySummary = ready?.ready == true
            ? "\(httpStatus) · \(socksStatus)" : "常驻代理状态未确认"
        healthy = ready?.ready == true && runningConfigMatches(id, path: nil) && httpOK && socksOK
            && (!importedWARP || warpReport?.verified == true)
        if importedWARP {
            warpExitIP = healthy ? warpReport?.exitIP : nil
            mihomoObservedExitIP = warpExitIP
        }
        checkingConnectivity = false
        if healthy {
            gatewayHealthPolicy.recordHealthy()
            lastSuccessfulHealthCheckAt = .now
            connectionPhase = .connected
            status = "已连接"
            detail = importedWARP ? "WARP WireGuard 已验证 · HTTP \(port) / SOCKS5 \(port + 1)"
                : "Mihomo 常驻 · HTTP \(port) / SOCKS5 \(port + 1)"
            proxyAudit("resident_health_passed", nodeID: id, note: "stage=data_plane passed=true")
            scheduleActiveExitClassification()
        } else {
            connectionPhase = .degraded
            status = isOpenVPN && !warmed ? "VPN Gate 隧道未连通" : "节点已选中 · 连通性未通过"
            detail = isOpenVPN && !warmed ? "OpenVPN 预热窗口内未收到有效代理响应；请查看诊断日志"
                : residentConnectivitySummary ?? "尚未确认代理出网"
            proxyAudit("resident_health_failed", nodeID: id,
                       note: "stage=\(warmed ? "data_plane" : "handshake") passed=false code=\(httpOK ? 1 : 0)\(socksOK ? 1 : 0)",
                       category: .httpsUnreachable)
        }
    }

    private func reconcileMihomoLiveness() async {
        let generation = connectionGeneration
        let snapshot = try? await HarborProxyAgentClient.shared.inspect()
        guard generation == connectionGeneration, !connectionTransition, !activationInProgress,
              !shuttingDownConnection else { return }
        if let state = snapshot?.mihomoResident {
            let previousGeneration = connectionGeneration
            adoptMihomoState(state)
            if state.ready {
                if connectionGeneration != previousGeneration { scheduleMihomoHealth(interactive: false) }
                await applyPendingMihomoCatalog()
            } else if let port = state.httpPort, state.recoveryError != nil {
                await restoreFailedSystemProxy(port: port)
            }
        } else {
            healthy = false
            checkingConnectivity = false
            connectionPhase = .recovering
            status = "常驻服务状态未确认"
            if let port = localPort, !portListening(port) || !portListening(port + 1) {
                await restoreFailedSystemProxy(port: port)
            }
        }
    }

    private func stopMihomoCore() async -> Bool {
        healthTask?.cancel()
        activeHealthCancellation?.cancel()
        do {
            let snapshot = try await HarborProxyAgentClient.shared.inspect()
            if let state = snapshot.mihomoResident {
                guard let port = state.httpPort, !HarborSystemProxy.referencesListener(port) else {
                    throw HarborProxyError.invalid("系统代理仍引用当前入口，保留内核")
                }
                try await HarborProxyAgentClient.shared.stopMihomo()
            }
            guard !FileManager.default.fileExists(atPath: HarborProxyAgentConstants.mihomoJournalURL.path) else {
                throw HarborProxyError.invalid("常驻运行记录尚未释放")
            }
        } catch {
            detail = "常驻核心停止未确认：" + error.localizedDescription
            return false
        }
        connectionGeneration &+= 1
        livenessTask?.cancel()
        livenessTask = nil
        healthTask = nil
        mihomoState = nil
        residentCatalogPending = false
        residentConnectivitySummary = nil
        automaticMemberID = nil
        automaticCandidateCount = nil
        mihomoObservedExitIP = nil
        mihomoCatalogSignatures.removeAll()
        mihomoCatalogRevision = nil
        activePolicy = nil
        localPort = nil
        activeNodeID = nil
        activeVPNGateBase = nil
        running = false
        healthy = false
        checkingConnectivity = false
        status = "已关闭"
        if !quittingApplication { HarborProxyAgentClient.shared.disconnect() }
        return true
    }

    private func adoptResidentProxy(_ snapshot: HarborProxyAgentSnapshot) -> Bool {
        guard let entry = snapshot.gateways.first(where: { $0.port == HarborSystemProxy.ownedHTTPPort })
                ?? snapshot.gateways.first(where: { $0.port == configuredHTTPPort })
                ?? snapshot.gateways.first,
              let gateway = try? HarborAgentGateway(httpPort: entry.port) else { return false }
        gateway.refresh(snapshot)
        localGateway = gateway
        localPort = entry.port
        configuredHTTPPort = entry.port
        if let other = snapshot.gateways.first(where: { $0.port != entry.port }),
           let extra = try? HarborAgentGateway(httpPort: other.port) {
            extra.refresh(snapshot)
            migrationGateway = extra
            if let route = other.route, route.primaryID != entry.route?.primaryID {
                if let backend = residentBackend(route), !drainingBackends.contains(where: { $0.primary.id == backend.primary.id }) {
                    drainingBackends.append(backend)
                }
            }
        }
        gatewayBackend = entry.route.flatMap { residentBackend($0) }
        if entry.route != nil && gatewayBackend == nil { return false }
        drainingBackends.removeAll { $0.primary.id == gatewayBackend?.primary.id }
        running = gatewayBackend != nil
        if let backend = gatewayBackend {
            let matches = nodes.contains { $0.id == backend.nodeID && $0.endpointSignature == backend.endpointSignature }
            activeNodeID = matches ? backend.nodeID : nil
            configPath = backend.primary.configuration
            underlayConfigPath = backend.underlay?.configuration
            underlayPort = backend.underlay?.port
            activeWARPProfile = backend.warp
            activePolicy = backend.policy
            vpnGateUnderlayNodeID = backend.underlayID
            healthy = matches && backend.alive && entry.healthy && entry.ready
                && entry.routingBackendID == backend.primary.id
            lastSuccessfulHealthCheckAt = healthy ? entry.lastHealth : nil
            lastActiveHealthCheckAt = entry.lastHealth
            warpExitIP = healthy ? backend.warpExitIP : nil
        } else { healthy = false }
        connectionGeneration &+= 1
        connectionPhase = running ? (healthy ? .connected : .degraded) : .stopped
        status = healthy ? "已连接" : "独立代理入口已保留"
        detail = "已核对独立代理服务 HTTP 127.0.0.1:\(entry.port)"
        refreshSystemProxyState(synchronizeOwnership: true)
        return true
    }

    /// Legacy OpenVPN failures lacked a record of whether the relay was
    /// tested directly or through a working underlay. Clear those verdicts
    /// once on upgrade; do not launch an unrequested network sweep.
    private func scheduleLegacyRealPingRetest() {
        guard store.realPingMethodVersion != 4 else { return }
        for node in nodes where !node.subscriptionID.isEmpty {
            if store.realPingMethodVersion == 3 {
                guard node.protocolName == "openvpn",
                      probeResults[node.id]?.succeeded != true else { continue }
            } else if store.realPingMethodVersion == 2 && node.protocolName != "openvpn" {
                continue
            }
            guard let previous = probeResults[node.id] else { continue }
            probeResults[node.id] = HarborProxyProbeResult(
                milliseconds: nil, checkedAt: previous.checkedAt, realTested: false
            )
        }
        store.realPingMethodVersion = 4
        persist()
    }

    /// Prefer the last exit IP observed through this exact node's isolated
    /// SOCKS outbound. Stale data remains visible while it refreshes in the
    /// background; changed endpoints and server IPs invalidate it immediately.
    func exitLocation(for node: HarborProxyNode) -> HarborProxyIPLocation? {
        measurementScope.verifiedExit(nodeExitLocations[node.id], for: node, resolvedIP: entranceLocation(for: node)?.ip)
    }

    func serverLocation(for node: HarborProxyNode) -> HarborProxyIPLocation? {
        exitLocation(for: node) ?? entranceLocation(for: node)
    }

    func entranceLocation(for node: HarborProxyNode) -> HarborProxyIPLocation? {
        nodeServerLocations[node.host.lowercased()]
    }

    func observedExit(for node: HarborProxyNode) -> HarborProxyIPLocation? {
        if mihomoState != nil, node.id == activeNodeID {
            guard healthy, let ip = mihomoObservedExitIP,
                  nodeExitLocations[node.id]?.location.ip == ip else { return nil }
        }
        guard let observation = nodeExitLocations[node.id],
              node.id != activeNodeID || observation.probeRouteID == currentVPNGateRouteID else { return nil }
        return observation.observedLocation(for: node, resolvedServerIP: entranceLocation(for: node)?.ip)
    }

    func networkEvidence(for node: HarborProxyNode) -> HarborProxyNetworkEvidence? {
        guard node.protocolName == "openvpn", let evidence = nodeNetworkEvidence[node.host],
              evidence.isFresh() else { return nil }
        return evidence
    }

    /// Exit network classification is intentionally separate from entry
    /// screening. An observed IP is required; subscription remarks or the
    /// VPN Gate publisher country cannot populate this field.
    func exitNetworkEvidence(for node: HarborProxyNode) -> HarborProxyNetworkEvidence? {
        let ip = HarborIndependentWARP.isBuiltIn(node) && node.id == activeNodeID
            ? warpExitIP : observedExit(for: node)?.ip
        guard let ip, let evidence = nodeExitNetworkEvidence[node.id], evidence.isFresh(),
              let evidenceIP = evidence.observedIP, HarborIPAddress.equivalent(ip, evidenceIP) else { return nil }
        if node.id == activeNodeID {
            guard healthy, evidence.networkEpoch == connectionCoordinator.networkEpoch,
                  evidence.probeRouteID == activeExitEvidenceRouteID else { return nil }
        }
        return evidence
    }

    private var activeExitEvidenceRouteID: String? {
        activeWARPProfile?.routeID ?? currentVPNGateRouteID
    }

    private func cancelActiveExitClassification() {
        exitObservationCancellation?.cancel()
        exitObservationTask?.cancel()
        exitObservationCancellation = nil
        exitObservationTask = nil
        exitClassificationCancellation?.cancel()
        exitClassificationTask?.cancel()
        exitClassificationCancellation = nil
        exitClassificationTask = nil
        exitClassificationKey = nil
    }

    private func scheduleActiveExitClassification() {
        guard networkOnline, running, healthy, !shuttingDownConnection,
              let node = activeNode, let port = localPort else { return }
        let isWarp = HarborIndependentWARP.isBuiltIn(node)
        if mihomoState != nil, mihomoObservedExitIP == nil {
            observeActiveGatewayExit(node: node, port: port, backendID: nil)
            return
        }
        if !isWarp, let backend = gatewayBackend, backend.observedExitIP == nil {
            observeActiveGatewayExit(node: node, port: port, backendID: backend.primary.id)
            return
        }
        let ip = isWarp ? warpExitIP : (gatewayBackend?.observedExitIP ?? observedExit(for: node)?.ip)
        guard let ip, HarborNodeGeoIPResolver.isPublic(ip) else { return }
        let epoch = connectionCoordinator.networkEpoch
        let generation = connectionGeneration
        let route = activeExitEvidenceRouteID
        let key = "\(generation):\(epoch):\(node.id):\(ip)"
        if exitNetworkEvidence(for: node) != nil || exitClassificationKey == key { return }
        cancelActiveExitClassification()
        // Classification can reuse evidence for the same explicit IP, but
        // the per-node association remains scoped to this observed route.
        if let existing = nodeExitNetworkEvidence.values.first(where: {
            $0.isFresh() && $0.observedIP.map { HarborIPAddress.equivalent($0, ip) } == true
        }) {
            nodeExitNetworkEvidence[node.id] = HarborProxyNetworkEvidence(
                kind: existing.kind, isp: existing.isp, checkedAt: existing.checkedAt,
                sources: existing.sources, confidence: existing.confidence, countryCode: existing.countryCode,
                observedIP: ip, networkEpoch: epoch, probeRouteID: route)
            persist()
            return
        }
        let cancellation = HarborLatencyCancellation()
        exitClassificationCancellation = cancellation
        exitClassificationKey = key
        exitClassificationTask = Task(priority: .utility) { [weak self] in
            let evidence = await HarborVPNGateNetworkClassifier.lookup(ip: ip, proxyPort: port,
                    cancellation: cancellation, networkEpoch: epoch, probeRouteID: route)
            guard let self, self.exitClassificationCancellation === cancellation else { return }
            defer {
                self.exitClassificationCancellation = nil
                self.exitClassificationTask = nil
                self.exitClassificationKey = nil
            }
            guard !cancellation.isCancelled, !Task.isCancelled, self.running, self.healthy,
                  self.connectionGeneration == generation, self.connectionCoordinator.networkEpoch == epoch,
                  self.activeNodeID == node.id, let evidence else { return }
            let actual = self.currentVerifiedExitIP
            guard let actual, HarborIPAddress.equivalent(actual, ip) else { return }
            self.nodeExitNetworkEvidence[node.id] = evidence
            self.persist()
        }
    }

    /// Ordinary connections become usable before optional IP services answer.
    /// Record their result only for the exact live route tested.
    private func observeActiveGatewayExit(node: HarborProxyNode, port: Int, backendID: UUID?) {
        let residentPID = backendID == nil ? mihomoState?.pid : nil
        guard exitObservationTask == nil, backendID != nil || residentPID != nil else { return }
        let cancellation = HarborLatencyCancellation()
        exitObservationCancellation = cancellation
        let generation = connectionGeneration
        let epoch = connectionCoordinator.networkEpoch
        exitObservationTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if self.exitObservationCancellation === cancellation {
                    self.exitObservationCancellation = nil
                    self.exitObservationTask = nil
                }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !cancellation.isCancelled && !self.shuttingDownConnection
                    && self.healthy && self.connectionGeneration == generation
                    && self.connectionCoordinator.networkEpoch == epoch && self.localPort == port
                    && self.activeNodeID == node.id
                    && (backendID.map { self.gatewayBackend?.primary.id == $0 } ??
                        (self.mihomoState?.pid == residentPID && self.runningConfigMatches(node.id, path: nil)))
            }
            guard let ip = await self.gatewayObservedExit(socksPort: port + 1, cancellation: cancellation,
                                                          priority: .geoIP),
                  isCurrent() else { return }
            if let backendID {
                guard (try? await HarborProxyAgentClient.shared.call(.recordExit(port: port, backendID: backendID, ip: ip))) != nil,
                      isCurrent() else { return }
                self.gatewayBackend?.observedExitIP = ip
            } else {
                self.mihomoObservedExitIP = ip
            }
            let existing = self.nodeExitLocations[node.id]?.location
            let measured = existing.flatMap { $0.ip == ip ? $0 : nil }
                ?? HarborProxyIPLocation(ip: ip, countryCode: "ZZ")
            self.nodeExitLocations[node.id] = HarborProxyExitLocation(
                location: measured, endpointSignature: node.endpointSignature,
                resolvedServerIP: self.entranceLocation(for: node)?.ip, probeRouteID: self.currentVPNGateRouteID)
            self.persist()
            self.exitObservationTask = nil
            self.exitObservationCancellation = nil
            self.scheduleActiveExitClassification()
        }
    }

    /// Resolve a bounded set of server addresses without keeping the workspace busy.
    /// VPN Gate advertises its origin, so it does not consume this provider's quota.
    private func scheduleGeoIPRefresh() {
        geoRefreshTask?.cancel()
        guard configurationLoaded else { return }
        let groups = Dictionary(grouping: nodes.filter {
            $0.protocolName != "openvpn" && !HarborIndependentWARP.isBuiltIn($0)
        }) { $0.host.lowercased() }
        let currentHosts = Set(groups.keys)
        nodeServerResolvedAt = nodeServerResolvedAt.filter { currentHosts.contains($0.key) }
        let locations = nodeServerLocations.filter { currentHosts.contains($0.key) }
        if locations.count != nodeServerLocations.count { nodeServerLocations = locations }
        let gateHosts = Set(nodes.lazy.filter { $0.protocolName == "openvpn" }.map(\.host))
        let evidence = nodeNetworkEvidence.filter { gateHosts.contains($0.key) }
        if evidence.count != nodeNetworkEvidence.count { nodeNetworkEvidence = evidence }
        let activeHost = activeNode?.host.lowercased()
        let now = Date.now
        let candidates = currentHosts.filter { host in
            guard !host.isEmpty else { return false }
            let cacheInterval = locations[host]?.countryIsFresh(now: now) == true
                ? HarborProxyGeoIPPolicy.serverDNSCacheInterval : 5 * 60
            return nodeServerResolvedAt[host].map { now.timeIntervalSince($0) >= cacheInterval } ?? true
        }.sorted { lhs, rhs in
            if lhs == activeHost || rhs == activeHost { return lhs == activeHost && rhs != activeHost }
            let left = nodeServerResolvedAt[lhs] ?? .distantPast
            let right = nodeServerResolvedAt[rhs] ?? .distantPast
            return left == right ? lhs < rhs : left < right
        }.prefix(24)
        guard !candidates.isEmpty else { return }
        geoRefreshTask = Task(priority: .utility) { [weak self] in
            var byIP = [String: String]()
            for location in locations.values where location.countryIsFresh(now: now) {
                if let country = location.verifiedCountryCode { byIP[location.ip] = country }
            }
            var failedIPs = Set<String>()
            var renamed = Set<String>()
            var changed = false
            let deadline = ContinuousClock.now + .seconds(90)
            for host in candidates {
                guard !Task.isCancelled, ContinuousClock.now < deadline, let self else { break }
                let result = await HarborNodeGeoIPResolver.resolvedIP(for: host)
                guard !Task.isCancelled else { break }
                self.nodeServerResolvedAt[host] = .now
                changed = true
                guard let resolvedIP = result, let profiles = groups[host] else { continue }
                if let existing = self.nodeServerLocations[host],
                   existing.matches(resolvedIP), existing.countryIsFresh() { continue }
                if let existing = self.nodeServerLocations[host], !existing.matches(resolvedIP) {
                    self.nodeServerLocations.removeValue(forKey: host)
                    for node in profiles {
                        self.probeResults.removeValue(forKey: node.id)
                        self.nodeExitLocations.removeValue(forKey: node.id)
                    }
                    renamed.formUnion(profiles.map(\.subscriptionID).filter { !$0.isEmpty })
                }
                var country = byIP[resolvedIP]
                if country == nil && !failedIPs.contains(resolvedIP) {
                    country = await HarborNodeGeoIPResolver.countryCode(
                        for: resolvedIP, proxyPort: self.running && self.healthy ? self.localPort : nil)
                    if let country { byIP[resolvedIP] = country }
                    else { failedIPs.insert(resolvedIP) }
                    try? await Task.sleep(for: .milliseconds(1100))
                }
                guard !Task.isCancelled, let country else { continue }
                self.nodeServerLocations[host] = HarborProxyIPLocation(ip: resolvedIP, countryCode: country)
                renamed.formUnion(profiles.map(\.subscriptionID).filter { !$0.isEmpty })
            }
            guard !Task.isCancelled, changed, let self else { return }
            for id in renamed { self.refreshAutomaticNames(for: id) }
            self.persist()
        }
    }

    private func persist() {
        guard configurationLoaded else { return }
        store.nodes = nodes
        if let endpoints = store.warpProbeEndpoints {
            let validIDs = Set(nodes.map(\.id))
            store.warpProbeEndpoints = endpoints.filter { validIDs.contains($0.key) }
        }
        store.nodeServerLocations = nodeServerLocations
        store.nodeNetworkEvidence = nodeNetworkEvidence
        store.nodeServerResolvedAt = nodeServerResolvedAt
        store.nodeExitLocations = nodeExitLocations
        let validNodeIDs = Set(nodes.map(\.id))
        nodeExitNetworkEvidence = nodeExitNetworkEvidence.filter { validNodeIDs.contains($0.key) }
        store.nodeExitNetworkEvidence = nodeExitNetworkEvidence
        store.probeResults = probeResults
        store.downloadResults = downloadResults.filter { validNodeIDs.contains($0.key) }
        store.subscriptions = subscriptions
        store.selectedID = nil
        store.vpnGateUnderlayNodeID = vpnGateUnderlayNodeID
        store.vpnGateConnectionPreference = vpnGateConnectionPreference
        store.vpnGateFetchThroughCurrentProxy = nil
        store.ordinaryProbeURL = ordinaryProbeTarget.absoluteString
        store.routingRules = routingMode == .rules
        store.routingMode = routingMode
        store.forcedProxyDomains = forcedProxyDomains
        store.directProxyDomains = directProxyDomains
        store.httpListenPort = configuredHTTPPort
        store.autoManageSystemProxy = autoManageSystemProxy
        store.resumeConnectionOnLaunch = false
        store.resumeNativeSelectionOnLaunch = resumeNativeSelectionOnLaunch
        store.connectionIntentActive = false
        store.keepProxyOnGUIQuit = false
        store.switchMode = switchMode
        store.automaticScope = automaticScope
        store.subscriptionUpdatedAt = subscriptionUpdatedAt
        store.subscriptionAutoRefresh = subscriptionAutoRefresh
        store.scheduledLatencyEnabled = scheduledLatencyEnabled
        store.latencyAfterSubscriptionRefresh = latencyAfterSubscriptionRefresh
        store.probeLimits = probeLimits
        store.probeNetworkChangedAt = probeNetworkChangedAt
        persistenceGeneration += 1
        pendingSave = (store, persistenceGeneration)
        guard persistenceTask == nil else { return }
        persistenceTask = Task { [weak self] in
            guard let self else { return }
            defer { persistenceTask = nil }
            while let next = pendingSave {
                pendingSave = nil
                do {
                    try await persistence.save(next.state, generation: next.generation)
                    configurationSaveError = nil
                } catch {
                    configurationSaveError = "代理配置未能保存，原文件已保留。"
                }
            }
        }
    }

    func retryConfigurationSave() {
        persist()
    }

    func setSwitchMode(_ mode: HarborProxySwitchMode) {
        guard configurationLoaded else { return }
        switchMode = mode
        persist()
    }

    func setResumeNativeSelectionOnLaunch(_ enabled: Bool) {
        guard configurationLoaded else { return }
        resumeNativeSelectionOnLaunch = enabled
        persist()
    }

    var canChangeLoginService: Bool {
        !running && !busy && !bootstrapping && !activationInProgress && !connectionTransition
            && !shuttingDownConnection && !loginServiceChanging && !latencyTesting
            && !runtimeSupervisor.hasEngines && !hasMihomoRuntime && !HarborSystemProxy.hasBackup
    }

    func refreshLoginServiceStatus() {
        loginServiceDescription = HarborProxyAgentClient.shared.loginServiceDescription
        loginServiceEnabled = HarborProxyAgentClient.shared.isLoginServiceEnabled
        guiLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    func configureLoginService(_ enabled: Bool) async {
        guard canChangeLoginService else {
            detail = "请先正常断开代理并恢复系统代理，再修改后台服务授权"
            return
        }
        loginServiceChanging = true
        connectionTransition = true
        defer {
            connectionTransition = false
            loginServiceChanging = false
            refreshLoginServiceStatus()
        }
        do {
            try await HarborProxyAgentClient.shared.setLoginServiceEnabled(enabled)
            detail = enabled ? "后台服务已授权" : "后台服务已取消授权"
            if enabled && !bootstrapped {
                Task { [weak self] in await self?.bootstrap() }
            }
        } catch {
            detail = "后台服务设置未完成：" + error.localizedDescription
        }
    }

    func openLoginItemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func configureGUILogin(_ enabled: Bool) async {
        guard !loginServiceChanging else { return }
        loginServiceChanging = true
        defer {
            loginServiceChanging = false
            refreshLoginServiceStatus()
        }
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try await SMAppService.mainApp.unregister()
            }
        } catch {
            detail = "主界面登录启动设置未完成：" + error.localizedDescription
        }
    }


    func flushConfigurationBeforeQuit() async {
        // Saving can be waiting on Keychain. Give disk writes a short window
        // after network recovery without holding the app open for approval.
        let deadline = ContinuousClock.now + .seconds(1)
        while persistenceTask != nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Explicit listener-port change. Never switch to a free fallback port.
    /// When macOS proxy was managed, restore it before stopping the old Xray,
    /// then enable it only after the new listener passes the proxy health probe.
    func updateHTTPPort(_ requestedPort: Int) async throws {
        let port = try HarborProxyPortPolicy.validate(httpPort: requestedPort)
        guard configurationLoaded, !busy, !latencyTesting, !installingCore, !requiresRecovery,
              !connectionTransition, !activationInProgress, !shuttingDownConnection else {
            throw HarborProxyError.invalid("当前有其他代理操作或系统代理待恢复，请完成后再更改端口")
        }
        guard port != configuredHTTPPort else { return }
        guard !portListening(port), !portListening(port + 1) else {
            throw HarborProxyError.invalid("端口 \(port) 或 \(port + 1) 已被占用，请选择其他端口；原有连接不会中断")
        }

        guard running, let activeNodeID else {
            guard !running else { throw HarborProxyError.invalid("无法识别当前运行的节点") }
            configuredHTTPPort = port
            persist()
            detail = "监听端口已设为 HTTP \(port) / SOCKS5 \(port + 1)，下次连接生效"
            return
        }
        _ = activeNodeID
        throw HarborProxyError.invalid("请先安全停止代理，再修改固定监听端口")
    }

    func updateDomainRules(forced: [String], direct: [String]) async throws {
        let nextForced = try HarborProxyDomainRules.normalized(forced)
        let nextDirect = try HarborProxyDomainRules.normalized(direct)
        try await applyRouting(forced: nextForced, direct: nextDirect)
    }

    /// Read legacy v2rayN profiles without replacing the packaged engine.
    func migrateV2rayN() async {
        guard configurationLoaded, !busy, !running, !latencyTesting, !connectionTransition,
              !shuttingDownConnection, child == nil, !HarborSystemProxy.hasBackup else {
            detail = "检测到正在运行或待清理的代理，请先关闭代理再导入"
            return
        }
        busy = true
        defer { busy = false }
        let source = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/v2rayN")
        do {
            let imported = try await Task.detached(priority: .utility) { try HarborV2rayNReader.read(at: source) }.value
            try Task.checkCancellation()
            guard !shuttingDownConnection else { throw CancellationError() }
            guard !imported.nodes.isEmpty else { throw HarborProxyError.invalid("没有可迁移的受支持节点") }
            let merged = HarborProxyImportMerger.merge(
                currentNodes: nodes, currentSubscriptions: subscriptions,
                selectedID: selectedID, imported: imported
            )
            try validateCatalogSize(nodes: merged.nodes.count, subscriptions: merged.subscriptions.count)
            nodes = merged.nodes
            subscriptions = merged.subscriptions
            selectedID = merged.selectedID
            scheduleGeoIPRefresh()
            persist()
            detail = "迁移成功：\(imported.nodes.count) 个节点、\(imported.subscriptions.count) 条订阅；\(imported.unsupportedCount) 条非支持类型未导入。原 v2rayN 配置未修改。"
        } catch { detail = "迁移失败：" + error.localizedDescription }
    }

    private func validateCatalogSize(nodes nodeCount: Int, subscriptions subscriptionCount: Int) throws {
        // Existing catalogs above the limits can still be refreshed or reduced.
        guard nodeCount <= max(nodes.count, 12_000), subscriptionCount <= max(subscriptions.count, 200) else {
            throw HarborProxyError.invalid("节点或订阅已达本机上限，请先移除不需要的订阅或节点")
        }
    }

    @discardableResult
    func addLinks(_ value: String) async -> Bool {
        guard configurationLoaded, !busy, !connectionTransition, !shuttingDownConnection,
              value.utf8.count <= 2_000_000 else {
            detail = "请等待当前操作结束；单次导入内容不能超过 2 MB"
            return false
        }
        busy = true
        defer { busy = false }
        let existing = nodes
        let (parsed, additions) = await Task.detached(priority: .utility) {
            let parsed = HarborProxyLinks.parseReport(value)
            return (parsed, HarborProxyNodeDeduplication.newNodes(parsed.nodes, excluding: existing))
        }.value
        guard !Task.isCancelled, !shuttingDownConnection else { return false }
        let duplicates = parsed.nodes.count - additions.count
        guard !parsed.nodes.isEmpty else { detail = "未找到有效节点链接"; return false }
        guard !additions.isEmpty else {
            detail = "节点已存在，已跳过 \(duplicates) 个重复节点"
            return false
        }
        do { try validateCatalogSize(nodes: nodes.count + additions.count, subscriptions: subscriptions.count) }
        catch { detail = error.localizedDescription; return false }
        nodes += additions
        markMihomoCatalogPending()
        if selectedID == nil { selectedID = additions[0].id }
        scheduleGeoIPRefresh()
        persist()
        detail = "已导入 \(additions.count) 个节点"
            + (duplicates > 0 ? "；已跳过 \(duplicates) 个重复节点" : "")
            + (parsed.rejected > 0 ? "；已跳过 \(parsed.rejected) 条无效或超出限制的配置" : "")
        return true
    }

    func addSubscription(name: String, url: String) -> Bool {
        guard configurationLoaded, !busy, !connectionTransition, !shuttingDownConnection else {
            detail = "请等待当前代理操作结束后再添加订阅"
            return false
        }
        do {
            try validateCatalogSize(nodes: nodes.count, subscriptions: subscriptions.count + 1)
            let subscription = try HarborProxySubscription(name: name, url: url)
                .updated(name: name, url: url)
            subscriptions.append(subscription)
            scheduleSubscriptionRefresh()
            persist()
            detail = "已添加订阅「\(subscription.name)」"
            return true
        } catch {
            detail = error.localizedDescription
            return false
        }
    }

    /// Rename-only saves immediately. A changed HTTPS address is fetched and
    /// validated before committing either the URL or its new node collection.
    /// Commit the URL and its nodes together after successful validation.
    @discardableResult
    func updateSubscription(_ id: String, name: String, url: String) async -> Bool {
        guard canRefreshSubscription else {
            detail = "请等待当前代理操作结束后编辑订阅"
            return false
        }
        guard let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            detail = "订阅已不存在"
            return false
        }
        do {
            let original = subscriptions[index]
            var updated = try original.updated(name: name, url: url)
            guard updated.url != original.url else {
                subscriptions[index] = updated
                persist()
                detail = "订阅「\(updated.name)」名称已保存，节点无需更新"
                return true
            }
            guard let sourceURL = URL(string: updated.url) else {
                throw HarborProxyError.invalid("订阅地址无效")
            }
            refreshingSubscriptionID = id
            defer { finishSubscriptionRefresh() }
            detail = "正在获取新订阅并校验节点…"
            do {
                let incoming = try await downloadSubscriptionNodes(from: sourceURL, id: id)
                try Task.checkCancellation()
                guard !shuttingDownConnection, let current = subscriptions.firstIndex(where: { $0.id == id && $0.url == original.url })
                else { throw CancellationError() }
                let update = try applySubscriptionNodes(incoming.nodes, id: id)
                rememberVPNGateFeed(incoming.vpnGateReceipt, for: id)
                subscriptionRetryAfter.removeValue(forKey: id)
                updated.usage = incoming.usage
                subscriptions[current] = updated
                refreshAutomaticNames(for: id)
                let refreshed = nodes.filter { $0.subscriptionID == id }
                let testCount = refreshed.filter { probeResults[$0.id]?.realTested != true }.count
                scheduleGeoIPRefresh()
                persist()
                detail = "订阅「\(updated.name)」已保存并更新 \(update.count) 个节点；待测速 \(testCount) 个"
                    + update.duplicateSummary + incoming.rejectedSummary +
                    (update.retainedActive
                        ? "；原连接保持运行，请手动选择新节点"
                        : "；不会自动切换当前连接")
                enqueueSubscriptionLatency(update.probeIDs)
                await synchronizeAfterSubscriptionRefresh()
                return true
            } catch {
                subscriptionRetryAfter[id] = .now.addingTimeInterval(900)
                detail = "新链接更新失败，原链接和节点均已保留：" + error.localizedDescription
                return false
            }
        } catch {
            detail = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func renameNode(_ id: String, to rawName: String) -> Bool {
        guard configurationLoaded, let index = nodes.firstIndex(where: { $0.id == id }) else {
            detail = "节点已不存在，请刷新订阅"
            return false
        }
        do {
            nodes[index].customName = try HarborProxyNodeNaming.customName(
                rawName, sourceName: nodes[index].name
            )
            persist()
            detail = "节点已重命名为「\(nodes[index].displayName)」"
            return true
        } catch {
            detail = error.localizedDescription
            return false
        }
    }

    func restoreNodeName(_ id: String) {
        guard configurationLoaded, let index = nodes.firstIndex(where: { $0.id == id }),
              nodes[index].customName != nil else { return }
        nodes[index].customName = nil
        persist()
        detail = nodes[index].automaticName == nil
            ? "已恢复订阅名称「\(nodes[index].name)」"
            : "已恢复自动名称「\(nodes[index].displayName)」"
    }
    @discardableResult
    func removeSubscription(_ id: String) async -> Bool {
        guard canRefreshSubscription else {
            detail = "请等待当前操作结束后再删除订阅"
            return false
        }
        guard let subscription = subscriptions.first(where: { $0.id == id }) else { return false }
        let matching = nodes.filter { $0.subscriptionID == id }
        if matching.contains(where: { isInUse($0.id) }) {
            detail = "正在使用此订阅节点，请先清理代理再删除订阅"
            return false
        }
        let removedIDs = Set(matching.map(\.id))
        if mihomoState?.routingPolicy?.automaticEnabled == true {
            do {
                _ = try await synchronizeMihomoCatalog(excluding: removedIDs)
            } catch {
                detail = "当前自动组选点目录未确认更新，订阅保留"
                return false
            }
        }
        subscriptions.removeAll { $0.id == id }
        pendingSubscriptionProbeIDs.subtract(removedIDs)
        nodes.removeAll { removedIDs.contains($0.id) }
        markMihomoCatalogPending()
        scheduleGeoIPRefresh()
        for nodeID in removedIDs {
            probeResults.removeValue(forKey: nodeID)
            nodeExitLocations.removeValue(forKey: nodeID)
            exitGeoFailureCounts.removeValue(forKey: nodeID)
            exitGeoAttemptedAt.removeValue(forKey: nodeID)
            exitGeoPendingIDs.remove(nodeID)
        }
        subscriptionUpdatedAt.removeValue(forKey: id)
        subscriptionRetryAfter.removeValue(forKey: id)
        rememberVPNGateFeed(nil, for: id)
        scheduleSubscriptionRefresh()
        if let selectedID, removedIDs.contains(selectedID) {
            self.selectedID = nodes.first?.id
        }
        persist()
        detail = "已删除订阅「\(subscription.name)」及其 \(matching.count) 个节点"
        return true
    }

    @discardableResult
    private func refreshSubscription(_ id: String, vpnGatePath: VPNGatePath? = nil) async -> Bool {
        guard canRefreshSubscription,
              let subscription = subscriptions.first(where: { $0.id == id }),
              let url = URL(string: subscription.url) else { return false }
        refreshingSubscriptionID = id
        defer { finishSubscriptionRefresh() }
        detail = "正在下载订阅「\(subscription.name)」"
        do {
            let incoming = try await downloadSubscriptionNodes(from: url, id: id, vpnGatePath: vpnGatePath)
            try Task.checkCancellation()
            guard !shuttingDownConnection,
                  let index = subscriptions.firstIndex(where: { $0.id == id && $0.url == subscription.url })
            else { throw CancellationError() }
            if incoming.reusedVPNGateList {
                subscriptionRetryAfter.removeValue(forKey: id)
                subscriptionUpdatedAt[id] = .now
                rememberVPNGateFeed(incoming.vpnGateReceipt, for: id)
                persist()
                detail = "VPN Gate 名单未变化，已保留 \(incoming.nodes.count) 个节点"
                if let path = vpnGatePath ?? preferredVPNGatePath {
                    scheduleVPNGateEntryClassification(subscriptionID: id, path: path)
                }
                return true
            }
            let update = try applySubscriptionNodes(incoming.nodes, id: id)
            rememberVPNGateFeed(incoming.vpnGateReceipt, for: id)
            subscriptionRetryAfter.removeValue(forKey: id)
            subscriptions[index].usage = incoming.usage
            refreshAutomaticNames(for: id)
            let testCount = nodes.filter {
                $0.subscriptionID == id && probeResults[$0.id]?.realTested != true
            }.count
            scheduleGeoIPRefresh()
            persist()
            detail = "订阅更新完成：\(update.count) 个节点；待测速 \(testCount) 个"
                + update.duplicateSummary + incoming.rejectedSummary +
                (update.retainedActive ? "；原连接仍在运行，请手动选择最新节点" : "")
            enqueueSubscriptionLatency(update.probeIDs)
            if HarborProxyCommunitySource.matching(subscription.url) == .vpnGate,
               let path = vpnGatePath ?? preferredVPNGatePath {
                scheduleVPNGateEntryClassification(subscriptionID: id, path: path)
            }
            await synchronizeAfterSubscriptionRefresh()
            return true
        } catch {
            if !(error is CancellationError) { subscriptionRetryAfter[id] = .now.addingTimeInterval(900) }
            detail = "订阅「\(subscription.name)」更新失败，已保留原节点：" + error.localizedDescription
            return false
        }
    }

    private func synchronizeAfterSubscriptionRefresh() async {
        await applyPendingMihomoCatalog()
    }

    private func finishSubscriptionRefresh() {
        refreshingSubscriptionID = nil
        scheduleSubscriptionRefresh()
        scheduleAutomaticLatency()
    }

    func setSubscriptionAutoRefresh(_ enabled: Bool) {
        guard configurationLoaded else { return }
        subscriptionAutoRefresh = enabled
        persist()
        scheduleSubscriptionRefresh()
    }

    func setScheduledLatency(_ enabled: Bool) {
        guard configurationLoaded, scheduledLatencyEnabled != enabled else { return }
        scheduledLatencyEnabled = enabled
        if enabled { store.lastScheduledLatencyAt = .now }
        else if automaticLatencyRunning, automaticLatencyTrigger == .schedule { cancelLatencyTests() }
        persist()
        scheduleAutomaticLatency()
    }

    func setLatencyAfterSubscriptionRefresh(_ enabled: Bool) {
        guard configurationLoaded, latencyAfterSubscriptionRefresh != enabled else { return }
        latencyAfterSubscriptionRefresh = enabled
        if !enabled {
            pendingSubscriptionProbeIDs.removeAll()
            if automaticLatencyRunning, automaticLatencyTrigger == .subscription { cancelLatencyTests() }
        }
        persist()
        scheduleAutomaticLatency()
    }

    private func enqueueSubscriptionLatency(_ ids: Set<String>) {
        if latencyAfterSubscriptionRefresh { pendingSubscriptionProbeIDs.formUnion(ids) }
    }

    private func scheduleAutomaticLatency(backoff: TimeInterval = 2) {
        automaticLatencyTimer?.cancel()
        automaticLatencyTimer = nil
        guard bootstrapped, configurationLoaded, !quittingApplication, !shuttingDownConnection, automaticLatencyTrigger == nil,
              scheduledLatencyEnabled || !pendingSubscriptionProbeIDs.isEmpty else { return }

        let last = store.lastScheduledLatencyAt ?? latencySchedulingStartedAt
        let due = last.addingTimeInterval(Self.scheduledLatencyInterval)
        let wait = pendingSubscriptionProbeIDs.isEmpty ? max(backoff, due.timeIntervalSinceNow) : backoff
        automaticLatencyTimer = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            automaticLatencyTimer = nil
            await runAutomaticLatency(scheduledDue: due)
        }
    }

    private func runAutomaticLatency(scheduledDue: Date) async {
        guard !shuttingDownConnection else { return }
        guard canRefreshSubscription, networkOnline, !activationInProgress, !latencyTesting,
              !exitGeoUpdating else {
            scheduleAutomaticLatency(backoff: 60)
            return
        }
        let trigger: AutomaticLatencyTrigger
        if !pendingSubscriptionProbeIDs.isEmpty, latencyAfterSubscriptionRefresh {
            trigger = .subscription
        } else if scheduledLatencyEnabled, scheduledDue <= .now {
            trigger = .schedule
        } else {
            scheduleAutomaticLatency()
            return
        }
        automaticLatencyTrigger = trigger
        defer {
            automaticLatencyTrigger = nil
            scheduleAutomaticLatency(backoff: 60)
        }
        let source = nodes
        let pending = pendingSubscriptionProbeIDs
        let previous = probeResults
        let (eligibleIDs, plannedIDs) = await Task.detached(priority: .utility) {
            var candidates = source.filter { node in
                HarborMihomoCatalog.permitsAutomaticProbes(protocolName: node.protocolName) &&
                    (trigger == .schedule || pending.contains(node.id))
            }
            if trigger == .schedule {
                candidates.sort {
                    let lhs = previous[$0.id]?.effectiveRealCheckedAt ?? .distantPast
                    let rhs = previous[$1.id]?.effectiveRealCheckedAt ?? .distantPast
                    return lhs == rhs ? $0.id < $1.id : lhs < rhs
                }
            }
            let eligible = Set(candidates.map(\.id))
            let batch = Array(candidates.lazy.filter { (try? HarborMihomoCatalog.outbound(for: $0)) != nil }
                .prefix(40).map(\.id))
            return (eligible, batch)
        }.value
        guard canRefreshSubscription, networkOnline, !activationInProgress, !latencyTesting,
              !exitGeoUpdating else { return }
        let ids: [String]
        switch trigger {
        case .schedule:
            let last = store.lastScheduledLatencyAt ?? latencySchedulingStartedAt
            guard scheduledLatencyEnabled, last.addingTimeInterval(Self.scheduledLatencyInterval) <= .now else { return }
            store.lastScheduledLatencyAt = .now
            persist()
            ids = plannedIDs
        case .subscription:
            guard latencyAfterSubscriptionRefresh else { return }
            pendingSubscriptionProbeIDs.subtract(pending.subtracting(eligibleIDs))
            ids = plannedIDs.filter { pendingSubscriptionProbeIDs.contains($0) }
            pendingSubscriptionProbeIDs.subtract(plannedIDs.isEmpty ? eligibleIDs : Set(ids))
        }
        guard !ids.isEmpty else { return }
        await HarborProbeScope.$priority.withValue(.screening) {
            await testLatency(ids, nativeOnly: true)
        }
    }

    func setProbeLimit(_ field: WritableKeyPath<HarborProxyProbeLimits, Int>, value: Int) {
        guard configurationLoaded else { return }
        var updated = probeLimits
        updated[keyPath: field] = value
        probeLimits = updated.bounded()
        persist()
    }

    private func scheduleSubscriptionRefresh() {
        subscriptionRefreshTimer?.cancel()
        subscriptionRefreshTimer = nil
        guard bootstrapped, configurationLoaded, subscriptionAutoRefresh, !quittingApplication, !shuttingDownConnection,
              refreshingSubscriptionID == nil else { return }
        let candidates = subscriptions.compactMap { subscription -> (id: String, due: Date)? in
            guard HarborProxyCommunitySource.matching(subscription.url) == nil else { return nil }
            let lastUpdate = subscriptionUpdatedAt[subscription.id] ?? subscriptionSchedulingStartedAt
            let due = max(lastUpdate.addingTimeInterval(86_400), subscriptionRetryAfter[subscription.id] ?? .distantPast)
            return (subscription.id, due)
        }
        guard let next = candidates.min(by: { $0.due < $1.due }) else { return }
        // Refresh only due subscriptions. A startup or another active task
        // does not trigger a sweep or cause a tight retry loop.
        let wait = max(60, next.due.timeIntervalSinceNow)
        subscriptionRefreshTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            subscriptionRefreshTimer = nil
            let refresh = canRefreshSubscription && subscriptionAutoRefresh && next.due <= .now
            if refresh { await refreshSubscription(next.id) }
            else { scheduleSubscriptionRefresh() }
        }
    }

    /// Refresh VPN Gate publisher metadata on opening the proxy workspace.
    func refreshCommunitySourcesIfNeeded() async {
        while bootstrapping && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard configurationLoaded, !Task.isCancelled else { return }
        for subscription in subscriptions {
            guard HarborProxyCommunitySource.matching(subscription.url) == .vpnGate else { continue }
            if let updated = subscriptionUpdatedAt[subscription.id],
               Date.now.timeIntervalSince(updated) < 6 * 60 * 60 { continue }
            guard !busy, !latencyTesting else { return }
            await refreshSubscription(subscription.id)
        }
    }

    enum SubscriptionRefreshFeedback {
        case updated
        case filtered(Int)
        case failed
        case cancelled
    }

    func vpnGateCandidates(in subscriptionID: String) -> [HarborProxyNode] {
        let now = Date.now
        return nodes.filter { node in
            node.subscriptionID == subscriptionID &&
                HarborVPNGateProbePolicy.candidateKind(for: node, evidence: nodeNetworkEvidence[node.host], now: now) != nil
        }
    }

    @discardableResult
    func refreshCommunitySubscription(_ id: String) async -> SubscriptionRefreshFeedback {
        guard canRefreshSubscription, let subscription = subscriptions.first(where: { $0.id == id }) else { return .failed }
        let source = HarborProxyCommunitySource.matching(subscription.url)
        let path = source == .vpnGate ? preferredVPNGatePath : nil
        if source == .vpnGate && path == nil {
            detail = vpnGatePathUnavailable
            return .failed
        }
        let epoch = connectionCoordinator.networkEpoch
        guard await refreshSubscription(id, vpnGatePath: path) else {
            return Task.isCancelled || shuttingDownConnection || epoch != connectionCoordinator.networkEpoch ? .cancelled : .failed
        }
        guard !Task.isCancelled, !shuttingDownConnection,
              epoch == connectionCoordinator.networkEpoch else { return .cancelled }
        if source == .vpnGate {
            let addresses = Set(vpnGateCandidates(in: id).map { "\($0.host):\($0.port)" })
            proxyAudit("vpngate_list_filtered", note: "addresses=\(addresses.count)")
            return .filtered(addresses.count)
        }
        // Preserve explicit refresh behavior of the existing residential feed.
        if source == .residential, !busy, !latencyTesting, !connectionTransition {
            let candidates = Array(nodes.lazy.filter { $0.subscriptionID == id }
                .filter(availableCores()).prefix(20))
            if !candidates.isEmpty { await testRealLatency(candidates.map(\.id)) }
            guard !Task.isCancelled, !shuttingDownConnection,
                  epoch == connectionCoordinator.networkEpoch else { return .cancelled }
            refreshExitLocations(for: candidates.compactMap { node in
                guard let result = probeResults[node.id], isUsable(result, for: node) else { return nil }
                return node.id
            })
        }
        return .updated
    }

    /// Both refresh and changed-URL edits use the same validation and parsing.
    private struct DownloadedSubscription: Sendable {
        let nodes: [HarborProxyNode]
        let rejected: Int
        var usage: HarborProxySubscriptionUsage?
        var vpnGateReceipt: VPNGateFeedReceipt? = nil
        var reusedVPNGateList = false

        var rejectedSummary: String {
            rejected == 0 ? "" : "；已跳过 \(rejected) 条无效、不支持或超出上限的配置"
        }
    }

    private func downloadSubscriptionNodes(from url: URL, id: String,
                                           vpnGatePath: VPNGatePath? = nil) async throws -> DownloadedSubscription {
        if HarborProxyCommunitySource.matching(url.absoluteString) == .vpnGate {
            guard let path = vpnGatePath ?? preferredVPNGatePath else {
                throw HarborProxyError.invalid(vpnGatePathUnavailable)
            }
            return try await downloadVPNGateNodes(from: url, id: id, using: path)
        }
        do {
            return try await downloadSubscriptionNodesOnce(from: url, id: id)
        } catch {
            try Task.checkCancellation()
            guard let source = HarborProxyCommunitySource.matching(url.absoluteString),
                  source == .residential,
                  let api = URL(string: source.apiURL),
                  let backup = URL(string: url.absoluteString == source.url
                    ? source.fallbackURL : source.url) else { throw error }
            if let result = try? await downloadSubscriptionNodesOnce(from: api, id: id) {
                return result
            }
            return try await downloadSubscriptionNodesOnce(from: backup, id: id)
        }
    }

    private func downloadSubscriptionNodesOnce(from url: URL, id: String) async throws -> DownloadedSubscription {
        var request = URLRequest(url: url)
        request.timeoutInterval = url.host == "api.github.com" ? 8 : 20
        if url.host == "api.github.com" { request.setValue("CodexHarbor", forHTTPHeaderField: "User-Agent") }
        let activeProxyPort = running && healthy ? localPort : nil
        let configuration = HarborProxyHTTP.configuration(httpPort: activeProxyPort)
        let feed = try await fetchSubscriptionText(request, configuration: configuration)
        let parsed = await Task.detached(priority: .utility) { HarborProxyLinks.parseReport(feed.text) }.value
        guard !parsed.nodes.isEmpty else {
            throw HarborProxyError.invalid("订阅没有可识别的节点，已拒绝清空旧列表")
        }
        return DownloadedSubscription(nodes: parsed.nodes.map { original in
            var node = original
            node.subscriptionID = id
            return node
        }, rejected: parsed.rejected, usage: feed.usage)
    }

    private func fetchSubscriptionText(
        _ request: URLRequest, configuration: URLSessionConfiguration,
        cancellation: HarborLatencyCancellation? = nil
    ) async throws -> (text: String, usage: HarborProxySubscriptionUsage?) {
        guard let lease = await HarborProbeBudget.requests.acquire(cancellation) else { throw CancellationError() }
        let load = Task {
            try await HarborProxyHTTPBody.data(
                for: request, configuration: configuration, limit: 2_000_000,
                timeout: min(20, request.timeoutInterval), status: 200..<201)
        }
        let observer = cancellation?.observe { load.cancel() }
        defer {
            if let observer { cancellation?.removeObserver(observer) }
        }
        let response = await withTaskCancellationHandler {
            await load.result
        } onCancel: {
            load.cancel()
        }
        await HarborProbeBudget.requests.release(lease)
        let (data, headers) = try response.get()
        let text = request.url?.host == "api.github.com"
            ? HarborProxyCommunitySource.decodedAPIContents(data)
            : String(data: data, encoding: .utf8)
        guard let text else { throw HarborProxyError.invalid("订阅内容无法解码") }
        return (text, HarborProxySubscriptionUsage.parse(headers.value(forHTTPHeaderField: "Subscription-Userinfo")))
    }

    private func rememberVPNGateFeed(_ receipt: VPNGateFeedReceipt?, for id: String) {
        var receipts = store.vpnGateFeeds ?? [:]
        receipts[id] = receipt
        store.vpnGateFeeds = receipts.isEmpty ? nil : receipts
    }

    private func downloadVPNGateNodes(from url: URL, id: String, using path: VPNGatePath) async throws -> DownloadedSubscription {
        let cached = nodes.filter { $0.subscriptionID == id }
        let previous = store.vpnGateFeeds?[id]
        let cacheMatchesParser = previous?.parserVersion == VPNGateFeedReceipt.currentParserVersion
        if let previous, !cached.isEmpty, previous.url == url, previous.pathID == path.id,
           cacheMatchesParser, previous.checkedAt >= probeNetworkChangedAt,
           (0..<30).contains(Date.now.timeIntervalSince(previous.checkedAt)) {
            return .init(nodes: cached, rejected: 0, usage: nil,
                         vpnGateReceipt: previous, reusedVPNGateList: true)
        }
        let cancellation = HarborLatencyCancellation()
        vpnGateDownloadCancellation = cancellation
        defer { vpnGateDownloadCancellation = nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        detail = "正在获取 VPN Gate 官方名单"
        let feed = try await withVPNGateHTTPPort(using: path, cancellation: cancellation) { port in
            do {
                return try await fetchSubscriptionText(request,
                    configuration: HarborProxyHTTP.configuration(httpPort: port), cancellation: cancellation).text
            } catch let error as URLError where
                [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(error.code) {
                try await Task.sleep(for: .milliseconds(750))
                guard !cancellation.isCancelled else { throw CancellationError() }
                return try await fetchSubscriptionText(request,
                    configuration: HarborProxyHTTP.configuration(httpPort: port), cancellation: cancellation).text
            }
        }
        try Task.checkCancellation()
        guard !cancellation.isCancelled, !shuttingDownConnection else { throw CancellationError() }
        let (receipt, candidates) = await Task.detached(priority: .utility) {
            let digest = Data(SHA256.hash(data: Data(feed.utf8)))
            let receipt = VPNGateFeedReceipt(url: url, digest: digest, pathID: path.id, checkedAt: .now,
                                             parserVersion: VPNGateFeedReceipt.currentParserVersion)
            let unchanged = cacheMatchesParser && !cached.isEmpty && previous?.url == url && previous?.digest == digest
            return (receipt, unchanged ? nil : HarborVPNGate.parse(feed, subscriptionID: id))
        }.value
        try Task.checkCancellation()
        guard !cancellation.isCancelled, !shuttingDownConnection else { throw CancellationError() }
        guard let candidates else {
            return .init(nodes: cached, rejected: 0, usage: nil,
                         vpnGateReceipt: receipt, reusedVPNGateList: true)
        }
        guard !candidates.isEmpty else { throw HarborProxyError.invalid("VPN Gate 名单没有可识别的节点") }
        proxyAudit("vpngate_catalog", note: "route=\(path.base == nil ? "direct" : "current") candidates=\(candidates.count)")
        return .init(nodes: candidates, rejected: 0, usage: nil, vpnGateReceipt: receipt)
    }

    /// Classify a bounded batch after publishing the feed. Never delay a
    /// manual selector change or treat unknown publisher IPs as residential.
    private func scheduleVPNGateEntryClassification(subscriptionID: String, path: VPNGatePath) {
        guard networkOnline, !shuttingDownConnection, vpnGateClassificationTask == nil,
              preferredVPNGatePath?.id == path.id else { return }
        let candidates = nodes.filter { $0.subscriptionID == subscriptionID && $0.protocolName == "openvpn" }
        let cached = nodeNetworkEvidence.filter { $0.value.isFresh() }
        guard !HarborVPNGate.unclassifiedVolunteerIPs(in: candidates, cached: Set(cached.keys), limit: 48).isEmpty else { return }
        let epoch = connectionCoordinator.networkEpoch
        let cancellation = HarborLatencyCancellation()
        vpnGateClassificationCancellation = cancellation
        vpnGateClassificationTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.vpnGateClassificationCancellation = nil
                self.vpnGateClassificationTask = nil
            }
            let updates = try? await self.withVPNGateHTTPPort(using: path, cancellation: cancellation) { port in
                await HarborVPNGateNetworkClassifier.classify(candidates, cached: cached,
                    proxyPort: port, cancellation: cancellation, networkEpoch: epoch, probeRouteID: path.id)
            }
            guard !Task.isCancelled, !cancellation.isCancelled, !self.shuttingDownConnection,
                  self.connectionCoordinator.networkEpoch == epoch,
                  self.preferredVPNGatePath?.id == path.id, let updates else { return }
            let retained = Set(self.nodes.lazy.filter { $0.subscriptionID == subscriptionID }.map(\.host))
            for (ip, evidence) in updates where retained.contains(ip) {
                self.nodeNetworkEvidence[ip] = evidence
            }
            self.proxyAudit("vpngate_entry_classified", note: "classified=\(updates.count)")
            self.persist()
        }
    }

    private func withVPNGateHTTPPort<Value>(
        using path: VPNGatePath, cancellation: HarborLatencyCancellation,
        _ operation: @MainActor (Int?) async throws -> Value
    ) async throws -> Value {
        guard let base = path.base else { return try await operation(nil) }
        guard let batch = await HarborMihomoProbeBatch.start(nodes: [base], root: root,
                cancellation: cancellation, exposeProxy: true) else {
            throw HarborProxyError.invalid("当前节点的 VPN Gate 请求通道未就绪")
        }
        do {
            guard let port = batch.proxyPort else { throw HarborProxyError.invalid("当前节点的 HTTP 入口未就绪") }
            let result = try await operation(port)
            await batch.close()
            return result
        } catch {
            await batch.close()
            throw error
        }
    }

    private var favoriteNodeIDs: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.favoriteNodeIDsKey) ?? [])
    }

    private func mergeDuplicateMetadata(_ replacements: [String: String],
                                        keeping remaining: [HarborProxyNode]) {
        guard !replacements.isEmpty else { return }
        let favorites = favoriteNodeIDs
        let mergedFavorites = Set(favorites.map { replacements[$0] ?? $0 })
        if mergedFavorites != favorites {
            UserDefaults.standard.set(mergedFavorites.sorted(), forKey: Self.favoriteNodeIDsKey)
        }
        if let selectedID { self.selectedID = replacements[selectedID] ?? selectedID }
        if let vpnGateUnderlayNodeID {
            self.vpnGateUnderlayNodeID = replacements[vpnGateUnderlayNodeID] ?? vpnGateUnderlayNodeID
        }
        let byID = Dictionary(remaining.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (removed, kept) in replacements {
            if let probe = probeResults.removeValue(forKey: removed),
               probeResults[kept] == nil {
                probeResults[kept] = probe
            }
            if let observation = nodeExitLocations.removeValue(forKey: removed),
               nodeExitLocations[kept] == nil,
               observation.endpointSignature == byID[kept]?.endpointSignature {
                nodeExitLocations[kept] = observation
            }
        }
    }

    /// Preserve matching profile IDs, aliases
    /// and favorites; retain an active endpoint removed by the provider until
    /// the user explicitly connects to a new profile.
    private struct SubscriptionNodeUpdate {
        let count: Int
        let retainedActive: Bool
        let duplicatesRemoved: Int
        let probeIDs: Set<String>

        var duplicateSummary: String {
            duplicatesRemoved > 0 ? "；已合并 \(duplicatesRemoved) 个重复节点" : ""
        }
    }

    private func applySubscriptionNodes(_ incoming: [HarborProxyNode], id: String) throws
        -> SubscriptionNodeUpdate {
        let previous = Dictionary(nodes.filter { $0.subscriptionID == id }.map {
            ($0.id, $0.endpointSignature)
        }, uniquingKeysWith: { first, _ in first })
        let merged = HarborProxySubscriptionReconciler.replace(
            current: nodes, incoming: incoming, subscriptionID: id,
            selectedID: activeNodeID ?? selectedID, keepActiveConnection: running,
            preferredNodeIDs: favoriteNodeIDs,
            protectedNodeIDs: Set([running && underlayPort != nil ? vpnGateUnderlayNodeID : nil].compactMap { $0 })
        )
        try validateCatalogSize(nodes: merged.nodes.count, subscriptions: subscriptions.count)
        mergeDuplicateMetadata(merged.replacementIDs, keeping: merged.nodes)
        let favorites = favoriteNodeIDs
        let rotatedFavorites = Set(favorites.map { merged.rotatedFavoriteIDs[$0] ?? $0 })
        if rotatedFavorites != favorites {
            UserDefaults.standard.set(rotatedFavorites.sorted(), forKey: Self.favoriteNodeIDsKey)
        }
        let byID = Dictionary(merged.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let validIDs = Set(byID.keys)
        let changedIDs = Set(merged.nodes.compactMap { node in
            previous[node.id].map { $0 != node.endpointSignature } == true ? node.id : nil
        })
        store.retainedRuntimeNodeIDs = (store.retainedRuntimeNodeIDs ?? []).union(
            merged.nodes.compactMap { node in
                node.subscriptionID.isEmpty && previous[node.id] != nil ? node.id : nil
            }
        )
        nodes = merged.nodes
        markMihomoCatalogPending()
        selectedID = merged.selectedID
        probeResults = probeResults.filter { validIDs.contains($0.key) && !changedIDs.contains($0.key) }
        downloadResults = downloadResults.filter {
            byID[$0.key]?.endpointSignature == $0.value.endpointSignature
        }
        exitGeoFailureCounts = exitGeoFailureCounts.filter { validIDs.contains($0.key) && !changedIDs.contains($0.key) }
        exitGeoAttemptedAt = exitGeoAttemptedAt.filter { validIDs.contains($0.key) && !changedIDs.contains($0.key) }
        exitGeoPendingIDs = exitGeoPendingIDs.filter { validIDs.contains($0) }
        nodeExitLocations = nodeExitLocations.filter { id, observation in
            byID[id]?.endpointSignature == observation.endpointSignature
        }
        store.warpProbeEndpoints = store.warpProbeEndpoints?.filter { !changedIDs.contains($0.key) }
        subscriptionUpdatedAt[id] = .now
        let refreshed = merged.nodes.filter { $0.subscriptionID == id }
        let probeIDs: Set<String> = latencyAfterSubscriptionRefresh ? Set(refreshed.filter {
            HarborMihomoCatalog.permitsAutomaticProbes(protocolName: $0.protocolName) &&
                (previous[$0.id] == nil || changedIDs.contains($0.id))
        }.map(\.id)) : []
        return SubscriptionNodeUpdate(
            count: refreshed.count,
            retainedActive: merged.retainedActiveNode,
            duplicatesRemoved: max(0, incoming.count - refreshed.count),
            probeIDs: probeIDs
        )
    }

    private func pruneRetiredProfiles(keeping activeIDs: [String?]) {
        guard let retained = store.retainedRuntimeNodeIDs, !retained.isEmpty else { return }
        let keep = retained.intersection(activeIDs.compactMap { $0 })
        let drop = retained.subtracting(keep)
        guard !drop.isEmpty else { return }
        store.retainedRuntimeNodeIDs = keep
        nodes.removeAll { drop.contains($0.id) && $0.subscriptionID.isEmpty }
        markMihomoCatalogPending()
        let ids = Set(nodes.map(\.id))
        for id in drop where !ids.contains(id) {
            probeResults.removeValue(forKey: id)
            nodeExitLocations.removeValue(forKey: id)
            exitGeoPendingIDs.remove(id)
            exitGeoAttemptedAt.removeValue(forKey: id)
            exitGeoFailureCounts.removeValue(forKey: id)
        }
        if let selectedID, !ids.contains(selectedID) { self.selectedID = nodes.first?.id }
        if let vpnGateUnderlayNodeID, !ids.contains(vpnGateUnderlayNodeID) { self.vpnGateUnderlayNodeID = nil }
        let favorites = favoriteNodeIDs
        let surviving = favorites.intersection(ids)
        if favorites != surviving { UserDefaults.standard.set(surviving.sorted(), forKey: Self.favoriteNodeIDsKey) }
        persist()
    }

    /// Explicit refresh of the selected node (also used when routing changes).
    func select(_ id: String) async {
        await queueActivation(id, restart: true, userInitiated: true)
    }

    func setRoutingMode(_ mode: HarborProxyRoutingMode) async {
        do {
            try await applyRouting(mode: mode)
        } catch {
            detail = "路由规则未确认应用：" + error.localizedDescription
        }
    }

    private func applyRouting(mode: HarborProxyRoutingMode? = nil, forced: [String]? = nil,
                              direct: [String]? = nil) async throws {
        guard configurationLoaded else { throw HarborProxyError.invalid("代理配置尚未加载") }
        while activationInProgress || connectionTransition || busy {
            guard !shuttingDownConnection else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(80))
        }
        try Task.checkCancellation()
        guard !shuttingDownConnection else { throw CancellationError() }
        let nextMode = mode ?? routingMode
        let nextForced = forced ?? forcedProxyDomains
        let nextDirect = direct ?? directProxyDomains
        let legacyNeedsReload = (nextMode != routingMode || nextForced != forcedProxyDomains) && nextMode != .direct

        if hasMihomoRuntime {
            guard mihomoState?.ready == true else { throw HarborProxyError.invalid("常驻代理尚未就绪") }
            connectionTransition = true
            defer { connectionTransition = false }
            let policy = await RoutingPolicy.read(mode: nextMode, forcedDomains: nextForced, directDomains: nextDirect,
                automaticEnabled: mihomoState?.routingPolicy?.automaticEnabled == true)
            try Task.checkCancellation()
            guard !shuttingDownConnection else { throw CancellationError() }
            if activePolicy != policy {
                let client = HarborProxyAgentClient.shared
                do {
                    adoptMihomoState(try await client.updateMihomoRouting(policy: policy.resident))
                } catch {
                    if let state = try? await client.inspect().mihomoResident { adoptMihomoState(state) }
                    guard activePolicy == policy else { throw error }
                }
                detail = "分流规则已在线应用"
            }
            if let port = localPort, systemManaged {
                do {
                    let conflicts = try await HarborSystemProxy.reconcileResidentBypass(
                        port: port, forcedDomains: nextForced)
                    systemBypassSyncFailed = false
                    showSystemRoutingConflicts(conflicts)
                } catch {
                    systemBypassSyncFailed = true
                    systemRoutingWarning = "内核规则已应用，但 macOS 代理例外未能同步。"
                }
            }
        }

        routingMode = nextMode
        forcedProxyDomains = nextForced
        directProxyDomains = nextDirect
        persist()

        if !running { detail = "分流规则已保存，下次连接生效" }
        else if !hasMihomoRuntime, let id = activeNodeID {
            if legacyNeedsReload { await queueActivation(id, restart: true, userInitiated: false) }
            else { detail = "分流规则已保存，直连设置将在启动常驻代理后应用" }
        }
    }

    /// All rows are selectable, including while a previous node is starting.
    /// The most recent click wins; no click is silently discarded due to busy.
    func activate(_ id: String) async {
        await queueActivation(id, restart: false, userInitiated: true)
    }

    func activateAutomatic(scope: HarborProxyAutomaticScope) async {
        guard canSelectAutomatic else {
            detail = "自动选点需要常驻 Mihomo 和至少一个支持的普通节点"
            return
        }
        guard automaticScopeHasCandidates(scope) else {
            detail = "所选范围没有可参与自动选点的普通节点"
            return
        }
        if automaticScope != scope {
            automaticScope = scope
            markMihomoCatalogPending()
            persist()
        }
        await activate(HarborMihomoCatalog.automaticSelectionID)
    }

    private func queueActivation(_ id: String, restart: Bool, userInitiated: Bool) async {
        if warpEndpointTesting {
            detail = "WARP Endpoint 正在独立测试，请先取消或完成测速再连接"
            return
        }
        guard !shuttingDownConnection, !quittingApplication, configurationLoaded,
              id == HarborMihomoCatalog.automaticSelectionID || nodes.contains(where: { $0.id == id }) else {
            detail = "所选节点已不存在，请刷新订阅"
            return
        }
        if userInitiated {
            cancelGatewayRecovery(reset: true)
        }
        activeHealthCancellation?.cancel()
        guard connectionCoordinator.enqueue(id, restart: restart, userInitiated: userInitiated) else { return }
        if userInitiated { lastSwitchFailure = nil }
        // The old exit observer cannot sample the fixed listener while the
        // Selector is changing to a new node.
        if mihomoState != nil { cancelActiveExitClassification() }
        switchingNodeID = id
        // The previous candidate may still be completing a 30-second OpenVPN
        // handshake. The latest user click should supersede that test now,
        // rather than remain visually stuck as "switching".
        activationPreflightCancellation?.cancel()
        guard !activationInProgress else { return }
        activationInProgress = true
        defer {
            activationInProgress = false
            switchingNodeID = nil
        }

        if userInitiated && !bootstrapped && !bootstrapping { await bootstrap() }
        while let request = connectionCoordinator.takeNext() {
            defer { connectionCoordinator.finishRequest(request) }
            // Startup, subscription refresh, and another switch can be in progress.
            // Keep the request queued instead of disabling every node button.
            while busy || installingCore || connectionTransition || (bootstrapping && !bootstrapped) {
                guard !shuttingDownConnection, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            // A newer click arrived while waiting for another operation.
            // Do not start an obsolete preflight or stop the active core.
            if shuttingDownConnection || Task.isCancelled { return }
            guard bootstrapped else { return }
            if !connectionCoordinator.accepts(request) { continue }
            let priority: HarborProbePriority = request.userInitiated ? .switching : .recovery
            await HarborProbeScope.$priority.withValue(priority) {
                await activateOne(request.nodeID, restart: request.restart, userInitiated: request.userInitiated)
            }
        }
    }

    private func activateOne(_ id: String, restart: Bool, userInitiated: Bool) async {
        guard !shuttingDownConnection, !connectionTransition else { return }
        // Explicit local selection remains available when WAN is offline.
        // Remote availability is reported independently by health checks.
        let automatic = id == HarborMihomoCatalog.automaticSelectionID
        let candidate = nodes.first(where: { $0.id == id })
        guard automatic || candidate != nil else {
            detail = "所选节点已不存在"
            return
        }
        connectionTransition = true
        defer { connectionTransition = false }
        let cancellation = HarborLatencyCancellation()
        guard let transaction = connectionCoordinator.begin(nodeID: id, endpointSignature: candidate?.endpointSignature ?? id,
                                                timeout: .seconds(300), source: userInitiated ? .user : (running ? .recovery : .startup)) else { return }
        activationPreflightCancellation = cancellation
        let deadlineTask = Task {
            do { try await Task.sleep(until: transaction.deadline, clock: .continuous) }
            catch { return }
            cancellation.cancel()
        }
        defer {
            deadlineTask.cancel()
            connectionCoordinator.finish(transaction)
            activationPreflightCancellation = nil
        }
        func transactionValid() -> Bool {
            !connectionCoordinator.hasPending && !shuttingDownConnection && !cancellation.isCancelled
                && !Task.isCancelled && connectionCoordinator.accepts(transaction, endpointSignature:
                    automatic ? id : nodes.first(where: { $0.id == id })?.endpointSignature)
        }
        let wasRunning = running
        proxyAudit("switch_requested", nodeID: id, note: "running=\(wasRunning)")
        if automatic {
            guard canSelectAutomatic else { return }
            let policy = await desiredRoutingPolicy(enableAutomatic: true)
            guard transactionValid() else { return }
            await activateMihomo(nil, policy: policy,
                                 userInitiated: userInitiated, transactionValid: transactionValid)
            return
        }
        guard let requestedNode = candidate else { return }
        let policy = await desiredRoutingPolicy()
        guard transactionValid() else { return }
        if (requestedNode.protocolName == "openvpn" ||
            HarborIndependentWARP.isBuiltIn(requestedNode)), !mihomoInstalled {
            detail = "Mihomo 内核未安装，原连接保持不变"
            return
        }

        guard supportsCore(for: requestedNode) else {
            detail = "当前节点的代理内核不可用，原连接未改变"
            return
        }
        guard !HarborGatewayConfiguration.conflictsWithLocalListener(host: requestedNode.host, port: requestedNode.port,
            httpPort: localPort ?? configuredHTTPPort, hosts: policy.localHostAddresses) else {
            reportSwitchFailure(id, stage: "endpoint", message: "节点指向 Harbor 的本地监听端口，请选择其他节点",
                                userInitiated: userInitiated)
            return
        }
        var relayRoute: HarborVPNGateResidentRoute?
        if requestedNode.protocolName == "openvpn" {
            guard let path = preferredVPNGatePath else { detail = vpnGatePathUnavailable; return }
            if let issue = path.issue(for: requestedNode) { detail = issue.title; return }
            relayRoute = path.residentRoute
        } else if HarborIndependentWARP.isBuiltIn(requestedNode) && !HarborWARPWireGuardProfile.isImportedNode(requestedNode) {
            guard let account = store.warpAccount, (try? account.validate()) != nil else {
                detail = "请先导入 WireGuard Profile，或在「代理设置 → WARP 工具」中创建 MASQUE 凭据"
                return
            }
            let endpoint = store.warpEndpoint ?? HarborWARPEndpoint(host: "162.159.198.2")
            guard endpoint.isValid else { detail = "原 MASQUE Endpoint 无效"; return }
            relayRoute = .masque(account: account, endpoint: endpoint)
        }
        let residentCompatible = relayRoute != nil || (try? HarborMihomoCatalog.outbound(for: requestedNode)) != nil
        if hasMihomoRuntime {
            guard residentCompatible else {
                detail = "当前节点参数无法无损转换；保留原选择，不启动旧版网关"
                return
            }
            await activateMihomo(requestedNode, policy: policy,
                                 userInitiated: userInitiated, transactionValid: transactionValid, relayRoute: relayRoute)
            return
        }
        if !wasRunning, localGateway == nil, child == nil, underlayChild == nil,
           adoptedPID == nil, !runtimeSupervisor.hasEngines,
           !FileManager.default.fileExists(atPath: runtimeRecordURL.path),
           !FileManager.default.fileExists(atPath: legacyMigrationURL.path),
           mihomoInstalled, residentCompatible {
            do {
                let agent = try await HarborProxyAgentClient.shared.ensureMihomoAgent()
                guard transactionValid() else { return }
                guard agent.gateways.isEmpty, agent.engines.isEmpty,
                      (agent.pendingLaunchPorts ?? [:]).isEmpty else {
                    detail = "上一条连接尚未释放，暂时不能启动 Mihomo"
                    return
                }
                if let state = agent.mihomoResident { adoptMihomoState(state) }
                await activateMihomo(requestedNode, policy: policy,
                                     userInitiated: userInitiated, transactionValid: transactionValid, relayRoute: relayRoute)
                return
            } catch {
                detail = "无法核对代理服务状态，未启动新内核：" + error.localizedDescription
                return
            }
        }
        if userInitiated {
            let message = wasRunning || localGateway != nil || child != nil || adoptedPID != nil
                ? "当前旧版入口无法接受切换，可在断开后启用新版内核"
                : "新版后台服务或节点配置尚未就绪，请检查代理设置"
            reportSwitchFailure(id, stage: "runtime", message: message, userInitiated: true)
        }
    }

    private func gatewayObservedExit(socksPort: Int, cancellation: HarborLatencyCancellation,
                                     priority: HarborProbePriority? = nil) async -> String? {
        for target in ["https://checkip.amazonaws.com/", "https://api.ipify.org/"] {
            guard !cancellation.isCancelled, !Task.isCancelled else { return nil }
            guard let lease = await HarborProbeBudget.requests.acquire(cancellation,
                priority: priority ?? max(.health, HarborProbeScope.priority)) else { return nil }
            let result = try? await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"),
                arguments: ["--disable", "--silent", "--fail", "--max-time", "7", "--max-filesize", "256",
                            "--proto", "=https", "--proxy", "socks5h://127.0.0.1:\(socksPort)", "--noproxy", "", "--url", target],
                timeout: 8, outputLimit: 256, cancelled: { cancellation.isCancelled })
            await HarborProbeBudget.requests.release(lease)
            if let result, result.status == 0, !cancellation.isCancelled,
               let ip = HarborIPAddress.normalizedLiteral(String(decoding: result.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)), HarborNodeGeoIPResolver.isPublic(ip) {
                return ip
            }
        }
        return nil
    }

    private func gatewayProtocolsReachable(
        port: Int, openVPN: Bool, cancellation: HarborLatencyCancellation
    ) async -> Bool {
        let primary = HarborNodeLatencyTester.verificationURL(openVPN: openVPN)
        var targets = [primary, HarborNodeLatencyTester.openVPNVerificationURL,
                       URL(string: "https://example.com/")!]
        targets = targets.filter { $0.scheme?.lowercased() == "https" }
        var unique: [URL] = []
        for target in targets where !unique.contains(target) { unique.append(target) }
        // Test the two entry protocols independently. A failed website does
        // not by itself invalidate an otherwise working connection.
        async let http = gatewayAnyHTTPSProbe(port: port, socks: false, targets: unique,
                                              timeout: openVPN ? 6 : 4, cancellation: cancellation)
        async let socks = gatewayAnyHTTPSProbe(port: port + 1, socks: true, targets: unique,
                                               timeout: openVPN ? 6 : 4, cancellation: cancellation)
        let (httpOK, socksOK) = await (http, socks)
        return httpOK && socksOK
    }

    private func gatewayAnyHTTPSProbe(
        port: Int, socks: Bool, targets: [URL], timeout: Int, cancellation: HarborLatencyCancellation
    ) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask {
                    if index > 0 {
                        do { try await Task.sleep(for: .milliseconds(index * 250)) } catch { return false }
                    }
                    return await Self.gatewayHTTPSProbe(port: port, socks: socks, target: target,
                                                       timeout: timeout, cancellation: cancellation)
                }
            }
            for await verified in group where verified {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    private nonisolated static func gatewayHTTPSProbe(
        port: Int, socks: Bool, target: URL, timeout: Int, cancellation: HarborLatencyCancellation
    ) async -> Bool {
        guard target.scheme?.lowercased() == "https", !cancellation.isCancelled, !Task.isCancelled else { return false }
        guard let lease = await HarborProbeBudget.requests.acquire(cancellation, priority: max(.health, HarborProbeScope.priority)) else { return false }
        let scheme = socks ? "socks5h" : "http"
        let result = try? await HarborProxyCommand.run(
            URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: ["--disable", "--silent", "--fail", "--max-time", String(timeout), "--max-filesize", "16384",
                        "--proto", "=https", "--proxy", "\(scheme)://127.0.0.1:\(port)", "--noproxy", "",
                        "--output", "/dev/null", "--write-out", "%{http_code}", "--url", target.absoluteString],
            timeout: TimeInterval(timeout) + 0.5, outputLimit: 32, cancelled: { cancellation.isCancelled }
        )
        await HarborProbeBudget.requests.release(lease)
        guard let result, result.status == 0, !cancellation.isCancelled, !Task.isCancelled,
              let code = Int(String(decoding: result.data, as: UTF8.self)),
              (200..<400).contains(code) else { return false }
        return target.path != "/generate_204" || code == 204
    }

    @discardableResult
    private func disposeGatewayBackend(_ backend: GatewayBackend) async -> Bool {
        guard await runtimeSupervisor.stop(backend.primary) else { return false }
        if let base = backend.underlay, !(await runtimeSupervisor.stop(base)) { return false }
        return true
    }

    private func reapDrainedGatewayBackends() async {
        guard !drainingBackends.isEmpty, let localGateway, migrationGateway == nil,
              !shuttingDownConnection else { return }
        // Serialize cleanup against switching and explicit stop, including the
        // suspension points in the agent's connection-count and stop calls.
        let previousTransition = connectionTransition
        connectionTransition = true
        defer { connectionTransition = previousTransition }
        for backend in drainingBackends where backend.primary.id != gatewayBackend?.primary.id {
            guard !shuttingDownConnection else { return }
            guard await localGateway.connectionCount(backendID: backend.primary.id) == 0 else { continue }
            if await disposeGatewayBackend(backend) {
                drainingBackends.removeAll { $0.primary.id == backend.primary.id }
            } else {
                proxyAudit("old_stop_failed", nodeID: backend.nodeID)
            }
        }
    }

    /// The visible 'clear proxy' action never silently deletes another
    /// application's system settings or node/subscription configurations.
    func clearProxy(interactive: Bool = false) async {
        lastSwitchFailure = nil
        if running || child != nil || underlayChild != nil || adoptedPID != nil
            || HarborSystemProxy.hasBackup || connectionTransition || activationInProgress
            || localGateway != nil || runtimeSupervisor.hasEngines || hasMihomoRuntime || priorMihomoStage.exists
            || FileManager.default.fileExists(atPath: runtimeRecordURL.path)
            || FileManager.default.fileExists(atPath: legacyMigrationURL.path) {
            if await stop(interactive: interactive) {
                pruneRetiredProfiles(keeping: [])
                persist()
            }
        } else {
            pruneRetiredProfiles(keeping: [])
            persist()
            detail = "Harbor 当前没有启用代理；其他程序的系统代理设置未修改"
        }
    }

    func remove(_ id: String) {
        guard id != HarborIndependentWARP.nodeID else {
            detail = "内置 WARP 不能删除"
            return
        }
        guard configurationLoaded, !busy, !connectionTransition, !shuttingDownConnection else { return }
        guard !isInUse(id) else { detail = "请先切换或关闭使用此节点的连接"; return }
        nodes.removeAll { $0.id == id }
        markMihomoCatalogPending()
        if selectedID == id { selectedID = nodes.first?.id }
        probeResults.removeValue(forKey: id)
        nodeExitLocations.removeValue(forKey: id)
        exitGeoFailureCounts.removeValue(forKey: id)
        exitGeoAttemptedAt.removeValue(forKey: id)
        exitGeoPendingIDs.remove(id)
        let favorites = favoriteNodeIDs
        if favorites.contains(id) {
            UserDefaults.standard.set(favorites.subtracting([id]).sorted(), forKey: Self.favoriteNodeIDsKey)
        }
        scheduleGeoIPRefresh()
        persist()
    }

    func isInUse(_ id: String) -> Bool {
        (running && (id == activeNodeID || (underlayPort != nil && id == vpnGateUnderlayNodeID)))
            || drainingBackends.contains { $0.nodeID == id || $0.underlayID == id }
    }

    /// Recheck HTTPS over the running route, independently of website tests.
    private func finishHealthCheck(
        port: Int,
        generation: UInt64,
        systemProxyInteractive: Bool,
        publishConnection: Bool = true,
        cancellation: HarborLatencyCancellation? = nil
    ) async {
        if hasMihomoRuntime {
            await finishMihomoHealth(port: port, generation: generation, interactive: systemProxyInteractive,
                                    cancellation: cancellation ?? HarborLatencyCancellation())
            return
        }
        let probeCancellation = cancellation ?? HarborLatencyCancellation()
        activeHealthCancellation = probeCancellation
        let epoch = connectionCoordinator.networkEpoch
        defer {
            if activeHealthCancellation === probeCancellation {
                activeHealthCancellation = nil
                if generation == connectionGeneration { checkingConnectivity = false }
            }
        }
        guard networkOnline else { return }
        let isOpenVPN = activeNode?.protocolName == "openvpn"
        let isWarp = activeNode.map(HarborIndependentWARP.isBuiltIn) ?? false
        let throughGateway = localGateway != nil
        let warpReport = isWarp ? await HarborWARPConnectivity.check(httpPort: port) : nil
        let reachable: Bool
        if throughGateway {
            let protocols = await gatewayProtocolsReachable(port: port, openVPN: isOpenVPN,
                                                             cancellation: probeCancellation)
            reachable = protocols && (!isWarp || warpReport?.verified == true)
        } else if let warpReport {
            reachable = warpReport.verified
        } else if isOpenVPN {
            reachable = await HarborMihomoLatencyTester.checkActiveSOCKS(
                port: port + 1, cancellation: probeCancellation)
        } else {
            reachable = await HarborNodeLatencyTester.checkActiveHTTP(port: port, cancellation: probeCancellation)
        }
        guard generation == connectionGeneration, epoch == connectionCoordinator.networkEpoch,
              running, localPort == port, !probeCancellation.isCancelled,
              networkOnline, !shuttingDownConnection, !Task.isCancelled else { return }
        lastActiveHealthCheckAt = .now
        guard coreProcessAlive else {
            await handleUnexpectedLegacyExit(pid: child?.processIdentifier ?? adoptedPID)
            return
        }
        guard let activeNodeID, runningConfigMatches(activeNodeID, path: configPath) else {
            checkingConnectivity = false
            healthy = false
            proxyAudit("health_identity_mismatch", nodeID: activeNodeID)
            status = "运行配置与选中节点不一致"
            detail = "代理内核已启动，但无法核对实际运行节点；请重新选择节点"
            if throughGateway {
                connectionPhase = .degraded
                await restoreFailedSystemProxy(port: port)
                await localGateway?.suspendRouting(closeExisting: true)
                scheduleGatewayRecovery(gatewayHealthPolicy.recordFailure(engineUnavailable: true))
            }
            return
        }
        checkingConnectivity = false
        healthy = reachable
        warpExitIP = isWarp ? warpReport?.exitIP : nil
        proxyAudit(reachable ? "health_success" : "health_failed",
                   nodeID: activeNodeID, note: isOpenVPN ? "method=socks_https" : "method=http_proxy_https")
        if reachable {
            if throughGateway { cancelGatewayRecovery(reset: true) }
            lastSuccessfulHealthCheckAt = .now
            scheduleActiveExitClassification()
            connectionPhase = .connected
            status = "已连接"
            detail = isWarp
                ? "WARP 出口已验证 \(warpExitIP ?? "IP 待识别") · HTTP \(port) / SOCKS5 \(port + 1)"
                : "HTTP 127.0.0.1:\(port) · SOCKS5 \(port + 1)"
            guard publishConnection else { return }
            if let activeNode, !isWarp { enqueueExitGeoRefresh(for: [activeNode]) }
            if !throughGateway, autoManageSystemProxy && !systemManaged {
                await setSystemProxyPreference(true)
            }
        } else {
            connectionPhase = .degraded
            // Inbound identity and node selection remain committed; a probe
            // failure does not mean the Xray outbound changed to another node.
            status = isWarp ? "WARP 出口验证失败" : "代理仍在运行 · 连通性检查未通过"
            detail = isWarp
                ? (warpReport?.reason ?? "WARP 真实出口验证失败，未接管系统代理")
                : "当前代理未能完成 HTTPS 验证请求。可以重新测速或选择其他节点。"
            if throughGateway {
                let recovery = gatewayHealthPolicy.recordFailure()
                if case .recover = recovery { await restoreFailedSystemProxy(port: port) }
                scheduleGatewayRecovery(recovery)
            }
            if isWarp && systemManaged && localGateway == nil {
                do {
                    try await HarborSystemProxy.restore()
                    systemManaged = false
                    refreshSystemProxyState()
                } catch {
                    detail += "；系统代理恢复失败：" + error.localizedDescription
                    refreshSystemProxyState()
                }
            }
        }
    }

    func verify() async {
        guard running, !mihomoWaitingForNode, let port = localPort, !busy, !connectionTransition,
              !shuttingDownConnection, !checkingConnectivity else { return }
        checkingConnectivity = true
        await HarborProbeScope.$priority.withValue(.health) {
            await finishHealthCheck(port: port, generation: connectionGeneration, systemProxyInteractive: false)
        }
    }

    func testRealLatency(_ ids: [String]) async {
        let requested = Set(ids)
        let requestedNodes = nodes.filter { requested.contains($0.id) }
        let subscriptionIDs = Set(requestedNodes.map(\.subscriptionID).filter { !$0.isEmpty })
        let finalization: SubscriptionProbeFinalization?
        if subscriptionIDs.count == 1, let subscriptionID = subscriptionIDs.first,
           !requestedNodes.contains(where: { $0.security.hasPrefix("vpngate-") }) {
            let group = nodes.filter { $0.subscriptionID == subscriptionID }
            let isFirstCompleteTest = Set(group.map(\.id)) == requested
                && group.allSatisfy { proxyResultIsUntested($0.id) }
            finalization = isFirstCompleteTest
                ? .init(subscriptionID: subscriptionID,
                        newNodeIDs: requested, initialImport: true)
                : nil
        } else {
            finalization = nil
        }
        await HarborProbeScope.$priority.withValue(.manual) {
            await testLatency(ids, finalization: finalization)
        }
    }

    func testTCP(_ id: String) async {
        await runSingleProbe(id, title: "TCP 连通测试") { node, cancellation in
            if node.protocolName == "openvpn", node.network != "tcp" { return "UDP 节点不适用 TCP 连通测试" }
            guard let delay = await HarborNodeLatencyTester.measureTCP(node, cancellation: cancellation) else {
                return "\(node.displayName) 的 TCP 端口未能连接"
            }
            return "\(node.displayName) · TCP \(delay) ms（本机直连入口，不代表代理可用）"
        }
    }

    func testDownload(_ id: String) async {
        await runSingleProbe(id, title: "下载测速") { node, cancellation in
            let epoch = connectionCoordinator.networkEpoch
            if (HarborIndependentWARP.isBuiltIn(node) && activePathUsesWARP) ||
                (node.protocolName == "wireguard" && running && activeNode?.credential == node.credential) {
                return "请断开正在使用同一套 WARP 或 WireGuard 凭据的连接后再测速"
            }
            var path: VPNGatePath?
            var legacyWARP: HarborWARPProfile?
            if node.protocolName == "openvpn" {
                guard let selectedPath = preferredVPNGatePath else { return vpnGatePathUnavailable }
                path = selectedPath
                if let issue = selectedPath.issue(for: node) { return issue.title }
            } else if HarborIndependentWARP.isBuiltIn(node), !HarborWARPWireGuardProfile.isImportedNode(node) {
                guard let account = store.warpAccount, (try? account.validate()) != nil else {
                    return "请先配置有效的 WARP MASQUE 凭据"
                }
                let endpoint = store.warpEndpoint ?? HarborWARPEndpoint(host: "162.159.198.2")
                guard endpoint.isValid else { return "WARP MASQUE Endpoint 无效" }
                legacyWARP = HarborWARPProfile(account: account, endpoint: endpoint)
            } else if (try? HarborMihomoCatalog.outbound(for: node)) == nil {
                return "Mihomo 不支持此节点的下载测速"
            }
            guard let batch = await HarborMihomoProbeBatch.start(nodes: [node], root: root,
                cancellation: cancellation, underlay: path?.probeUnderlay ?? .direct,
                legacyWARP: legacyWARP, exposeProxy: true) else {
                return "下载测速的隔离入口未就绪"
            }
            let measurement: Result<HarborProxyDownload.Sample, any Error>
            if let port = batch.proxyPort {
                measurement = await measureDownload(port: port, seconds: path == nil ? 20 : 45, cancellation: cancellation)
            } else {
                measurement = .failure(HarborProxyError.invalid("下载测速的隔离端口未就绪"))
            }
            guard await batch.close() else { return "下载测速资源仍在清理" }
            guard epoch == connectionCoordinator.networkEpoch, !cancellation.isCancelled, !Task.isCancelled,
                  nodes.first(where: { $0.id == node.id })?.endpointSignature == node.endpointSignature,
                  node.protocolName != "openvpn" || preferredVPNGatePath?.id == path?.id else {
                return "网络或配置已变化，本次下载结果已作废"
            }
            switch measurement {
            case .success(let sample):
                downloadResults[node.id] = .init(mebibytesPerSecond: sample.mebibytesPerSecond,
                    endpointSignature: node.endpointSignature, pathID: path?.id ?? legacyWARP?.routeID,
                    sampleBytes: sample.bytes)
                persist()
                let rate = sample.mebibytesPerSecond.formatted(.number.precision(.fractionLength(2)))
                let size = sample.isComplete ? "" : " · 部分样本 \(sample.bytes / 1024) KiB"
                return "\(node.displayName) · 下载 \(rate) MiB/s" + size
            case .failure(let error):
                return "\(node.displayName) · " + error.localizedDescription
            }
        }
    }

    private func runSingleProbe(_ id: String, title: String,
                                probe: (HarborProxyNode, HarborLatencyCancellation) async -> String) async {
        guard configurationLoaded, !latencyTesting, !busy, !shuttingDownConnection,
              let node = nodes.first(where: { $0.id == id }) else { return }
        let cancellation = HarborLatencyCancellation()
        latencyCancellation = cancellation
        latencyTesting = true
        latencyBatchIDs = [id]
        latencyTestingIDs = [id]
        latencyCompleted = 0
        latencyTotal = 1
        latencySummary = "正在进行\(title)"
        defer {
            latencyCancellation = nil
            latencyTesting = false
            latencyStopping = false
            latencyBatchIDs = []
            latencyTestingIDs = []
        }
        let summary = await probe(node, cancellation)
        latencyCompleted = cancellation.isCancelled || Task.isCancelled ? 0 : 1
        latencySummary = latencyCompleted == 0 ? "\(title)已取消" : summary
    }

    private func measureDownload(port: Int, seconds: Int, cancellation: HarborLatencyCancellation)
        async -> Result<HarborProxyDownload.Sample, any Error> {
        guard let lease = await HarborProbeBudget.requests.acquire(cancellation) else {
            return .failure(HarborProxyError.invalid("下载测速资源暂不可用"))
        }
        let result: Result<HarborProxyDownload.Sample, any Error>
        do {
            result = .success(try await HarborProxyDownload.measure(port: port, seconds: seconds,
                cancelled: { cancellation.isCancelled }))
        } catch { result = .failure(error) }
        await HarborProbeBudget.requests.release(lease)
        return result
    }

    private func proxyResultIsUntested(_ id: String) -> Bool {
        probeResults[id]?.realTested != true
    }

    /// Failed results expire quickly and are retried when the app becomes
    /// active or wakes. Successful nodes are never swept on a timer.
    private func retryDueFailedNodes() async {
        guard bootstrapped, !busy, !latencyTesting, mihomoInstalled else { return }
        // Retest only the currently active node. Waking the laptop or
        // foregrounding the app must not launch a full failed-subscription sweep.
        guard let id = activeNodeID,
              probeResults[id]?.shouldRetryFailure() == true else { return }
        await testRealLatency([id])
    }

    /// Retained for existing callers: latency without an explicit kind means
    /// the stronger end-to-end HTTPS measurement.
    func testLatency(_ ids: [String]) async {
        await testRealLatency(ids)
    }

    private struct SubscriptionProbeFinalization {
        let subscriptionID: String
        let newNodeIDs: Set<String>
        let initialImport: Bool
    }

    private func testLatency(
        _ ids: [String], finalization: SubscriptionProbeFinalization? = nil, nativeOnly: Bool = false
    ) async {
        guard configurationLoaded, !latencyTesting, !busy, !connectionTransition, !shuttingDownConnection else { return }
        let relayPath = preferredVPNGatePath
        let measurementEpoch = connectionCoordinator.networkEpoch
        let ordinaryTarget = ordinaryProbeTarget
        let indexed = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let candidates = ids.compactMap { id -> HarborProxyNode? in
            guard seen.insert(id).inserted, let node = indexed[id],
                  !nativeOnly || HarborMihomoCatalog.permitsAutomaticProbes(protocolName: node.protocolName) else { return nil }
            return node
        }
        let hasCore = availableCores()
        let canTestRelays = mihomoInstalled
        let supported = candidates.filter { $0.protocolName == "openvpn" ? canTestRelays : hasCore($0) }
        let targets = supported.enumerated().sorted { lhs, rhs in
            let first = probeResults[lhs.element.id]?.effectiveRealCheckedAt ?? .distantPast
            let second = probeResults[rhs.element.id]?.effectiveRealCheckedAt ?? .distantPast
            return first == second ? lhs.offset < rhs.offset : first < second
        }.map(\.element)
        let untested = candidates.count - targets.count
        guard !targets.isEmpty else {
            if untested > 0 { latencySummary = "所选节点暂不能使用 Mihomo 测速" }
            return
        }
        latencyTesting = true
        latencyBatchIDs = Set(targets.map(\.id))
        latencyCompleted = 0
        latencyTotal = targets.count
        let cancellation = HarborLatencyCancellation()
        latencyCancellation = cancellation
        automaticLatencyRunning = nativeOnly
        latencySummary = "正在准备测试 \(targets.count) 个连接配置"
        let relayCount = targets.filter { $0.protocolName == "openvpn" }.count
        let limits = probeLimits
        let relayParallelism = min(limits.vpnGateParallelism, HarborProxyLatencyPolicy.openVPNParallelCount(
            processors: ProcessInfo.processInfo.activeProcessorCount, physicalMemory: ProcessInfo.processInfo.physicalMemory))
        let budget = relayCount == 0 ? HarborProxyLatencyPolicy.batchDeadlineSeconds
            : HarborProxyLatencyPolicy.vpnGateBatchDeadlineSeconds(nodeCount: relayCount, parallelCount: relayParallelism)
        let relayTimeout = limits.vpnGateTimeout * 1_000
        let timer = Task {
            do { try await Task.sleep(for: .seconds(budget)) } catch { return }
            if latencyCancellation === cancellation {
                latencyStopping = true
                latencySummary = "已到本轮时间上限，正在结束剩余测试"
                cancellation.cancel()
            }
        }
        defer {
            timer.cancel()
            latencyTesting = false
            latencyStopping = false
            automaticLatencyRunning = false
            latencyBatchIDs = []
            latencyCurrentID = nil
            latencyTestingIDs = []
            latencyCancellation = nil
            persist()
        }

        let root = root
        let ordinary = targets.filter { $0.protocolName != "openvpn" && !HarborIndependentWARP.isBuiltIn($0) }
        let warpTargets = targets.filter(HarborIndependentWARP.isBuiltIn)
        if mihomoState?.ready == true, !connectionTransition {
            // On relaunch the UI has no in-memory catalog mapping yet.
            // Reconcile once, never infer a loaded node from its ID alone.
            if ordinary.contains(where: { mihomoCatalogSignatures[$0.id] != $0.endpointSignature }),
               !activationInProgress, !cancellation.isCancelled {
                _ = try? await synchronizeMihomoCatalog()
            }
        }
        let native = ordinary.filter { mihomoState?.ready == true &&
            mihomoCatalogSignatures[$0.id] == $0.endpointSignature }
        let nativeIDs = Set(native.map(\.id))
        let isolatedNative = ordinary.filter {
            !nativeIDs.contains($0.id) && mihomoInstalled && (try? HarborMihomoCatalog.outbound(for: $0)) != nil
        }
        let relays = targets.filter { $0.protocolName == "openvpn" }
        var available = 0
        var unavailable = 0
        var skipped = 0
        var lastFailure: String?
        func save(_ node: HarborProxyNode, _ report: HarborNodeDelayReport,
                  routeID: String?) {
            guard !cancellation.isCancelled, !Task.isCancelled,
                  connectionCoordinator.networkEpoch == measurementEpoch else { return }
            if node.protocolName == "openvpn", preferredVPNGatePath?.id != relayPath?.id {
                lastFailure = "VPN Gate 测速路线已变化"
                cancelLatencyTests()
                return
            }
            guard let current = nodes.first(where: { $0.id == node.id }),
                  current.endpointSignature == node.endpointSignature else { return }
            latencyCompleted += 1
            if let failure = report.failure { lastFailure = failure }
            guard report.performed else {
                skipped += 1
                return
            }
            let previous = probeResults[node.id]
            let sameRoute = previous?.probeRouteID == routeID &&
                (previous?.effectiveRealCheckedAt ?? .distantPast) >= probeNetworkChangedAt
            let countsAsFailure = report.milliseconds == nil && report.vpnGateMeasurement?.firstResponseMilliseconds == nil
                && report.issue?.countsAsNetworkFailure != false
            let sameTarget = node.protocolName == "openvpn" || previous?.measurementTarget == ordinaryTarget.absoluteString
            let priorFailures = sameRoute && sameTarget ? (previous?.consecutiveRealFailures ?? 0) : 0
            let failures = countsAsFailure ? min(max(0, priorFailures), 4) + 1 : 0
            var result = HarborProxyProbeResult(
                milliseconds: report.milliseconds, checkedAt: .now,
                realTested: true, realFailureReason: report.failure,
                consecutiveRealFailures: failures, probeRouteID: routeID)
            result.coldStartMilliseconds = report.coldStartMilliseconds
            result.vpnGateMeasurement = report.vpnGateMeasurement
            result.issue = report.issue
            if node.protocolName != "openvpn" { result.measurementTarget = ordinaryTarget.absoluteString }
            result.lastSuccessfulAt = report.milliseconds != nil || report.vpnGateMeasurement?.firstResponseMilliseconds != nil
                ? result.checkedAt : (sameRoute && sameTarget ? previous?.lastSuccessfulAt : nil)
            if node.security.hasPrefix("vpngate-"), let routeID, routeID.hasPrefix("underlay:") {
                store.lastVPNGateUnderlayProbeRouteID = routeID
            }
            probeResults[node.id] = result
            if result.isUsable() { available += 1 }
            if result.isConfirmedUnavailable { unavailable += 1 }
        }

        if !native.isEmpty, !cancellation.isCancelled {
            latencySummary = "正在使用常驻核心并发测速"
            let available = HarborProxyLatencyPolicy.probeRequestLimit - HarborProxySharedProbeBudget.reservedForHealth
            await runLatencyPass(native, limit: min(limits.ordinaryParallelism, available), cancellation: cancellation) { node in
                let request = Task {
                    try await HarborProxyAgentClient.shared.delayMihomo(id: node.id,
                        timeoutMilliseconds: limits.ordinaryTimeout * 1000, endpointSignature: node.endpointSignature,
                        target: ordinaryTarget)
                }
                let observer = cancellation.observe { request.cancel() }
                defer { if let observer { cancellation.removeObserver(observer) } }
                do {
                    let delay = try await request.value
                    return .succeeded(delay)
                } catch HarborProxyAgentClient.Failure.remote("PROBE_TARGET_FAILED") {
                    return .failed("测试站点超时或代理握手失败")
                } catch HarborProxyAgentClient.Failure.remote("PROBE_UNEXPECTED_STATUS") {
                    var report = HarborNodeDelayReport.failed(HarborProxyProbeIssue.unexpectedStatus.title)
                    report.issue = .unexpectedStatus
                    return report
                } catch let error as HarborProxyAgentClient.Failure {
                    return .skipped(error.localizedDescription)
                } catch {
                    return .skipped("测速接口未响应")
                }
            } finish: { node, result in
                // A concurrent Provider change must not attribute a probe
                // result to another endpoint with the same ID.
                let outcome: HarborNodeDelayReport = mihomoCatalogSignatures[node.id] == node.endpointSignature
                    ? result : .skipped("内核节点目录变化，本次测速已作废")
                save(node, outcome, routeID: nil)
            }
        }
        let ordinaryBatchSize = HarborMihomoProbeConfiguration.ordinaryBatchLimit
        for start in stride(from: 0, to: isolatedNative.count, by: ordinaryBatchSize) {
            guard !cancellation.isCancelled, !Task.isCancelled else { break }
            let group = Array(isolatedNative[start..<min(start + ordinaryBatchSize, isolatedNative.count)])
            latencySummary = "正在使用隔离 Mihomo 测速（不改变当前代理）"
            guard let batch = await HarborMihomoProbeBatch.start(nodes: group, root: root,
                cancellation: cancellation) else {
                lastFailure = "隔离测速核心未就绪，保留原测速结果"
                break
            }
            await runLatencyPass(group, limit: limits.ordinaryParallelism, cancellation: cancellation) { node in
                await batch.measure(node, timeoutMilliseconds: limits.ordinaryTimeout * 1000, target: ordinaryTarget)
            } finish: { node, report in
                save(node, report, routeID: nil)
            }
            guard await batch.close() else {
                lastFailure = "隔离测速资源尚未完全回收"
                break
            }
        }

        for node in warpTargets where !cancellation.isCancelled && !Task.isCancelled {
            if activeNodeID == node.id, running, let port = localPort {
                let generation = connectionGeneration
                let result = await HarborNodeLatencyTester.measureHTTP(httpPort: port, cancellation: cancellation,
                    target: ordinaryTarget)
                if generation == connectionGeneration, activeNodeID == node.id { save(node, result, routeID: nil) }
                continue
            }
            if activePathUsesWARP {
                lastFailure = "当前 VPN Gate 链路已使用 WARP，保留原连接"
                continue
            }
            let legacy: HarborWARPProfile?
            if HarborWARPWireGuardProfile.isImportedNode(node) {
                legacy = nil
            } else if let account = store.warpAccount, let endpoint = store.warpEndpoint,
                      endpoint.isValid, (try? account.validate()) != nil {
                legacy = HarborWARPProfile(account: account, endpoint: endpoint)
            } else {
                lastFailure = "WARP 尚未配置；未自动注册或扫描"
                continue
            }
            latencySummary = "正在隔离测试 WARP"
            guard let batch = await HarborMihomoProbeBatch.start(nodes: [node], root: root,
                cancellation: cancellation, legacyWARP: legacy) else {
                lastFailure = "WARP 隔离测速核心未就绪"
                continue
            }
            let route = legacy?.routeID ?? "wireguard:" + node.endpointSignature
            await runLatencyPass([node], limit: 1, cancellation: cancellation) { node in
                await batch.measure(node, target: ordinaryTarget)
            } finish: { node, report in
                save(node, report, routeID: route)
            }
            if !(await batch.close()) { lastFailure = "WARP 测速资源尚未完全回收" }
        }

        if !relays.isEmpty, !cancellation.isCancelled, !Task.isCancelled {
            if let path = relayPath {
                latencySummary = path.base == nil ? "正在直连测试 VPN Gate" : "正在通过当前节点测试 VPN Gate"
                let valid = relays.filter { node in
                    let compatible = (try? HarborNativeOpenVPN.outbound(for: node, name: "check", allowLegacyDefaults: true)) != nil
                    if let issue = compatible ? path.issue(for: node) : .incompatibleConfiguration {
                        var report = HarborNodeDelayReport.failed(issue.title)
                        report.issue = issue
                        save(node, report, routeID: path.id)
                        return false
                    }
                    return true
                }
                let underlay = path.probeUnderlay
                let batchSize = HarborMihomoProbeConfiguration.batchLimit
                for start in stride(from: 0, to: valid.count, by: batchSize) {
                    guard !cancellation.isCancelled, !Task.isCancelled else { break }
                    let group = Array(valid[start..<min(start + batchSize, valid.count)])
                    guard let batch = await HarborMihomoProbeBatch.start(nodes: group, root: root,
                        cancellation: cancellation, underlay: underlay) else {
                        lastFailure = "VPN Gate 隔离测速核心未就绪，未将节点标记为失败"
                        break
                    }
                    await runLatencyPass(group, limit: relayParallelism, cancellation: cancellation) { node in
                        await batch.measure(node, timeoutMilliseconds: relayTimeout, verifyRelayDownload: false)
                    } finish: { node, report in
                        save(node, report, routeID: path.id)
                    }
                    guard await batch.close() else {
                        lastFailure = "隔离测速进程或文件尚未完全回收，已停止后续批次"
                        break
                    }
                }
            } else {
                lastFailure = vpnGatePathUnavailable
                latencySummary = vpnGatePathUnavailable
            }
            proxyAudit("vpngate_probe_summary", note: "total=\(relays.count) completed=\(latencyCompleted) cancelled=\(cancellation.isCancelled)")
        }

        if let finalization, !cancellation.isCancelled, !Task.isCancelled,
           skipped == 0, latencyCompleted == latencyTotal {
            finalizeSubscriptionProbes(finalization)
        }
        if cancellation.isCancelled || Task.isCancelled {
            latencySummary = "测速已结束：完成 \(latencyCompleted)/\(latencyTotal)；未完成的节点保留上次结果"
            if let lastFailure { latencySummary += "；" + lastFailure }
        } else {
            latencySummary = "测速完成：通过 \(available)，待复测 \(latencyCompleted - available - unavailable - skipped)，不可用 \(unavailable)"
            if skipped > 0 { latencySummary += "，未测试 \(skipped)" }
            if untested > 0 { latencySummary += "；\(untested) 个配置缺少内核，未测试" }
            if let lastFailure { latencySummary += "；" + lastFailure }
        }
    }

    private func runLatencyPass(
        _ targets: [HarborProxyNode], limit: Int, cancellation: HarborLatencyCancellation,
        measure: @escaping @Sendable (HarborProxyNode) async -> HarborNodeDelayReport,
        finish: (HarborProxyNode, HarborNodeDelayReport) -> Void
    ) async {
        guard !cancellation.isCancelled, !Task.isCancelled else { return }
        var queue = HarborProxyLatencyQueue(count: targets.count, limit: limit)
        await withTaskGroup(of: (HarborProxyNode, HarborNodeDelayReport).self) { group in
            @MainActor func submit(_ index: Int) {
                let node = targets[index]
                latencyTestingIDs.insert(node.id)
                latencyCurrentID = node.id
                group.addTask { (node, await measure(node)) }
            }
            for index in queue.initialIndices() { submit(index) }
            while let (node, result) = await group.next() {
                latencyTestingIDs.remove(node.id)
                guard !cancellation.isCancelled, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                finish(node, result)
                if let index = queue.nextIndex() { submit(index) }
            }
        }
    }
    func refreshExitLocations(for ids: [String]) {
        guard configurationLoaded, !busy, !exitGeoUpdating, !exitGeoCleaningUp,
              !shuttingDownConnection else { return }
        let requested = Set(ids)
        let hasCore = availableCores()
        let candidates = nodes.filter {
            requested.contains($0.id) && hasCore($0) && !HarborIndependentWARP.isBuiltIn($0)
        }
        guard !candidates.isEmpty else {
            exitGeoSummary = "没有可检测的配置，请检查节点和内核"
            return
        }
        exitGeoManualIDs = Set(candidates.map(\.id))
        exitGeoUnrecognizedIDs.subtract(exitGeoManualIDs)
        for id in exitGeoManualIDs { exitGeoFailureReasons.removeValue(forKey: id) }
        exitGeoForcedIDs.formUnion(exitGeoManualIDs)
        let manualGeneration = UUID()
        exitGeoManualGeneration = manualGeneration
        exitGeoWatchdog?.cancel()
        let timeoutSeconds = HarborProxyGeoIPPolicy.exitBatchDeadlineSeconds(nodeCount: candidates.count)
        exitGeoWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
            catch { return }
            self?.finishExitGeoRefreshEarly(generation: manualGeneration, reason: "超时")
        }
        exitGeoUpdating = true
        exitGeoCompleted = 0
        exitGeoTotal = candidates.count
        exitGeoManualSucceeded = 0
        exitGeoManualNotStarted = 0
        exitGeoSummary = "正在识别出口地区：0/\(exitGeoTotal)"
        enqueueExitGeoRefresh(for: candidates)
    }

    /// Exit discovery uses a separate queue and isolated probe sessions.
    private func enqueueExitGeoRefresh(for candidates: [HarborProxyNode]) {
        guard !shuttingDownConnection, !exitGeoCleaningUp else { return }
        let now = Date.now
        let hasCore = availableCores()
        // All callers supply a snapshot of nodes on this actor. The worker
        // checks their identity again after its network requests complete.
        for current in candidates {
            guard !exitGeoPendingIDs.contains(current.id), !exitGeoInFlightIDs.contains(current.id),
                  hasCore(current), !HarborIndependentWARP.isBuiltIn(current) else { continue }
            let serverIP = nodeServerLocations[current.host.lowercased()]?.ip
            if let cached = nodeExitLocations[current.id],
               !cached.needsRefresh(for: current, resolvedServerIP: serverIP),
               !exitGeoForcedIDs.contains(current.id) { continue }
            if let attempted = exitGeoAttemptedAt[current.id],
               now.timeIntervalSince(attempted) < HarborProxyGeoIPPolicy.retryInterval(
                   afterFailures: exitGeoFailureCounts[current.id] ?? 1
               ), !exitGeoForcedIDs.contains(current.id) {
                continue
            }
            exitGeoPendingIDs.insert(current.id)
        }
        guard !exitGeoPendingIDs.isEmpty, exitGeoTask == nil else { return }
        let generation = UUID()
        exitGeoBatchGeneration = generation
        exitGeoTask = Task(priority: .utility) { [weak self] in
            await HarborProbeScope.$priority.withValue(.geoIP) {
                await self?.runExitGeoQueue(generation: generation)
            }
        }
    }

    /// A canceled or timed-out batch must not modify state owned by the next.
    private func runExitGeoQueue(generation: UUID) async {
        defer {
            if exitGeoBatchGeneration == generation {
                exitGeoBatchGeneration = nil
                exitGeoInFlightIDs.removeAll()
                exitGeoCancellation = nil
                exitGeoTask = nil
                exitGeoCleaningUp = false
            }
        }
        while !Task.isCancelled, exitGeoBatchGeneration == generation,
              !exitGeoPendingIDs.isEmpty {
            // Bound the number of listeners and the impact of one invalid
            // profile. Prefer explicit requests over queued automatic work.
            exitGeoPendingIDs.formIntersection(Set(nodes.map(\.id)))
            let pending = nodes.filter { exitGeoPendingIDs.contains($0.id) }
            let manual = pending.filter { exitGeoManualIDs.contains($0.id) }.enumerated().sorted { lhs, rhs in
                let first = exitGeoAttemptedAt[lhs.element.id] ?? .distantPast
                let second = exitGeoAttemptedAt[rhs.element.id] ?? .distantPast
                return first == second ? lhs.offset < rhs.offset : first < second
            }.map(\.element)
            let ordered = manual
                + pending.filter { !exitGeoManualIDs.contains($0.id) }
            let candidates = Array(ordered.prefix(HarborProxyGeoIPPolicy.exitBatchSize))
            exitGeoPendingIDs.subtract(candidates.map(\.id))
            let now = Date.now
            let due = candidates.filter { node in
                let serverIP = nodeServerLocations[node.host.lowercased()]?.ip
                let needsRefresh = nodeExitLocations[node.id]?.needsRefresh(
                    for: node, resolvedServerIP: serverIP
                ) ?? true
                let retryAllowed = exitGeoAttemptedAt[node.id].map {
                    now.timeIntervalSince($0) >= HarborProxyGeoIPPolicy.retryInterval(
                        afterFailures: exitGeoFailureCounts[node.id] ?? 1
                    )
                } ?? true
                return (needsRefresh && retryAllowed) || exitGeoForcedIDs.contains(node.id)
            }
            guard !due.isEmpty else { continue }
            exitGeoInFlightIDs = Set(due.map(\.id))
            for node in due { exitGeoAttemptedAt[node.id] = now }
            let cancellation = HarborLatencyCancellation()
            exitGeoCancellation = cancellation
            // A lone automatic refresh can reuse the active listener. Manual
            // batches always use isolated inbounds so node switches cannot
            // attribute an exit IP to the wrong profile.
            let livePort = due.count == 1 && due[0].id == activeNodeID
                && !exitGeoManualIDs.contains(due[0].id) && running && healthy && !connectionTransition
                ? localPort.map { $0 + 1 } : nil
            let liveGeneration = connectionGeneration
            let activeRoute = currentVPNGateRouteID
            let geoRoot = root
            let relayPath = preferredVPNGatePath
            let missingRelayPath = vpnGatePathUnavailable
            let activeWireGuardCredential = running && activeNode?.protocolName == "wireguard" ? activeNode?.credential : nil
            let inspect: @Sendable (HarborProxyNode) async
                -> (HarborProxyNode, HarborNodeExitGeoReport, String?) = { node in
                if let livePort {
                    return (node, .probed(await HarborNodeGeoIPResolver.exitLocation(
                        socksPort: livePort, cancellation: cancellation)), activeRoute)
                }
                if node.protocolName == "openvpn" {
                    guard let relayPath else { return (node, .notStarted(missingRelayPath), nil) }
                    if let issue = relayPath.issue(for: node) { return (node, .notStarted(issue.title), relayPath.id) }
                    let underlay = relayPath.probeUnderlay
                    guard let isolated = await HarborMihomoProbeBatch.start(nodes: [node], root: geoRoot,
                        cancellation: cancellation, underlay: underlay, exposeProxy: true) else {
                        return (node, .notStarted("VPN Gate 隔离出口入口未就绪"), relayPath.id)
                    }
                    let location: HarborProxyIPLocation?
                    if let port = isolated.proxyPort {
                        location = await HarborNodeGeoIPResolver.exitLocation(socksPort: port, cancellation: cancellation)
                    } else { location = nil }
                    await isolated.close()
                    return (node, .probed(location), relayPath.id)
                }
                if node.protocolName == "wireguard", node.credential == activeWireGuardCredential {
                    return (node, .notStarted("当前链路正在使用这套 WireGuard 配置"), nil)
                }
                guard (try? HarborMihomoCatalog.outbound(for: node)) != nil else {
                    return (node, .notStarted("Mihomo 不支持此节点的出口识别"), nil)
                }
                guard let isolated = await HarborMihomoProbeBatch.start(nodes: [node], root: geoRoot,
                    cancellation: cancellation, exposeProxy: true) else {
                    return (node, .notStarted("地区识别的隔离代理入口未就绪"), nil)
                }
                let location: HarborProxyIPLocation?
                if let port = isolated.proxyPort {
                    location = await HarborNodeGeoIPResolver.exitLocation(socksPort: port, cancellation: cancellation)
                } else {
                    location = nil
                }
                await isolated.close()
                return (node, .probed(location), nil)
            }

            var queue = HarborProxyLatencyQueue(
                count: due.count, limit: HarborProxyGeoIPPolicy.exitParallelCount
            )
            var renamedSubscriptions = Set<String>()
            await withTaskGroup(of: (HarborProxyNode, HarborNodeExitGeoReport, String?).self) { group in
                for index in queue.initialIndices() {
                    let target = due[index]
                    group.addTask { await inspect(target) }
                }
                while let (target, report, routeID) = await group.next() {
                    guard exitGeoBatchGeneration == generation,
                          !Task.isCancelled, !cancellation.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    if let index = queue.nextIndex() {
                        let next = due[index]
                        group.addTask { await inspect(next) }
                    }
                    guard let latest = nodes.first(where: { $0.id == target.id }),
                          latest.endpointSignature == target.endpointSignature else { continue }
                    if livePort != nil && (activeNodeID != target.id || connectionGeneration != liveGeneration) {
                        if exitGeoForcedIDs.contains(target.id) { exitGeoPendingIDs.insert(target.id) }
                        continue
                    }
                    let manuallyRequested = exitGeoManualIDs.remove(target.id) != nil
                    exitGeoForcedIDs.remove(target.id)
                    if manuallyRequested {
                        if report.started {
                            exitGeoCompleted += 1
                        } else {
                            exitGeoManualNotStarted += 1
                        }
                        exitGeoSummary = "正在识别出口地区：已检测 \(exitGeoCompleted)/\(exitGeoTotal)"
                        if exitGeoManualNotStarted > 0 {
                            exitGeoSummary += "，检测代理未启动 \(exitGeoManualNotStarted)"
                        }
                    }
                    guard let observed = report.location else {
                        exitGeoFailureCounts[target.id, default: 0] += 1
                        exitGeoFailureReasons[target.id] = report.failure
                        if manuallyRequested { exitGeoUnrecognizedIDs.insert(target.id) }
                        continue
                    }
                    exitGeoFailureReasons[target.id] = report.failure
                    if observed.verifiedCountryCode != nil {
                        exitGeoUnrecognizedIDs.remove(target.id)
                        if manuallyRequested { exitGeoManualSucceeded += 1 }
                        exitGeoFailureCounts.removeValue(forKey: target.id)
                        exitGeoAttemptedAt.removeValue(forKey: target.id)
                    } else {
                        exitGeoUnrecognizedIDs.insert(target.id)
                        exitGeoFailureCounts[target.id, default: 0] += 1
                    }
                    nodeExitLocations[target.id] = HarborProxyExitLocation(
                        location: observed, endpointSignature: target.endpointSignature,
                        resolvedServerIP: nodeServerLocations[latest.host.lowercased()]?.ip, probeRouteID: routeID
                    )
                    if !latest.subscriptionID.isEmpty {
                        renamedSubscriptions.insert(latest.subscriptionID)
                    }
                }
            }
            for id in renamedSubscriptions { refreshAutomaticNames(for: id) }
            persist()
            if Task.isCancelled || exitGeoBatchGeneration != generation {
                cancellation.cancel()
            }
            exitGeoInFlightIDs.removeAll()
        }
        guard exitGeoBatchGeneration == generation, !Task.isCancelled else { return }
        if exitGeoUpdating {
            // If a node was skipped or disappeared, count it as unresolved
            // rather than leaving the UI in an unending "23/24" state.
            exitGeoUnrecognizedIDs.formUnion(exitGeoManualIDs)
            // The actual completed count remains visible after finishing.
            exitGeoWatchdog?.cancel()
            exitGeoWatchdog = nil
            exitGeoManualGeneration = nil
            exitGeoSummary = "出口地区识别结束：已检测 \(exitGeoCompleted)/\(exitGeoTotal)，确认 \(exitGeoManualSucceeded)"
            if exitGeoManualNotStarted > 0 {
                exitGeoSummary += "；\(exitGeoManualNotStarted) 个检测代理未启动，可查看节点地区提示"
            } else if exitGeoManualSucceeded < exitGeoTotal {
                exitGeoSummary += "；未确认的节点可查看地区提示后重试"
            }
            exitGeoUpdating = false
            exitGeoManualIDs.removeAll()
            exitGeoForcedIDs.removeAll()
        }
        scheduleExitGeoRetry()
    }

    /// Called by the manual batch watchdog or the Stop button. This is a
    /// presentation deadline, not a claim that a network request succeeded.
    /// Remaining nodes are explicitly marked "未识别" and can be retried.
    private func finishExitGeoRefreshEarly(generation: UUID, reason: String) {
        guard exitGeoManualGeneration == generation, exitGeoUpdating else { return }
        let unresolved = exitGeoManualIDs
        if reason == "超时" {
            for id in unresolved {
                exitGeoFailureCounts[id, default: 0] += 1
                exitGeoFailureReasons[id] = "本次地区识别超时，尚未完成"
            }
        }
        exitGeoForcedIDs.subtract(unresolved)
        exitGeoPendingIDs.subtract(unresolved)
        exitGeoManualIDs.removeAll()
        exitGeoUpdating = false
        // Keep the real number completed: a stopped node is not "tested".
        exitGeoManualGeneration = nil
        exitGeoWatchdog?.cancel()
        exitGeoWatchdog = nil
        exitGeoCleaningUp = exitGeoTask != nil
        exitGeoCancellation?.cancel()
        exitGeoTask?.cancel()
        exitGeoPendingIDs.removeAll()
        exitGeoSummary = "出口地区识别\(reason)：完成 \(exitGeoCompleted)/\(exitGeoTotal)；未完成的节点保留上次结果"
    }

    func cancelExitGeoRefresh() {
        guard let generation = exitGeoManualGeneration else { return }
        finishExitGeoRefreshEarly(generation: generation, reason: "已停止")
    }

    private func cancelAllExitGeoWork() {
        cancelExitGeoRefresh()
        exitGeoCancellation?.cancel()
        exitGeoTask?.cancel()
        exitGeoRetryTask?.cancel()
        exitGeoRetryTask = nil
        exitGeoPendingIDs.removeAll()
    }

    /// One sleeping task at most; retries only the currently connected exit,
    /// with 10s/1m/10m/1h backoff, not every node on a periodic sweep.
    private func scheduleExitGeoRetry() {
        exitGeoRetryTask?.cancel()
        exitGeoRetryTask = nil
        guard running, healthy, let activeNodeID,
              let count = exitGeoFailureCounts[activeNodeID], count <= 4,
              let attempted = exitGeoAttemptedAt[activeNodeID] else { return }
        let due = attempted.addingTimeInterval(
            HarborProxyGeoIPPolicy.retryInterval(afterFailures: count))
        let milliseconds = Int(max(0, due.timeIntervalSinceNow) * 1_000)
        exitGeoRetryTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.exitGeoRetryTask = nil
            if let activeNode = self.activeNode {
                self.enqueueExitGeoRefresh(for: [activeNode])
            }
        }
    }

    private func finalizeSubscriptionProbes(_ finalization: SubscriptionProbeFinalization) {
        var group = nodes.filter { $0.subscriptionID == finalization.subscriptionID }
        if finalization.initialImport {
            group = HarborProxySubscriptionRefreshPolicy.initialLatencyOrder(
                group, results: probeResults
            )
        } else if !finalization.newNodeIDs.isEmpty {
            let existing = group.filter { !finalization.newNodeIDs.contains($0.id) }
            let additions = HarborProxySubscriptionRefreshPolicy.initialLatencyOrder(
                group.filter { finalization.newNodeIDs.contains($0.id) }, results: probeResults
            )
            group = existing + additions
        }

        var iterator = group.makeIterator()
        nodes = nodes.map { node in
            node.subscriptionID == finalization.subscriptionID ? (iterator.next() ?? node) : node
        }
    }

    @discardableResult
    private func refreshAutomaticNames(for subscriptionID: String) -> Bool {
        let group = nodes.filter { $0.subscriptionID == subscriptionID }
        let exits = Dictionary(uniqueKeysWithValues: group.compactMap { node in
            exitLocation(for: node).map { (node.id, $0) }
        })
        let renamed = HarborProxyAutomaticName.refreshed(
            group, results: probeResults, locations: nodeServerLocations,
            exitLocationsByNodeID: exits
        )
        guard group != renamed else { return false }
        var iterator = renamed.makeIterator()
        nodes = nodes.map { node in
            node.subscriptionID == subscriptionID ? (iterator.next() ?? node) : node
        }
        return true
    }

    func cancelLatencyTests() {
        guard latencyTesting, !latencyStopping, let cancellation = latencyCancellation else { return }
        latencyStopping = true
        latencySummary = "正在停止测速并释放探测资源…"
        cancellation.cancel()
    }

    var canSetSystemProxyPreference: Bool {
        configurationLoaded && !busy && !bootstrapping && !quittingApplication && !connectionTransition &&
            !activationInProgress && !shuttingDownConnection
    }

    func setSystemProxyPreference(_ enabled: Bool) async {
        guard canSetSystemProxyPreference else { return }
        guard enabled else {
            await clearSystemProxy()
            return
        }
        connectionTransition = true
        systemProxyChanging = true
        defer {
            connectionTransition = false
            systemProxyChanging = false
        }
        systemProxyChangeError = nil
        autoManageSystemProxy = true
        persist()
        if mihomoState?.selectedID != nil || healthy {
            await applySystemProxy()
        }
    }

    private func applySystemProxy(policy: RoutingPolicy? = nil) async {
        guard autoManageSystemProxy, running, let localPort,
              (mihomoState.map { $0.ready && $0.httpPort == localPort && $0.selectedID != nil } ?? healthy)
        else { detail = "请先启动代理并确认本地监听入口就绪"; return }
        if systemManaged && HarborSystemProxy.isOwned() { return }
        let generation = connectionGeneration
        let rules: RoutingPolicy
        if let policy = policy ?? activePolicy { rules = policy }
        else { rules = await desiredRoutingPolicy() }
        guard generation == connectionGeneration, !shuttingDownConnection else { return }
        do {
            let conflicts = try await HarborSystemProxy.enable(port: localPort, forcedProxyDomains: rules.forcedDomains,
                automaticBypass: rules.localHosts, residentRouting: hasMihomoRuntime)
            systemBypassSyncFailed = false
            showSystemRoutingConflicts(conflicts)
            for _ in 0..<10 where !HarborSystemProxy.isOwned() {
                do { try await Task.sleep(for: .milliseconds(60)) } catch { break }
            }
            guard generation == connectionGeneration else { return }
            systemManaged = HarborSystemProxy.isOwned()
            systemProxyChangeError = systemManaged ? nil : "当前网络未采用 Harbor 系统代理"
            detail = systemManaged ? "已接管 macOS 系统代理" : "本地节点已连接，但当前网络未采用 Harbor 系统代理"
        } catch {
            systemManaged = false
            systemProxyChangeError = error.localizedDescription
            detail = "本地节点已连接，但系统代理未接管：" + error.localizedDescription
        }
        refreshSystemProxyState()
    }

    private func showSystemRoutingConflicts(_ domains: [String]) {
        let listed = domains.prefix(3).joined(separator: "、")
        let suffix = domains.count > 3 ? "等 \(domains.count) 项" : ""
        let warning = domains.isEmpty ? nil : "macOS 代理例外优先，\(listed)\(suffix)的部分请求可能直连。"
        if systemRoutingWarning != warning { systemRoutingWarning = warning }
    }

    func clearSystemProxy() async {
        guard !connectionTransition, !shuttingDownConnection else { return }
        connectionTransition = true
        systemProxyChanging = true
        defer {
            connectionTransition = false
            systemProxyChanging = false
        }
        do {
            try await HarborSystemProxy.restore()
            if let migrationGateway, await migrationGateway.stop() { self.migrationGateway = nil }
            systemManaged = false
            autoManageSystemProxy = false
            systemProxyChangeError = nil
            persist()
            detail = "原系统代理设置已恢复"
        } catch {
            systemProxyChangeError = error.localizedDescription
            detail = error.localizedDescription
        }
        refreshSystemProxyState(synchronizeOwnership: true)
    }

    func prepareForApplicationQuit() async -> Bool {
        quittingApplication = true
        subscriptionRefreshTimer?.cancel()
        subscriptionRefreshTimer = nil
        automaticLatencyTimer?.cancel()
        automaticLatencyTimer = nil
        geoRefreshTask?.cancel()
        let released = await stop()
        if released {
            await HarborProxyAgentClient.shared.quitIdleHelper()
        } else {
            quittingApplication = false
            scheduleSubscriptionRefresh()
            scheduleAutomaticLatency(backoff: 60)
        }
        return released
    }

    @discardableResult
    func stop(interactive: Bool = false) async -> Bool {
        guard !shuttingDownConnection else { return false }
        if !quittingApplication, store.lastNativeSelection != nil {
            store.lastNativeSelection = nil
            persist()
        }
        bootstrapRetryTask?.cancel()
        bootstrapRetryTask = nil
        shuttingDownConnection = true
        connectionPhase = .stopping
        cancelGatewayRecovery(reset: true)
        defer {
            shuttingDownConnection = false
            connectionCoordinator.endStop()
            scheduleAutomaticLatency(backoff: 60)
            if connectionPhase == .stopping { connectionPhase = running ? (healthy ? .connected : .degraded) : .stopped }
        }
        connectionCoordinator.beginStop()
        activeHealthCancellation?.cancel()
        activationPreflightCancellation?.cancel()
        vpnGateDownloadCancellation?.cancel()
        vpnGateClassificationCancellation?.cancel()
        vpnGateClassificationTask?.cancel()
        warpRegistrationTask?.cancel()
        cancelActiveExitClassification()
        cancelLatencyTests()
        cancelAllExitGeoWork()
        let shutdownDeadline = ContinuousClock.now + .seconds(35)
        while bootstrapping || activationInProgress || connectionTransition || latencyTesting || exitGeoCleaningUp || vpnGateDownloadCancellation != nil || vpnGateClassificationCancellation != nil {
            guard ContinuousClock.now < shutdownDeadline else {
                detail = "后台操作尚未结束，当前代理已保留，请稍后重试"
                return false
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(50)) {
                    continuation.resume()
                }
            }
        }
        return await releaseOwnedProxy()
    }

    private func releaseOwnedProxy(recovered: HarborProxyAgentSnapshot? = nil) async -> Bool {
        if HarborProxyRecoveryPolicy.mustRestoreBeforeStop(hasBackup: HarborSystemProxy.hasBackup) {
            do { try await HarborSystemProxy.restore() }
            catch {
                detail = "无法恢复系统代理，退出暂缓：" + error.localizedDescription
                refreshSystemProxyState(synchronizeOwnership: true)
                return false
            }
        }
        defer { refreshSystemProxyState(synchronizeOwnership: true) }
        systemManaged = false
        do {
            if priorMihomoStage.exists { try await priorMihomoStage.retire() }
            var snapshot = recovered
            if snapshot == nil, !hasMihomoRuntime,
               FileManager.default.fileExists(atPath: HarborProxyAgentConstants.journalURL.path),
               !HarborProxyLoginPolicy.isQuiescent(root: root) {
                snapshot = try await HarborProxyAgentClient.shared.inspect()
            }
            if let snapshot, snapshot.mihomoResident == nil {
                runtimeSupervisor.adoptSnapshot(snapshot)
                for entry in snapshot.gateways {
                    let gateway = try HarborAgentGateway(httpPort: entry.port)
                    guard await gateway.stop() else { throw HarborProxyError.invalid("原代理入口尚未释放") }
                }
                guard await runtimeSupervisor.reap(excluding: []) else {
                    throw HarborProxyError.invalid("原代理进程尚未退出")
                }
                localGateway = nil
                migrationGateway = nil
            }
            guard await stopCore() else { return false }
            if FileManager.default.fileExists(atPath: legacyMigrationURL.path) {
                try FileManager.default.removeItem(at: legacyMigrationURL)
            }
            return true
        } catch {
            detail = "代理尚未断开：" + error.localizedDescription
            return false
        }
    }

    private var coreProcessAlive: Bool {
        if let state = mihomoState {
            return state.ready && state.pid != nil && state.httpPort.map {
                portListening($0) && portListening($0 + 1)
            } == true
        }
        if let gatewayBackend {
            return gatewayBackend.alive && localGateway?.isReady == true
                && localGateway?.routingBackendID == gatewayBackend.primary.id
        }
        let mainAlive = child?.isRunning == true
            || adoptedPID.map { Darwin.kill($0, 0) == 0 } == true
        let underlayAlive = underlayPort == nil
            || underlayChild?.isRunning == true
            || adoptedUnderlayPID.map { Darwin.kill($0, 0) == 0 } == true
        return mainAlive && underlayAlive
    }

    private func startLivenessMonitoring() {
        guard livenessTask == nil else { return }
        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(HarborProxyHealthPolicy.livenessInterval)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                if !self.connectionTransition && !self.shuttingDownConnection {
                    await self.reapDrainedGatewayBackends()
                }
                await self.reconcileCoreLiveness()
                if self.running, !self.mihomoWaitingForNode, self.networkOnline, self.gatewayRecoveryTask == nil,
                   !self.connectionTransition, !self.shuttingDownConnection,
                   !self.checkingConnectivity, let port = self.localPort,
                   Date().timeIntervalSince(self.lastActiveHealthCheckAt ?? .distantPast)
                    >= HarborProxyHealthPolicy.healthInterval {
                    self.checkingConnectivity = true
                    await self.finishHealthCheck(
                        port: port,
                        generation: self.connectionGeneration,
                        systemProxyInteractive: false
                    )
                }
                if self.adoptedPID != nil { self.trimRuntimeErrorLogIfNeeded() }
            }
        }
    }

    /// Trim the log of an adopted legacy process, which still writes to it.
    /// New processes only write bounded application diagnostics.
    private func trimRuntimeErrorLogIfNeeded() {
        let url = runtimeErrorLogURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.uint64Value > maxRuntimeErrorLogBytes,
              let reader = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? reader.close() }
        let end = (try? reader.seekToEnd()) ?? size.uint64Value
        let start = end > retainedRuntimeErrorTailBytes ? end - retainedRuntimeErrorTailBytes : 0
        guard (try? reader.seek(toOffset: start)) != nil,
              let recent = try? reader.read(upToCount: Int(end - start)) else { return }
        let fd = url.path.withCString { Darwin.open($0, O_WRONLY | O_TRUNC | O_APPEND) }
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        recent.withUnsafeBytes { data in
            guard let base = data.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                guard n > 0 else { break }
                written += n
            }
        }
    }

    private func reconcileCoreLiveness() async {
        guard running, !connectionTransition, !shuttingDownConnection, !activationInProgress else { return }
        if hasMihomoRuntime {
            await reconcileMihomoLiveness()
            return
        }
        if let localGateway {
            let generation = connectionGeneration
            guard let snapshot = try? await HarborProxyAgentClient.shared.inspect() else {
                guard generation == connectionGeneration, !connectionTransition,
                      !shuttingDownConnection, !activationInProgress else { return }
                healthy = false
                checkingConnectivity = false
                connectionPhase = networkOnline ? .degraded : .offline
                status = "独立代理服务暂不可达"
                if !portListening(localGateway.port) || !portListening(localGateway.port + 1) {
                    await restoreFailedSystemProxy(port: localGateway.port)
                }
                return
            }
            guard generation == connectionGeneration, !connectionTransition,
                  !shuttingDownConnection, !activationInProgress else { return }
            runtimeSupervisor.adoptSnapshot(snapshot)
            localGateway.refresh(snapshot)
            migrationGateway?.refresh(snapshot)
            if let entry = snapshot.gateways.first(where: { $0.port == localGateway.port }),
               entry.route?.primaryID != gatewayBackend?.primary.id {
                // A lost commit reply may hide a completed agent transaction.
                // Never report the previous node or destroy the committed core.
                guard adoptResidentProxy(snapshot) else {
                    healthy = false
                    detail = "代理服务路由状态尚未确认，保留内核"
                    return
                }
                healthy = false
                lastActiveHealthCheckAt = nil
                detail = "已重新同步代理服务实际路由，等待健康验证"
            }
        }
        if coreProcessAlive {
            if let activeNodeID, !runningConfigMatches(activeNodeID, path: configPath) {
                healthy = false
                status = "代理运行配置与选中节点不一致"
                detail = "运行配置发生变化，已取消已连接状态；请重新选择节点"
                proxyAudit("periodic_identity_mismatch", nodeID: activeNodeID)
                if localGateway != nil, !connectionTransition, !activationInProgress, gatewayRecoveryTask == nil {
                    await localGateway?.suspendRouting(closeExisting: true)
                    connectionPhase = .degraded
                    scheduleGatewayRecovery(gatewayHealthPolicy.recordFailure(engineUnavailable: true))
                }
            }
            return
        }
        await handleUnexpectedLegacyExit(pid: child?.processIdentifier ?? adoptedPID)
    }

    private func handleUnexpectedLegacyExit(pid: Int32?) async {
        guard !connectionTransition, !shuttingDownConnection, !intentionallyStoppingCore, running else { return }
        if let localGateway {
            guard !coreProcessAlive else { return }
            healthy = false
            checkingConnectivity = false
            // Release the original system settings if this dead route still
            // owns macOS's proxy. The loopback gateway never forwards direct.
            await restoreFailedSystemProxy(port: localGateway.port)
            await localGateway.suspendRouting(closeExisting: true)
            await migrationGateway?.suspendRouting(closeExisting: true)
            if gatewayRecoveryTask == nil || !networkOnline {
                connectionPhase = networkOnline ? .degraded : .offline
                status = networkOnline ? "代理后端异常 · 等待恢复" : "网络离线"
                if !detail.contains("macOS 网络设置") && !detail.contains("系统代理恢复失败") {
                    detail = "固定入口暂未验证，等待后台恢复"
                }
            }
            if networkOnline, gatewayRecoveryTask == nil, !activationInProgress {
                proxyAudit("gateway_backend_unavailable", nodeID: activeNodeID)
                scheduleGatewayRecovery(gatewayHealthPolicy.recordFailure(engineUnavailable: true))
            }
            return
        }
        guard let pid, HarborProxyLivenessPolicy.shouldHandleUnexpectedExit(
            running: running, intentionallyStopping: intentionallyStoppingCore,
            processMatches: pid == child?.processIdentifier || pid == adoptedPID,
            coreAlive: coreProcessAlive) else { return }
        connectionTransition = true
        defer { connectionTransition = false }
        // If an Xray crash leaves macOS pointing to dead listeners, restore
        // the previous network configuration without prompting for privileges.
        var restorationFailure: String?
        if HarborSystemProxy.hasBackup {
            do { try await HarborSystemProxy.restore() }
            catch { restorationFailure = error.localizedDescription }
        }
        _ = await stopCore()
        systemManaged = false
        activeNodeID = nil
        healthy = false
        proxyAudit("unexpected_xray_exit")
        status = "代理内核异常退出"
        detail = restorationFailure.map {
            "代理内核意外退出，系统代理未能自动恢复：\($0)。请使用代理页面的恢复操作"
        } ?? "代理内核意外退出。诊断记录：proxy-switch-diagnostics.log"
        refreshSystemProxyState(synchronizeOwnership: true)
    }

    private func stopCore() async -> Bool {
        if hasMihomoRuntime { return await stopMihomoCore() }
        if localGateway != nil || (runtimeSupervisor.hasEngines && child == nil && adoptedPID == nil) {
            return await stopGatewayCore()
        }
        if let localPort, HarborSystemProxy.referencesListener(localPort) {
            detail = "旧入口仍被系统网络服务引用，已保留内核"
            return false
        }
        intentionallyStoppingCore = true
        defer {
            intentionallyStoppingCore = false
            // A failed cleanup must not silently disable failure detection for
            // a child that is still running.
            if running && livenessTask == nil { startLivenessMonitoring() }
        }
        connectionGeneration &+= 1
        livenessTask?.cancel()
        livenessTask = nil
        healthTask?.cancel()
        healthTask = nil
        if adoptedPID != nil {
            await cleanupOrphan()
            guard !FileManager.default.fileExists(atPath: runtimeRecordURL.path) else {
                detail = "旧 Xray 进程尚未退出，不能切换节点"
                return false
            }
            adoptedPID = nil
        }
        if child == nil && FileManager.default.fileExists(atPath: runtimeRecordURL.path) {
            await cleanupOrphan()
            guard !FileManager.default.fileExists(atPath: runtimeRecordURL.path) else {
                detail = "存在未清理的 Xray 进程，不能标记为已关闭"
                return false
            }
        }
        if let child {
            guard await HarborProxyCommand.stop(child) else {
                detail = "代理内核未能退出，请手动检查进程"
                return false
            }
            self.child = nil
        }
        if let underlayChild {
            guard await HarborProxyCommand.stop(underlayChild) else {
                detail = "底座代理进程未能退出，请手动检查"
                return false
            }
            self.underlayChild = nil
        }
        if let underlayPort { HarborNodeLatencyTester.releasePortPair(underlayPort) }
        if let underlayConfigPath { try? FileManager.default.removeItem(at: underlayConfigPath) }
        underlayPort = nil
        underlayConfigPath = nil
        adoptedUnderlayPID = nil
        activeWARPProfile = nil
        activePolicy = nil
        warpExitIP = nil
        if let configPath { try? FileManager.default.removeItem(at: configPath) }
        try? FileManager.default.removeItem(at: runtimeRecordURL)
        configPath = nil; localPort = nil
        activeNodeID = nil
        running = false; healthy = false; checkingConnectivity = false; status = "已关闭"
        refreshSystemProxyState()
        return true
    }

    private func stopGatewayCore() async -> Bool {
        let legacyPorts = [localGateway?.port, migrationGateway?.port].compactMap { $0 }
        guard !legacyPorts.contains(where: HarborSystemProxy.referencesListener) else {
            detail = "系统代理仍使用原入口，已保留监听服务"
            return false
        }
        connectionGeneration &+= 1
        livenessTask?.cancel()
        livenessTask = nil
        healthTask?.cancel()
        healthTask = nil
        if let localGateway, !(await localGateway.stop()) {
            detail = "固定入口停止尚未确认，已保留内核记录"; return false
        }
        if let migrationGateway, !(await migrationGateway.stop()) {
            detail = "旧固定入口停止尚未确认，已保留内核记录"; return false
        }
        migrationGateway = nil
        // An interrupted migration may still own a legacy process record.
        if FileManager.default.fileExists(atPath: runtimeRecordURL.path) {
            guard let data = try? Data(contentsOf: legacyMigrationURL),
                  let migration = try? JSONDecoder().decode(LegacyMigration.self, from: data),
                  !HarborSystemProxy.referencesListener(migration.oldPort) else {
                detail = "旧代理仍被引用或迁移记录未确认，保留旧内核"
                return false
            }
            await cleanupOrphan()
            guard !FileManager.default.fileExists(atPath: runtimeRecordURL.path) else {
                detail = "旧代理尚未清理"; return false
            }
        }
        let cleaned = await runtimeSupervisor.reap(excluding: [])
        running = false
        healthy = false
        checkingConnectivity = false
        if !cleaned {
            status = "代理清理未完成"
            detail = "内核未完全退出，保留进程记录与端口许可"
            return false
        }
        localGateway = nil
        gatewayBackend = nil
        drainingBackends.removeAll()
        child = nil
        configPath = nil
        underlayChild = nil
        underlayConfigPath = nil
        underlayPort = nil
        activeWARPProfile = nil
        activePolicy = nil
        warpExitIP = nil
        lastSuccessfulHealthCheckAt = nil
        activeNodeID = nil
        localPort = nil
        status = "已关闭"
        try? FileManager.default.removeItem(at: legacyMigrationURL)
        HarborProxyAgentClient.shared.disconnect()
        refreshSystemProxyState()
        return true
    }

    /// Only remove an orphan that matches Harbor's unique config path and executable.
    /// Never kill a PID solely because a prior runtime record contains that number.
    private func recordedLegacyXrayIsOrphan(_ record: HarborProxyProcessRecord) async -> Bool {
        await recordedProcessIsOrphan(pid: record.pid, configPath: record.configPath,
                                executablePath: record.executablePath, prefix: "runtime-")
    }

    private func recordedUnderlayIsOrphan(_ record: HarborProxyUnderlayRecord) async -> Bool {
        guard record.executablePath == root.appendingPathComponent("xray").path else { return false }
        return await recordedProcessIsOrphan(pid: record.pid, configPath: record.configPath,
                                       executablePath: record.executablePath, prefix: "underlay-")
    }

    private func recordedProcessIsOrphan(pid: Int32, configPath: String,
                                         executablePath: String, prefix: String) async -> Bool {
        let config = URL(fileURLWithPath: configPath).standardizedFileURL
        let xray = root.appendingPathComponent("xray").path
        let mihomo = root.appendingPathComponent("mihomo").path
        guard pid > 0,
              config.deletingLastPathComponent() == root.standardizedFileURL,
              config.lastPathComponent.hasPrefix(prefix),
              config.pathExtension == "json",
              executablePath == xray || executablePath == mihomo,
              Darwin.kill(pid, 0) == 0 else { return false }
        let args = ["-ww", "-p", String(pid), "-o", "ppid=", "-o", "command="]
        guard let result = try? await HarborProxyCommand.run(
            URL(fileURLWithPath: "/bin/ps"), arguments: args, timeout: 2, outputLimit: 16_384
        ), result.status == 0 else { return false }
        let output = String(decoding: result.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = output.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2, parts[0] == "1" else { return false }
        if executablePath == xray { return parts[1] == "\(xray) run -config \(configPath)" }
        return parts[1] == "\(mihomo) -d \(root.path) -f \(configPath)"
            || parts[1] == "\(mihomo) -d \(HarborMihomoInstaller.dataDirectory(root: root).path) -f \(configPath)"
    }

    private func cleanupOrphan() async {
        guard let data = try? Data(contentsOf: runtimeRecordURL),
              let record = try? JSONDecoder().decode(HarborProxyProcessRecord.self, from: data),
              record.pid > 0 else { return }
        let config = URL(fileURLWithPath: record.configPath).standardizedFileURL
        guard config.deletingLastPathComponent() == root.standardizedFileURL,
              config.lastPathComponent.hasPrefix("runtime-"),
              config.pathExtension == "json",
              (record.executablePath == root.appendingPathComponent("xray").path
               || record.executablePath == root.appendingPathComponent("mihomo").path) else {
            detail = "检测到异常的旧代理恢复记录，已停止自动清理"
            return
        }
        let isAlive = Darwin.kill(record.pid, 0) == 0
        if isAlive {
            guard let identity = HarborProcessIdentity.capture(pid: record.pid),
                  identity.executablePath == URL(fileURLWithPath: record.executablePath).resolvingSymlinksInPath().path,
                  await recordedLegacyXrayIsOrphan(record), identity.isCurrent else {
                detail = "旧 Xray 仍由其他进程管理或运行身份已变更，已停止自动清理"
                return
            }
            _ = Darwin.kill(record.pid, SIGTERM)
            for _ in 0..<20 where Darwin.kill(record.pid, 0) == 0 {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if Darwin.kill(record.pid, 0) == 0 {
                // Revalidate immediately before escalating, protecting against
                // PID reuse and accidental termination of unrelated processes.
                guard identity.isCurrent, await recordedLegacyXrayIsOrphan(record), identity.isCurrent else {
                    detail = "旧 Xray 身份发生变化，已停止自动清理"
                    return
                }
                _ = Darwin.kill(record.pid, SIGKILL)
                for _ in 0..<20 where Darwin.kill(record.pid, 0) == 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            guard Darwin.kill(record.pid, 0) != 0 else {
                detail = "旧 Xray 未退出，端口保持占用；不会自动更换端口"
                return
            }
        }
        if let underlay = record.underlay {
            let underlayConfig = URL(fileURLWithPath: underlay.configPath).standardizedFileURL
            guard underlayConfig.deletingLastPathComponent() == root.standardizedFileURL,
                  underlayConfig.lastPathComponent.hasPrefix("underlay-"),
                  underlayConfig.pathExtension == "json",
                  underlay.executablePath == root.appendingPathComponent("xray").path else {
                detail = "底座代理恢复记录异常，已停止自动清理"
                return
            }
            if Darwin.kill(underlay.pid, 0) == 0 {
                guard let identity = HarborProcessIdentity.capture(pid: underlay.pid),
                      identity.executablePath == URL(fileURLWithPath: underlay.executablePath).resolvingSymlinksInPath().path,
                      await recordedUnderlayIsOrphan(underlay), identity.isCurrent else {
                    detail = "底座代理仍由其他进程管理，已停止自动清理"
                    return
                }
                _ = Darwin.kill(underlay.pid, SIGTERM)
                for _ in 0..<20 where Darwin.kill(underlay.pid, 0) == 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if Darwin.kill(underlay.pid, 0) == 0 {
                    guard identity.isCurrent, await recordedUnderlayIsOrphan(underlay), identity.isCurrent else { return }
                    _ = Darwin.kill(underlay.pid, SIGKILL)
                    for _ in 0..<20 where identity.isCurrent {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                }
                guard Darwin.kill(underlay.pid, 0) != 0 else {
                    detail = "底座代理未能退出，已保留恢复记录"
                    return
                }
            }
            try? FileManager.default.removeItem(at: underlayConfig)
        }
        try? FileManager.default.removeItem(at: config)
        try? FileManager.default.removeItem(at: runtimeRecordURL)
    }

    /// Check for a real listening socket instead of probing with bind(). A
    /// recently closed TCP connection can keep a port in TIME_WAIT and make a
    /// bind preflight fail even though Xray can immediately listen again.
    private func portListening(_ port: Int) -> Bool {
        HarborNodeLatencyTester.canConnect(port)
    }
}
