import Foundation

public enum HarborProxyAgentConstants {
    public static let label = "com.codexharbor.proxy-agent"
    public static let appIdentifier = "com.codexharbor.app"
    public static let protocolVersion = 1
    public static let messageLimit = 1_048_576

    public static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexHarbor/NetworkProxy", isDirectory: true)
    }
    public static var journalURL: URL { root.appendingPathComponent("proxy-agent-journal.json") }
    public static var mihomoJournalURL: URL { root.appendingPathComponent("mihomo-resident.json") }
    public static var activeMarker: URL { root.appendingPathComponent("proxy-agent-active") }
}

public enum HarborProxyAgentEngineKind: String, Codable, Sendable { case xray, mihomo }

public struct HarborProxyAgentEngineRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let kind: HarborProxyAgentEngineKind
    public let port: Int
    public var identity: HarborProcessIdentity
    public let configurationPath: String
    public let configurationDigest: Data
    public let directoryPath: String
    public let dependencyIDs: Set<UUID>
    public let createdAt: Date
    public let promotedWARP: Bool

    public init(id: UUID, kind: HarborProxyAgentEngineKind, port: Int, identity: HarborProcessIdentity,
                configurationPath: String, configurationDigest: Data, directoryPath: String,
                dependencyIDs: Set<UUID>, createdAt: Date = .now, promotedWARP: Bool = false) {
        self.id = id
        self.kind = kind
        self.port = port
        self.identity = identity
        self.configurationPath = configurationPath
        self.configurationDigest = configurationDigest
        self.directoryPath = directoryPath
        self.dependencyIDs = dependencyIDs
        self.createdAt = createdAt
        self.promotedWARP = promotedWARP
    }
}

public struct HarborProxyAgentRoute: Codable, Equatable, Sendable {
    public let nodeID: String
    public let endpointSignature: String
    public let primaryID: UUID
    public let underlayID: UUID?
    public let underlayNodeID: String?
    public let warpEndpoint: HarborWARPEndpoint?
    public let nativeUnderlaySignature: String?
    public let ruleMode: Bool
    public let forcedDomains: [String]
    public let localHostAddresses: [String: [String]]
    public var observedExitIP: String?
    public let engines: [HarborProxyAgentEngineRecord]

    public init(nodeID: String, endpointSignature: String, primaryID: UUID, underlayID: UUID?,
                underlayNodeID: String?, warpEndpoint: HarborWARPEndpoint?, ruleMode: Bool,
                forcedDomains: [String], localHostAddresses: [String: [String]],
                observedExitIP: String?, engines: [HarborProxyAgentEngineRecord],
                nativeUnderlaySignature: String? = nil) {
        self.nodeID = nodeID
        self.endpointSignature = endpointSignature
        self.primaryID = primaryID
        self.underlayID = underlayID
        self.underlayNodeID = underlayNodeID
        self.warpEndpoint = warpEndpoint
        self.nativeUnderlaySignature = nativeUnderlaySignature
        self.ruleMode = ruleMode
        self.forcedDomains = forcedDomains
        self.localHostAddresses = localHostAddresses
        self.observedExitIP = observedExitIP
        self.engines = engines
    }
}

public struct HarborProxyAgentGatewaySnapshot: Codable, Sendable {
    public let port: Int
    public let ready: Bool
    public let route: HarborProxyAgentRoute?
    public let healthy: Bool
    public let lastHealth: Date?
    /// The persisted route is intent; this field reflects the live gateway.
    public let routingBackendID: UUID?
    public init(port: Int, ready: Bool, route: HarborProxyAgentRoute?, healthy: Bool, lastHealth: Date?,
                routingBackendID: UUID? = nil) {
        self.port = port
        self.ready = ready
        self.route = route
        self.healthy = healthy
        self.lastHealth = lastHealth
        self.routingBackendID = routingBackendID
    }
}

public struct HarborMihomoResidentPolicy: Codable, Equatable, Sendable {
    public let ruleMode: Bool
    public let forcedDomains: [String]
    public let localHostAddresses: [String: [String]]
    public let directDomains: [String]?
    public let directMode: Bool?
    public let automaticEnabled: Bool?

    public init(ruleMode: Bool, forcedDomains: [String], localHostAddresses: [String: [String]],
                directDomains: [String]? = nil, directMode: Bool? = nil, automaticEnabled: Bool? = nil) {
        self.ruleMode = ruleMode
        self.forcedDomains = forcedDomains
        self.localHostAddresses = localHostAddresses
        self.directDomains = directDomains?.isEmpty == false ? directDomains : nil
        self.directMode = directMode == true ? true : nil
        self.automaticEnabled = automaticEnabled == true ? true : nil
    }
}

/// Runtime state reports local readiness, not remote network health.
public struct HarborMihomoResidentSnapshot: Codable, Equatable, Sendable {
    public let pid: Int32?
    public let httpPort: Int?
    public let selectedID: String?
    public let ready: Bool
    public let operationInProgress: Bool
    public let recoveryError: String?
    public let selectedEndpointSignature: String?
    public let catalogRevision: Data?
    public let routingPolicy: HarborMihomoResidentPolicy?
    public let auxiliaryRouteID: String?
    public let automaticCandidateCount: Int?
    public let automaticNodeID: String?
    public let requestedAutomaticIDs: [String]?
    public init(pid: Int32?, httpPort: Int?, selectedID: String?, ready: Bool,
                operationInProgress: Bool, recoveryError: String? = nil,
                selectedEndpointSignature: String? = nil, catalogRevision: Data? = nil,
                routingPolicy: HarborMihomoResidentPolicy? = nil, auxiliaryRouteID: String? = nil,
                automaticCandidateCount: Int? = nil, automaticNodeID: String? = nil,
                requestedAutomaticIDs: [String]? = nil) {
        self.pid = pid
        self.httpPort = httpPort
        self.selectedID = selectedID
        self.ready = ready
        self.operationInProgress = operationInProgress
        self.recoveryError = recoveryError
        self.selectedEndpointSignature = selectedEndpointSignature
        self.catalogRevision = catalogRevision
        self.routingPolicy = routingPolicy
        self.auxiliaryRouteID = auxiliaryRouteID
        self.automaticCandidateCount = automaticCandidateCount
        self.automaticNodeID = automaticNodeID
        self.requestedAutomaticIDs = requestedAutomaticIDs
    }
}

public struct HarborProxyAgentSnapshot: Codable, Sendable {
    public let version: Int
    public let gateways: [HarborProxyAgentGatewaySnapshot]
    public let engines: [HarborProxyAgentEngineRecord]
    public let pendingLaunchPorts: [UUID: Int]?
    public let operationInProgress: Bool?
    /// Older resident agents may still be running when the UI is upgraded.
    public let verifiesCandidatesBeforeSwitch: Bool?
    public let supportsMihomoResident: Bool?
    public let supportsMihomoIdleStart: Bool?
    public let supportsProbeTarget: Bool?
    public let supportsMihomoApplicationPolicy: Bool?
    public let mihomoResident: HarborMihomoResidentSnapshot?
    public init(gateways: [HarborProxyAgentGatewaySnapshot], engines: [HarborProxyAgentEngineRecord],
                pendingLaunchPorts: [UUID: Int] = [:], operationInProgress: Bool = false,
                verifiesCandidatesBeforeSwitch: Bool? = nil,
                supportsMihomoResident: Bool? = nil,
                mihomoResident: HarborMihomoResidentSnapshot? = nil,
                supportsMihomoIdleStart: Bool? = nil, supportsProbeTarget: Bool? = nil,
                supportsMihomoApplicationPolicy: Bool? = nil) {
        self.version = HarborProxyAgentConstants.protocolVersion
        self.gateways = gateways
        self.engines = engines
        self.pendingLaunchPorts = pendingLaunchPorts
        self.operationInProgress = operationInProgress
        self.verifiesCandidatesBeforeSwitch = verifiesCandidatesBeforeSwitch
        self.supportsMihomoResident = supportsMihomoResident
        self.supportsMihomoIdleStart = supportsMihomoIdleStart
        self.supportsProbeTarget = supportsProbeTarget
        self.supportsMihomoApplicationPolicy = supportsMihomoApplicationPolicy
        self.mihomoResident = mihomoResident
    }
}

/// Legacy wire payload retained solely so new Agents can reject old grants.
/// No automatic fallback execution or authorization state is retained.
public struct HarborDetachedFallbackGrant: Codable, Sendable {
    public let primaryID: UUID
    public let sourceNode: HarborProxyNode
    public let sourceEvidence: HarborProxyNetworkEvidence
    public let candidates: [HarborProxyNode]
    public let underlayNode: HarborProxyNode?
    public let warpAccount: HarborWARPAccount?

    public init(primaryID: UUID, sourceNode: HarborProxyNode, sourceEvidence: HarborProxyNetworkEvidence,
                candidates: [HarborProxyNode], underlayNode: HarborProxyNode? = nil,
                warpAccount: HarborWARPAccount? = nil) {
        self.primaryID = primaryID
        self.sourceNode = sourceNode
        self.sourceEvidence = sourceEvidence
        self.candidates = candidates
        self.underlayNode = underlayNode
        self.warpAccount = warpAccount
    }
}

public enum HarborProxyAgentCommand: Codable, Sendable {
    case inspect
    case heartbeat
    case quitWhenIdle
    case grantDetachedFallback(HarborDetachedFallbackGrant?)
    case openGateway(port: Int)
    case startEngine(id: UUID, kind: HarborProxyAgentEngineKind, port: Int, configuration: Data, dependencies: Set<UUID>)
    case commit(port: Int, route: HarborProxyAgentRoute, closeOld: Bool)
    case recordExit(port: Int, backendID: UUID, ip: String)
    case suspend(port: Int, closeExisting: Bool)
    case connectionCount(port: Int, backendID: UUID)
    case closeConnections(port: Int, backendID: UUID)
    case stopGateway(port: Int)
    case stopEngine(id: UUID)
    case startMihomoResident(nodes: [HarborProxyNode], selectedID: String?, httpPort: Int,
                             controllerPort: Int, ruleMode: Bool, forcedDomains: [String],
                             localHostAddresses: [String: [String]], relayRoute: HarborVPNGateResidentRoute? = nil,
                             resumeAtLogin: Bool? = nil, directDomains: [String]? = nil, directMode: Bool? = nil,
                             requestedAutomaticIDs: [String]? = nil)
    case selectMihomoResident(id: String, closeOld: Bool)
    case selectMihomoCompatibility(node: HarborProxyNode, closeOld: Bool, relayRoute: HarborVPNGateResidentRoute? = nil)
    case updateMihomoResident(nodes: [HarborProxyNode], requestedAutomaticIDs: [String]? = nil)
    case updateMihomoRouting(policy: HarborMihomoResidentPolicy)
    case setMihomoLoginResume(Bool)
    case delayMihomoResident(id: String, timeoutMilliseconds: Int, endpointSignature: String? = nil,
                             target: String? = nil)
    case inspectMihomoRoutes
    case stopMihomoResident
    case finishApplicationQuit
    case beginCatalogTransfer(id: UUID, length: Int, digest: Data)
    case appendCatalogTransfer(id: UUID, offset: Int, chunk: Data)
    case finishCatalogTransfer(id: UUID)
    case abortCatalogTransfer(id: UUID)
}

public struct HarborProxyAgentRequest: Codable, Sendable {
    public let version: Int
    public let command: HarborProxyAgentCommand
    public init(_ command: HarborProxyAgentCommand) {
        self.version = HarborProxyAgentConstants.protocolVersion
        self.command = command
    }
}

public struct HarborProxyAgentReply: Codable, Sendable {
    public let errorCode: String?
    public let snapshot: HarborProxyAgentSnapshot?
    public let count: Int?
    public let selectionSuperseded: Bool?
    public let routes: [HarborProxyRouteObservation]?
    public init(errorCode: String? = nil, snapshot: HarborProxyAgentSnapshot? = nil, count: Int? = nil,
                selectionSuperseded: Bool? = nil, routes: [HarborProxyRouteObservation]? = nil) {
        self.errorCode = errorCode
        self.snapshot = snapshot
        self.count = count
        self.selectionSuperseded = selectionSuperseded
        self.routes = routes
    }
}

public struct HarborProxyRouteObservation: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let destination: String
    public let network: String
    public let rule: String
    public let rulePayload: String
    public var chains: [String]

    package init(id: String, destination: String, network: String, rule: String, rulePayload: String, chains: [String]) {
        self.id = id
        self.destination = destination
        self.network = network
        self.rule = rule
        self.rulePayload = rulePayload
        self.chains = chains
    }
}

@objc public protocol HarborProxyAgentRPC {
    func perform(_ request: Data, reply: @escaping (Data) -> Void)
}
