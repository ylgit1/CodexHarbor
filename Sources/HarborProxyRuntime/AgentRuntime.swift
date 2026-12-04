import CodexHarborCore
import CryptoKit
import Darwin
import Foundation
import Network
import SystemConfiguration

/// The resident data plane retains verified routes if the UI exits
/// unexpectedly. The control connection cannot launch arbitrary commands.
@MainActor
package final class HarborProxyAgentRuntime {
    private struct LaunchIntent: Codable {
        let id: UUID
        let kind: HarborProxyAgentEngineKind
        let port: Int
    }

    private struct Journal: Codable {
        var version = HarborProxyAgentConstants.protocolVersion
        var ports: Set<Int> = []
        var routes: [Int: HarborProxyAgentRoute] = [:]
        var engines: [UUID: HarborProxyAgentEngineRecord] = [:]
        var starts: [Date] = []
        var pendingLaunches: [UUID: LaunchIntent]?
        var suspendedPorts: Set<Int>?
        var pendingRestarts: Set<UUID>?
    }

    private struct Recovery {
        var policy = HarborProxyHealthPolicy()
        var nextAttempt = ContinuousClock.now
        var cooling = false
    }

    private let root: URL
    private let isolatedVerification: (@MainActor (Int) async -> Bool)?
    private let isolatedSwitchVerification: (@MainActor (Int, UUID) async -> Bool)?
    private let isolatedSystemProxyRelease: (@MainActor (Int) -> Void)?
    private let isolatedQuitRestoration: (@MainActor () async throws -> Void)?
    private let applicationSession: Bool
    private var runtimeLease: FileHandle?
    private var journalURL: URL { root.appendingPathComponent("proxy-agent-journal.json") }
    private var activeMarker: URL { root.appendingPathComponent("proxy-agent-active") }

    package init() {
        root = HarborProxyAgentConstants.root
        isolatedVerification = nil
        isolatedSwitchVerification = nil
        isolatedSystemProxyRelease = nil
        isolatedQuitRestoration = nil
        applicationSession = true
    }

    /// Tests use private temporary directories and never access the live runtime.
    init(isolatedRoot: URL, verification: @escaping @MainActor (Int) async -> Bool,
         switchVerification: (@MainActor (Int, UUID) async -> Bool)? = nil,
         systemProxyRelease: (@MainActor (Int) -> Void)? = nil,
         quitRestoration: (@MainActor () async throws -> Void)? = nil,
         applicationSession: Bool = false) {
        root = isolatedRoot
        isolatedVerification = verification
        isolatedSwitchVerification = switchVerification
        isolatedSystemProxyRelease = systemProxyRelease
        isolatedQuitRestoration = quitRestoration
        self.applicationSession = applicationSession
    }

    func recoveryCycleForTesting(networkAvailable: Bool? = nil) async {
        guard isolatedVerification != nil else { return }
        if let networkAvailable { networkOnline = networkAvailable }
        await tick()
    }

    /// Simulates loss of the listeners while retaining the recovery journal.
    func releaseListenersForTesting() {
        guard isolatedVerification != nil else { return }
        for gateway in gateways.values { gateway.stop() }
        gateways.removeAll()
    }

    private let fm = FileManager.default
    private var journal = Journal()
    private var gateways: [Int: HarborLocalProxyGateway] = [:]
    private var children: [UUID: Process] = [:]
    private var healthy: [Int: Bool] = [:]
    private var lastHealth: [Int: Date] = [:]
    private var lastProbe: [UUID: Date] = [:]
    private var recovery: [UUID: Recovery] = [:]
    private var controllerLease = HarborProxyControllerLease()
    private var pathMonitor: NWPathMonitor?
    private var networkOnline = true
    private var networkEpoch: UInt64 = 0
    private var pathFingerprint: String?
    private var defaultRouteFingerprint: String?
    private var recoveryGeneration: UInt64 = 0
    private var busy = false
    private var starting = true
    private var startupError: String?
    private var restartSuppressed = false
    private var idleSince: Date?
    private var quitWhenDisconnected = false
    private var applicationQuitWork: Task<HarborProxyAgentReply, Never>?
    private var quittingControllers: Set<UUID> = []
    private lazy var mihomoResident = HarborMihomoResidentCore(executable: executable(.mihomo), root: root)
    private var mihomoStartedInSession = false
    private var mihomoRecoveryError: String?
    private var repairingDeadSystemProxy = false
    private var deadSystemProxyRetryAfter = ContinuousClock.now
    private var mihomoRecoveryAfter = ContinuousClock.now
    private var catalogTransfer: HarborProxyCatalogTransfer?

    private var legacyRuntimeEmpty: Bool {
        journal.ports.isEmpty && journal.engines.isEmpty &&
            (journal.pendingLaunches ?? [:]).isEmpty && gateways.isEmpty
    }

    private func residentSnapshot() -> HarborMihomoResidentSnapshot? {
        guard mihomoResident.hasState || mihomoResident.operationInProgress else { return nil }
        let state = mihomoResident.snapshot
        return .init(pid: state?.pid, httpPort: state?.httpPort ?? mihomoResident.intendedPort,
                     selectedID: state?.selectedID, ready: state != nil,
                     operationInProgress: mihomoResident.operationInProgress,
                     recoveryError: mihomoRecoveryError,
                     selectedEndpointSignature: state?.selectedEndpointSignature,
                     catalogRevision: state?.catalogRevision, routingPolicy: state?.routingPolicy,
                     auxiliaryRouteID: state?.auxiliaryRouteID, automaticCandidateCount: state?.automaticCandidateCount,
                     automaticNodeID: state?.automaticNodeID, requestedAutomaticIDs: state?.requestedAutomaticIDs)
    }

    package func start() async {
        starting = true
        startupError = nil
        defer { starting = false }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var info = stat()
            guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid() else { throw Failure.invalidJournal }
            if applicationSession {
                guard let lease = try HarborProxyRuntimeLease.acquire(root: root) else {
                    startupError = "RUNTIME_ALREADY_OWNED"
                    return
                }
                runtimeLease = lease
            }
            if fm.fileExists(atPath: journalURL.path) {
                let data = try privateRead(journalURL, limit: 1_048_576)
                journal = try JSONDecoder().decode(Journal.self, from: data)
                guard journal.version == HarborProxyAgentConstants.protocolVersion,
                      journal.ports.count <= 2,
                      journal.engines.count + (journal.pendingLaunches?.count ?? 0) <= 6,
                      journal.ports.allSatisfy({ (1024...65534).contains($0) }),
                      (journal.pendingLaunches ?? [:]).allSatisfy({
                          $0.key == $0.value.id && journal.engines[$0.key] == nil
                              && (18200...19398).contains($0.value.port)
                      }),
                      journal.routes.keys.allSatisfy({ journal.ports.contains($0) }),
                      (journal.pendingRestarts ?? []).isSubset(of: Set(journal.engines.keys)),
                      (journal.suspendedPorts ?? []).isSubset(of: journal.ports),
                      journal.engines.allSatisfy({ $0.key == $0.value.id && validPaths($0.value) }) else {
                    throw Failure.invalidJournal
                }
                let allPorts = Array(journal.ports) + journal.engines.values.map(\.port)
                    + (journal.pendingLaunches ?? [:]).values.map(\.port)
                let occupied = allPorts.sorted()
                guard zip(occupied, occupied.dropFirst()).allSatisfy({ $1 - $0 > 1 }) else {
                    throw Failure.invalidJournal
                }
            }
            if mihomoResident.hasState {
                guard legacyRuntimeEmpty else { throw Failure.invalidJournal }
                if applicationSession {
                    try await mihomoResident.prepareForRetirement()
                } else {
                    await recoverMihomoResident()
                    try persist()
                }
            } else if isolatedVerification != nil, !applicationSession {
                journal.starts = journal.starts.filter { (0..<300).contains(Date.now.timeIntervalSince($0)) }
                if !journal.ports.isEmpty || !journal.engines.isEmpty || !(journal.pendingLaunches ?? [:]).isEmpty {
                    journal.starts.append(.now)
                    restartSuppressed = journal.starts.count > 3
                }
                // Count the restart before touching any unresolved child.
                try persist()
                try? await recoverPendingLaunches()
                try? await recoverPendingRestarts()
                for port in journal.ports.sorted() {
                    guard (1024...65534).contains(port) else { throw Failure.invalidJournal }
                    let gateway = try HarborLocalProxyGateway(httpPort: port)
                    gateways[port] = gateway
                    try? await gateway.start()
                    // Verify the route again before accepting new flows.
                    healthy[port] = false
                }
                try persist()
            }
        } catch {
            startupError = "JOURNAL_RECOVERY_FAILED"
            guard !applicationSession || runtimeLease != nil else { return }
            // Do not repeatedly relaunch a corrupt journal. Leave the
            // records intact for a deliberate recovery operation.
            if isolatedVerification != nil || !HarborSystemProxy.hasBackup {
                try? fm.removeItem(at: activeMarker)
            }
        }

        guard isolatedVerification == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { $0.name }.sorted().joined(separator: ",")
            let fingerprint = "\(online)|\(interfaces)|\(path.supportsIPv4)|\(path.supportsIPv6)|\(path.supportsDNS)|\(path.isExpensive)|\(path.isConstrained)"
            Task { @MainActor [weak self] in self?.networkChanged(online, fingerprint: fingerprint) }
        }
        monitor.start(queue: DispatchQueue(label: "com.codexharbor.proxy-agent.path", qos: .utility))
        pathMonitor = monitor
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(HarborProxyHealthPolicy.livenessInterval)) } catch { return }
                guard let self else { return }
                await self.tick()
            }
        }
    }

    func clientConnected(_ id: UUID, now: ContinuousClock.Instant = .now) {
        if controllerLease.renew(id, now: now) {
            recoveryGeneration &+= 1
        }
        idleSince = nil
    }

    func clientDisconnected(_ id: UUID) {
        controllerLease.disconnect(id)
        quittingControllers.remove(id)
        if catalogTransfer?.owner == id { catalogTransfer = nil }
        if quitWhenDisconnected, !hasLiveController, canQuitWhenIdle { exit(EXIT_SUCCESS) }
    }
    private var hasLiveController: Bool { controllerLease.liveCount() > 0 }

    private var canQuitWhenIdle: Bool {
        !starting && !busy && !repairingDeadSystemProxy && applicationQuitWork == nil && startupError == nil &&
            legacyRuntimeEmpty && children.isEmpty && catalogTransfer == nil &&
            !mihomoResident.hasState && !mihomoResident.operationInProgress &&
            HarborProxyLoginPolicy.isQuiescent(root: root) &&
            (isolatedVerification != nil || !HarborSystemProxy.currentUsesManagedListener)
    }

    private func networkChanged(_ online: Bool, fingerprint: String) {
        let route = currentDefaultRouteFingerprint()
        guard online != networkOnline || fingerprint != pathFingerprint || route != defaultRouteFingerprint else { return }
        networkOnline = online
        pathFingerprint = fingerprint
        defaultRouteFingerprint = route
        networkEpoch &+= 1
        recoveryGeneration &+= 1
        recovery.removeAll()
        lastProbe.removeAll()
        for port in journal.ports { healthy[port] = false }
    }

    /// NWPath interface types alone do not distinguish two Wi-Fi networks.
    /// Include the active service and router, without retaining addresses in logs.
    private func currentDefaultRouteFingerprint() -> String? {
        let routes = ["IPv4", "IPv6"].compactMap { family -> String? in
            guard let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString) as? [String: Any],
                  let service = value["PrimaryService"] as? String else { return nil }
            return "\(family):\(service):\(value["PrimaryInterface"] as? String ?? ""):\(value["Router"] as? String ?? "")"
        }
        return routes.isEmpty ? nil : routes.joined(separator: "|")
    }

    private func refreshDefaultRoute() {
        if let fingerprint = pathFingerprint { networkChanged(networkOnline, fingerprint: fingerprint) }
    }

    func handle(_ request: HarborProxyAgentRequest, peerPID: Int32, sessionID: UUID? = nil) async -> HarborProxyAgentReply {
        guard request.version == HarborProxyAgentConstants.protocolVersion else {
            return .init(errorCode: "PROTOCOL_VERSION_MISMATCH")
        }
        if case .finishApplicationQuit = request.command {
            guard let sessionID else { return .init(errorCode: "INVALID_REQUEST") }
            clientConnected(sessionID)
            quittingControllers.insert(sessionID)
            let reply = await finishApplicationQuit()
            if reply.errorCode == "LEGACY_RUNTIME_ACTIVE" {
                quittingControllers.remove(sessionID)
            }
            return reply
        }
        if case .inspect = request.command, startupError == "RUNTIME_ALREADY_OWNED", !starting {
            await start()
        }
        guard !starting else { return .init(errorCode: "AGENT_STARTING") }
        if let sessionID { clientConnected(sessionID) }
        // Heartbeats require no disk I/O and are answered even while a
        // recovery or switch is awaiting work.
        if case .heartbeat = request.command { return .init(errorCode: startupError) }
        // Resident Selector/Delay API calls do not need macOS route
        // refresh or the legacy candidate-health transaction.
        if case .inspect = request.command {
            if applicationQuitWork != nil { return .init(errorCode: "AGENT_FINISHING_QUIT") }
            if let startupError { return .init(errorCode: startupError, snapshot: snapshot()) }
            return .init(snapshot: snapshot())
        }
        guard startupError == nil else { return .init(errorCode: startupError) }
        if catalogTransfer?.expired() == true { catalogTransfer = nil }
        if case .quitWhenIdle = request.command {
            guard sessionID != nil else { return .init(errorCode: "INVALID_REQUEST") }
            guard canQuitWhenIdle else { return .init(errorCode: "AGENT_STILL_IN_USE") }
            // Acknowledge first. The client closes the authenticated channel
            // after receiving the reply, and we recheck ownership before exit.
            quitWhenDisconnected = true
            return .init()
        }
        guard applicationQuitWork == nil,
              sessionID.map({ !quittingControllers.contains($0) }) ?? true else {
            return .init(errorCode: "AGENT_FINISHING_QUIT")
        }
        switch request.command {
        case .beginCatalogTransfer, .appendCatalogTransfer, .finishCatalogTransfer, .abortCatalogTransfer:
            guard let sessionID else { return .init(errorCode: "INVALID_REQUEST") }
            return await handleCatalogTransfer(request.command, owner: sessionID)
        default: break
        }
        switch request.command {
        case .startMihomoResident, .updateMihomoResident, .updateMihomoRouting:
            guard catalogTransfer == nil else { return .init(errorCode: "CATALOG_TRANSFER_FAILED") }
        case .stopMihomoResident:
            // Stopping must never wait for a staged directory upload.
            catalogTransfer = nil
        default: break
        }
        switch request.command {
        case .startMihomoResident, .selectMihomoResident, .selectMihomoCompatibility, .updateMihomoResident,
             .updateMihomoRouting, .setMihomoLoginResume, .delayMihomoResident, .inspectMihomoRoutes, .stopMihomoResident:
            return await handleMihomoResident(request.command)
        default:
            guard !mihomoResident.hasState, !mihomoResident.operationInProgress else {
                return .init(errorCode: "RESIDENT_RUNTIME_ACTIVE", snapshot: snapshot())
            }
        }
        refreshDefaultRoute()
        guard !busy else { return .init(errorCode: "RUNTIME_BUSY", snapshot: snapshot()) }
        busy = true
        defer { busy = false }
        do {
            switch request.command {
            case .inspect, .heartbeat, .quitWhenIdle, .finishApplicationQuit: break
            case .beginCatalogTransfer, .appendCatalogTransfer, .finishCatalogTransfer, .abortCatalogTransfer:
                throw Failure.invalidRecord
            case .startMihomoResident, .selectMihomoResident, .selectMihomoCompatibility, .updateMihomoResident,
                 .updateMihomoRouting, .setMihomoLoginResume, .delayMihomoResident, .inspectMihomoRoutes, .stopMihomoResident:
                throw Failure.invalidRecord
            case .grantDetachedFallback(let grant):
                // Decode legacy requests, but never authorize automatic node changes.
                guard grant == nil else { throw Failure.invalidRecord }
            case .openGateway(let port): try await openGateway(port)
            case .startEngine(let id, let kind, let port, let data, let dependencies):
                try await startEngine(id: id, kind: kind, port: port, data: data, dependencies: dependencies)
            case .commit(let port, let route, let closeOld):
                let controllerGeneration = recoveryGeneration
                try await commit(port: port, route: route, closeOld: closeOld) {
                    self.recoveryGeneration == controllerGeneration &&
                        (sessionID.map { self.controllerLease.isLive($0) } ?? true)
                }
            case .recordExit(let port, let backendID, let ip):
                try recordExit(port: port, backendID: backendID, ip: ip)
            case .suspend(let port, let closeExisting):
                guard let gateway = gateways[port] else { throw Failure.unknownGateway }
                // Fail closed immediately, even if journal persistence fails.
                gateway.suspendRouting(closeExisting: closeExisting)
                healthy[port] = false
                journal.suspendedPorts = (journal.suspendedPorts ?? []).union([port])
                try persist()
            case .connectionCount(let port, let backendID):
                guard let gateway = gateways[port] else { throw Failure.unknownGateway }
                return .init(count: gateway.connectionCount(backendID: backendID))
            case .closeConnections(let port, let backendID):
                guard let gateway = gateways[port] else { throw Failure.unknownGateway }
                gateway.closeConnections(backendID: backendID)
            case .stopGateway(let port):
                try stopGateway(port)
            case .stopEngine(let id):
                if journal.pendingLaunches?[id] != nil { try await recoverPendingLaunches() }
                else {
                    if journal.pendingRestarts?.contains(id) == true { try await recoverPendingRestarts() }
                    try await retireEngine(id)
                }
            }
            return .init(snapshot: snapshot())
        } catch let failure as Failure {
            return .init(errorCode: failure.rawValue, snapshot: snapshot())
        } catch {
            return .init(errorCode: "RUNTIME_OPERATION_FAILED", snapshot: snapshot())
        }
    }

    /// The helper can finish cleanup after the GUI closes its control channel.
    private func finishApplicationQuit() async -> HarborProxyAgentReply {
        if let applicationQuitWork { return await applicationQuitWork.value }
        let work = Task { [self] in
            defer { applicationQuitWork = nil }
            let deadline = ContinuousClock.now + .seconds(12)
            while starting || busy || repairingDeadSystemProxy || mihomoResident.operationInProgress {
                guard ContinuousClock.now < deadline else {
                    return HarborProxyAgentReply(errorCode: "APPLICATION_QUIT_CLEANUP_BUSY")
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard startupError == nil, legacyRuntimeEmpty else {
                return HarborProxyAgentReply(errorCode: startupError ?? "LEGACY_RUNTIME_ACTIVE")
            }
            catalogTransfer = nil
            do {
                if let isolatedQuitRestoration {
                    try await isolatedQuitRestoration()
                } else if isolatedVerification == nil, HarborSystemProxy.hasBackup {
                    try await HarborSystemProxy.restore()
                }
                if let port = mihomoResident.intendedPort, isolatedVerification == nil, systemReferences(port) {
                    throw Failure.systemProxyReference
                }
                try await mihomoResident.stop()
                mihomoRecoveryError = nil
                try persist()
                return HarborProxyAgentReply(snapshot: snapshot())
            } catch {
                NSLog("HarborProxy quit: background cleanup incomplete (%@)", String(reflecting: type(of: error)))
                return HarborProxyAgentReply(errorCode: "APPLICATION_QUIT_CLEANUP_FAILED")
            }
        }
        applicationQuitWork = work
        return await work.value
    }

    private func handleCatalogTransfer(_ command: HarborProxyAgentCommand, owner: UUID) async -> HarborProxyAgentReply {
        do {
            switch command {
            case .beginCatalogTransfer(let id, let length, let digest):
                guard catalogTransfer == nil else { throw Failure.resourceLimit }
                catalogTransfer = try .init(id: id, owner: owner, length: length, digest: digest)
            case .appendCatalogTransfer(let id, let offset, let chunk):
                guard catalogTransfer?.id == id, catalogTransfer?.owner == owner else { throw Failure.invalidRecord }
                do { try catalogTransfer?.append(offset: offset, chunk: chunk) }
                catch { catalogTransfer = nil; throw error }
            case .finishCatalogTransfer(let id):
                guard let staged = catalogTransfer, staged.id == id, staged.owner == owner else { throw Failure.invalidRecord }
                catalogTransfer = nil
                let final = try staged.finish()
                return await handleMihomoResident(final)
            case .abortCatalogTransfer(let id):
                guard catalogTransfer?.id == id, catalogTransfer?.owner == owner else { throw Failure.invalidRecord }
                catalogTransfer = nil
            default: throw Failure.invalidRecord
            }
            return .init()
        } catch {
            return .init(errorCode: "CATALOG_TRANSFER_FAILED")
        }
    }

    /// Resident commands share the authenticated endpoint but not the
    /// legacy candidate transaction. Delay requests may overlap a switch.
    private func handleMihomoResident(_ command: HarborProxyAgentCommand) async -> HarborProxyAgentReply {
        guard !repairingDeadSystemProxy else {
            return .init(errorCode: "SYSTEM_PROXY_REPAIR_IN_PROGRESS", snapshot: snapshot())
        }
        guard !busy, legacyRuntimeEmpty else {
            return .init(errorCode: "LEGACY_RUNTIME_ACTIVE", snapshot: snapshot())
        }
        do {
            switch command {
            case .startMihomoResident(let nodes, let id, let port, let controllerPort, let rules, let forced, let hosts,
                                      let relayRoute, let resumeAtLogin, let directDomains, let directMode, let requestedIDs):
                guard !mihomoResident.hasState, !mihomoResident.operationInProgress else {
                    return .init(errorCode: "RESIDENT_RUNTIME_ACTIVE", snapshot: snapshot())
                }
                guard !fm.fileExists(atPath: root.appendingPathComponent("active-process.json").path),
                      !fm.fileExists(atPath: root.appendingPathComponent("legacy-migration.json").path),
                      !systemReferences(port) else { throw Failure.invalidRecord }
                if !applicationSession, !fm.fileExists(atPath: activeMarker.path) {
                    try atomicWrite(Data("active".utf8), to: activeMarker)
                }
                do {
                    try await mihomoResident.start(nodes: nodes, selectedID: id, httpPort: port,
                        controllerPort: controllerPort, ruleMode: rules, forcedDomains: forced,
                        localHostAddresses: hosts, relayRoute: relayRoute,
                        resumeAtLogin: isolatedVerification != nil && resumeAtLogin == true,
                        directDomains: directDomains, directMode: directMode, requestedAutomaticIDs: requestedIDs)
                } catch {
                    try? persist()
                    throw error
                }
                mihomoStartedInSession = true
                mihomoRecoveryError = nil
                try persist()
                mihomoResident.scheduleAutomaticProbe()
            case .selectMihomoResident(let id, let closeOld):
                let result = try await mihomoResident.select(id: id, closeOld: closeOld)
                switch result {
                case .selected:
                    mihomoResident.scheduleAutomaticProbe()
                    return .init(snapshot: snapshot())
                case .superseded:
                    return .init(snapshot: snapshot(), selectionSuperseded: true)
                case .failed:
                    return .init(errorCode: "RESIDENT_SELECTION_FAILED", snapshot: snapshot())
                }
            case .selectMihomoCompatibility(let node, let closeOld, let relayRoute):
                let result = try await mihomoResident.selectCompatibility(node: node, closeOld: closeOld, relayRoute: relayRoute)
                switch result {
                case .selected:
                    return .init(snapshot: snapshot())
                case .superseded:
                    return .init(snapshot: snapshot(), selectionSuperseded: true)
                case .failed:
                    return .init(errorCode: "RESIDENT_SELECTION_FAILED", snapshot: snapshot())
                }
            case .updateMihomoResident(let nodes, let requestedIDs):
                try await mihomoResident.update(nodes: nodes, requestedAutomaticIDs: requestedIDs)
                mihomoResident.scheduleAutomaticProbe()
            case .updateMihomoRouting(let policy):
                try await mihomoResident.updateRouting(policy)
            case .setMihomoLoginResume(let enabled):
                try mihomoResident.setResumeAtLogin(isolatedVerification != nil && enabled)
            case .delayMihomoResident(let id, let timeout, let signature, let target):
                guard (100...20000).contains(timeout),
                      let url = HarborProxyRealPingTarget.validatedHTTPS(target ?? HarborProxyRealPingTarget.defaultURL.absoluteString)
                else { throw Failure.invalidRecord }
                let delay = try await mihomoResident.delay(id: id, url: url,
                    timeoutMilliseconds: timeout, expectedStatus: url.path == "/generate_204" ? 204 : nil,
                    endpointSignature: signature)
                return .init(count: delay)
            case .inspectMihomoRoutes:
                return try await .init(routes: mihomoResident.inspectActiveRoutes())
            case .stopMihomoResident:
                guard let port = mihomoResident.intendedPort,
                      isolatedVerification != nil || !systemReferences(port) else {
                    throw Failure.systemProxyReference
                }
                try await mihomoResident.stop()
                mihomoStartedInSession = false
                mihomoRecoveryError = nil
                try persist()
            default: throw Failure.invalidRecord
            }
            return .init(snapshot: snapshot())
        } catch let failure as HarborMihomoResidentCore.DelayFailure {
            return .init(errorCode: failure.rawValue)
        } catch let failure as Failure {
            return .init(errorCode: failure.rawValue, snapshot: snapshot())
        } catch {
            // Never forward configuration contents or raw core errors.
            NSLog("HarborProxy resident: operation failed (%@)", String(reflecting: type(of: error)))
            return .init(errorCode: "RESIDENT_OPERATION_FAILED", snapshot: snapshot())
        }
    }

    private func recoverMihomoResident() async {
        guard mihomoResident.hasState, !mihomoResident.operationInProgress,
              mihomoResident.snapshot == nil, mihomoRecoveryError != "RESIDENT_RESTART_LIMIT",
              .now >= mihomoRecoveryAfter else { return }
        mihomoRecoveryAfter = .now + .seconds(10)
        do {
            try await mihomoResident.recover(restartIfMissing: isolatedVerification != nil || hasLiveController)
            if mihomoResident.loginResumeSuppressed, let port = mihomoResident.intendedPort {
                if isolatedVerification == nil, HarborSystemProxy.hasBackup { _ = try await HarborSystemProxy.restore() }
                guard !systemReferences(port) else { throw Failure.systemProxyReference }
                try await mihomoResident.stop()
            }
            mihomoRecoveryError = nil
        } catch HarborMihomoResidentCore.RecoveryFailure.restartLimit {
            mihomoRecoveryError = "RESIDENT_RESTART_LIMIT"
        } catch {
            mihomoRecoveryError = "RESIDENT_RECOVERY_FAILED"
        }
    }

    private enum Failure: String, Error {
        case invalidJournal = "JOURNAL_RECOVERY_FAILED"
        case invalidRecord = "ENGINE_IDENTITY_INVALID"
        case unknownGateway = "GATEWAY_NOT_FOUND"
        case resourceLimit = "RESOURCE_EXHAUSTED"
        case portInUse = "PORT_IN_USE"
        case systemProxyReference = "SYSTEM_PROXY_STILL_REFERENCES_PORT"
        case engineInUse = "ENGINE_STILL_REFERENCED"
        case stopFailed = "ENGINE_STOP_FAILED"
        case persistenceFailed = "JOURNAL_WRITE_FAILED"
        case switchUnverified = "SWITCH_VERIFICATION_FAILED"
        case switchRollbackFailed = "SWITCH_ROLLBACK_FAILED"
    }

    private func openGateway(_ port: Int) async throws {
        guard (1024...65534).contains(port) else { throw Failure.portInUse }
        if let gateway = gateways[port] {
            if !gateway.isReady { try await gateway.start() }
            return
        }
        guard gateways.count < 2,
              gateways.keys.allSatisfy({ abs($0 - port) > 1 }),
              journal.engines.values.allSatisfy({ abs($0.port - port) > 1 }),
              (journal.pendingLaunches ?? [:]).values.allSatisfy({ abs($0.port - port) > 1 }) else { throw Failure.resourceLimit }
        let gateway = try HarborLocalProxyGateway(httpPort: port)
        try await gateway.start()
        let previous = journal
        gateways[port] = gateway
        journal.ports.insert(port)
        do { try persist() } catch {
            journal = previous
            if !systemReferences(port) {
                gateways.removeValue(forKey: port)
                gateway.stop()
            }
            throw Failure.persistenceFailed
        }
    }

    private func launchPaths(_ id: UUID) -> (file: URL, directory: URL) {
        let file = root.appendingPathComponent("probe-runtime-\(id.uuidString).json")
        return (file, file.deletingPathExtension().appendingPathExtension("data"))
    }

    /// Journal the intent before any child can start. A disconnected client
    /// may retry the same ID without creating a second engine.
    private func startEngine(id: UUID, kind: HarborProxyAgentEngineKind, port: Int,
                             data: Data, dependencies: Set<UUID>) async throws {
        guard kind == .mihomo, dependencies.isEmpty else { throw Failure.invalidRecord }
        let digest = Data(SHA256.hash(data: data))
        if let existing = journal.engines[id] {
            guard existing.kind == kind, existing.port == port,
                  existing.configurationDigest == digest, existing.dependencyIDs == dependencies,
                  existing.identity.isCurrent, configurationValid(existing),
                  HarborLoopbackTCP.isListening(port), HarborLoopbackTCP.isListening(port + 1) else {
                throw Failure.invalidRecord
            }
            return
        }
        guard (18200...19398).contains(port), data.count <= 512 * 1024,
              configurationValid(data, kind: kind, port: port) else { throw Failure.invalidRecord }
        let pending = journal.pendingLaunches ?? [:]
        guard pending[id] == nil, journal.engines.count + pending.count < 6,
              journal.ports.allSatisfy({ abs($0 - port) > 1 }),
              journal.engines.values.allSatisfy({ abs($0.port - port) > 1 }),
              pending.values.allSatisfy({ abs($0.port - port) > 1 }),
              !HarborLoopbackTCP.isListening(port), !HarborLoopbackTCP.isListening(port + 1)
        else { throw Failure.resourceLimit }
        let paths = launchPaths(id)
        guard !fm.fileExists(atPath: paths.file.path), !fm.fileExists(atPath: paths.directory.path) else {
            throw Failure.invalidRecord
        }

        journal.pendingLaunches = pending
        journal.pendingLaunches?[id] = LaunchIntent(id: id, kind: kind, port: port)
        do { try persist() } catch {
            journal.pendingLaunches = pending
            throw Failure.persistenceFailed
        }

        let process = Process()
        do {
            try fm.createDirectory(at: paths.directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            if kind == .mihomo {
                for (name, asset) in [("GeoIP.dat", "geoip.dat"), ("GeoSite.dat", "geosite.dat")] {
                    try fm.createSymbolicLink(at: paths.directory.appendingPathComponent(name),
                                              withDestinationURL: root.appendingPathComponent(asset))
                }
            }
            try atomicWrite(data, to: paths.file)
            configureMihomo(process, file: paths.file, directory: paths.directory)
            try process.run()
            children[id] = process
            guard let identity = HarborProcessIdentity.capture(pid: process.processIdentifier),
                  identity.matchesExecutable(at: executable(kind)) else {
                throw Failure.invalidRecord
            }
            let record = HarborProxyAgentEngineRecord(id: id, kind: kind, port: port, identity: identity,
                configurationPath: paths.file.path, configurationDigest: digest,
                directoryPath: paths.directory.path, dependencyIDs: dependencies)
            journal.engines[id] = record
            journal.pendingLaunches?.removeValue(forKey: id)
            try persist()
            let deadline = ContinuousClock.now + .seconds(8)
            while process.isRunning, ContinuousClock.now < deadline {
                if HarborLoopbackTCP.isListening(port), HarborLoopbackTCP.isListening(port + 1),
                   identity.isCurrent, configurationValid(record) { return }
                try await Task.sleep(for: .milliseconds(75))
            }
            throw Failure.invalidRecord
        } catch {
            // Never drop the intent/record while a process may still exist.
            if let record = journal.engines[id] {
                if !(await stopProcess(record)) { throw Failure.stopFailed }
                do { try await retireEngine(id) } catch { throw Failure.stopFailed }
            } else {
                guard await HarborProxyCommand.stop(process) else { throw Failure.stopFailed }
                try clearPendingLaunch(id)
            }
            throw error
        }
    }

    private func configureMihomo(_ process: Process, file: URL, directory: URL) {
        process.executableURL = root.appendingPathComponent("mihomo")
        process.currentDirectoryURL = directory
        process.arguments = ["-d", directory.path, "-f", file.path]
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where ["http_proxy", "https_proxy", "all_proxy", "no_proxy"].contains(key.lowercased()) {
            environment.removeValue(forKey: key)
        }
        environment.removeValue(forKey: "XRAY_LOCATION_ASSET")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }

    private func clearPendingLaunch(_ id: UUID) throws {
        guard let intent = journal.pendingLaunches?[id],
              !HarborLoopbackTCP.isListening(intent.port), !HarborLoopbackTCP.isListening(intent.port + 1)
        else { throw Failure.stopFailed }
        let paths = launchPaths(id)
        for path in [paths.file, paths.directory] where fm.fileExists(atPath: path.path) {
            try fm.removeItem(at: path)
        }
        journal.pendingLaunches?.removeValue(forKey: id)
        do { try persist() } catch {
            journal.pendingLaunches?[id] = intent
            throw error
        }
        children.removeValue(forKey: id)
    }

    /// Resolve the short crash window between launching a child and saving its
    /// full process identity. Unknown ownership is never treated as safe.
    private func recoverPendingLaunches() async throws {
        let pending = journal.pendingLaunches ?? [:]
        guard !pending.isEmpty else { return }
        guard pending.count + journal.engines.count <= 6,
              pending.allSatisfy({ $0.key == $0.value.id && (18200...19398).contains($0.value.port) })
        else { throw Failure.invalidJournal }
        for (id, intent) in pending {
            if let process = children[id] {
                guard await HarborProxyCommand.stop(process) else { throw Failure.stopFailed }
            } else {
                let paths = launchPaths(id)
                let expected = executable(intent.kind).path + (intent.kind == .xray
                    ? " run -config " + paths.file.path
                    : " -d " + paths.directory.path + " -f " + paths.file.path)
                let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
                    arguments: ["-axww", "-o", "uid=", "-o", "pid=", "-o", "ppid=", "-o", "command="],
                    timeout: 3, outputLimit: 2_000_000)
                guard result.status == 0 else { throw Failure.stopFailed }
                let matches = String(decoding: result.data, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).compactMap { line -> HarborProcessIdentity? in
                        let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
                        guard fields.count == 4, UInt32(fields[0]) == getuid(), fields[2] == "1",
                              fields[3] == expected, let pid = Int32(fields[1]),
                              let identity = HarborProcessIdentity.capture(pid: pid),
                              identity.matchesExecutable(at: executable(intent.kind))
                        else { return nil }
                        return identity
                    }
                guard matches.count <= 1 else { throw Failure.stopFailed }
                if let identity = matches.first, identity.isCurrent {
                    _ = Darwin.kill(identity.pid, SIGTERM)
                    for _ in 0..<20 where identity.isCurrent { try await Task.sleep(for: .milliseconds(50)) }
                    guard !identity.isCurrent else { throw Failure.stopFailed }
                }
            }
            try clearPendingLaunch(id)
        }
    }

    private func commit(port: Int, route: HarborProxyAgentRoute, closeOld: Bool,
                        mayCommit: () -> Bool) async throws {
        guard let gateway = gateways[port], gateway.isReady else { throw Failure.unknownGateway }
        guard !route.nodeID.isEmpty, route.nodeID.utf8.count <= 256,
              route.endpointSignature.utf8.count == 64, route.engines.count == 1, route.underlayID == nil,
              route.nativeUnderlaySignature.map({ signature in
                  signature.utf8.count == 64 && signature.utf8.allSatisfy {
                      (48...57).contains($0) || (97...102).contains($0)
                  } && route.underlayID == nil && route.warpEndpoint == nil &&
                      route.underlayNodeID.map { !$0.isEmpty && $0 != route.nodeID && $0.utf8.count <= 256 } == true
              }) ?? true,
              route.forcedDomains.count <= 256, route.localHostAddresses.count <= 256 else {
            throw Failure.invalidRecord
        }
        let records = Dictionary(grouping: route.engines, by: \.id)
        guard records.values.allSatisfy({ $0.count == 1 }),
              let primary = records[route.primaryID]?.first,
              primary.kind == .mihomo, primary.dependencyIDs.isEmpty else {
            throw Failure.invalidRecord
        }
        for record in route.engines {
            guard validPaths(record), configurationValid(record), record.identity.isCurrent,
                  record.identity.matchesExecutable(at: executable(record.kind)),
                  HarborLoopbackTCP.isListening(record.port), HarborLoopbackTCP.isListening(record.port + 1),
                  journal.ports.allSatisfy({ abs($0 - record.port) > 1 }) else { throw Failure.invalidRecord }
            if let existing = journal.engines[record.id] {
                guard existing == record else { throw Failure.invalidRecord }
            } else {
                // Only the resident agent may create formal engines now.
                throw Failure.invalidRecord
            }
            // No dependency may be shared by unrelated active routes.
            for other in journal.routes.values where other.primaryID != route.primaryID {
                guard !other.engines.contains(where: { $0.id == record.id }) else { throw Failure.engineInUse }
            }
        }
        let epoch = networkEpoch
        let target = try backend(route)
        let changing = gateway.activeBackendID != target.id || healthy[port] != true
        guard networkOnline, mayCommit() else { throw Failure.switchUnverified }

        var verifiedAt = lastHealth[port] ?? .now
        if changing {
            let verified = await verifyCandidate(port: port, record: primary)
            refreshDefaultRoute()
            guard verified, !Task.isCancelled, networkOnline, epoch == networkEpoch, mayCommit(),
                  gateway.isReady, routeAlive(route) else { throw Failure.switchUnverified }
            verifiedAt = .now
        }

        // Until the candidate has passed, new traffic still uses the old
        // route. Persist the verified intent, then change the one forwarding
        // target without another network round trip or a listener restart.
        let oldJournal = journal
        journal.routes[port] = route
        journal.suspendedPorts?.remove(port)
        do { try persist() } catch {
            journal = oldJournal
            throw Failure.persistenceFailed
        }
        if changing {
            do {
                try gateway.route(to: target, closeOldConnections: closeOld)
            } catch {
                journal = oldJournal
                do { try persist() } catch {
                    gateway.suspendRouting(closeExisting: true)
                    healthy[port] = false
                    throw Failure.switchRollbackFailed
                }
                throw Failure.switchUnverified
            }
        }
        healthy[port] = true
        lastHealth[port] = verifiedAt
        lastProbe[route.primaryID] = verifiedAt
        recovery.removeValue(forKey: route.primaryID)
    }

    private func verifyCandidate(port: Int, record: HarborProxyAgentEngineRecord) async -> Bool {
        if let isolatedSwitchVerification { return await isolatedSwitchVerification(port, record.id) }
        if let isolatedVerification { return await isolatedVerification(record.port) }
        async let http = probe(port: record.port, scheme: "http", seconds: 4)
        async let socks = probe(port: record.port + 1, scheme: "socks5h", seconds: 4)
        let (httpOK, socksOK) = await (http, socks)
        return httpOK && socksOK
    }

    private func recordExit(port: Int, backendID: UUID, ip: String) throws {
        guard var route = journal.routes[port], route.primaryID == backendID,
              gateways[port]?.activeBackendID == backendID,
              let address = HarborIPAddress.normalizedLiteral(ip), !HarborIPAddress.isLocal(address) else {
            throw Failure.invalidRecord
        }
        guard route.observedExitIP != address else { return }
        let previous = journal
        route.observedExitIP = address
        journal.routes[port] = route
        do { try persist() } catch { journal = previous; throw Failure.persistenceFailed }
    }

    private func backend(_ route: HarborProxyAgentRoute) throws -> HarborLocalProxyGateway.Backend {
        guard let primary = journal.engines[route.primaryID], (1024...65534).contains(primary.port) else {
            throw Failure.invalidRecord
        }
        return .init(id: primary.id, httpPort: UInt16(primary.port), socksPort: UInt16(primary.port + 1))
    }

    private func stopGateway(_ port: Int) throws {
        guard !systemReferences(port) else { throw Failure.systemProxyReference }
        let previous = journal
        journal.ports.remove(port)
        journal.routes.removeValue(forKey: port)
        journal.suspendedPorts?.remove(port)
        do { try persist() } catch {
            journal = previous
            throw Failure.persistenceFailed
        }
        gateways.removeValue(forKey: port)?.stop()
        healthy.removeValue(forKey: port)
        lastHealth.removeValue(forKey: port)
    }

    private func retireEngine(_ id: UUID) async throws {
        guard let record = journal.engines[id] else { return }
        guard journal.pendingRestarts?.contains(id) != true else { throw Failure.stopFailed }
        guard !journal.routes.values.contains(where: { $0.engines.contains(where: { $0.id == id }) }),
              !journal.engines.values.contains(where: { $0.dependencyIDs.contains(id) }),
              gateways.values.allSatisfy({ $0.connectionCount(backendID: id) == 0 }) else {
            throw Failure.engineInUse
        }
        guard await stopProcess(record), validPaths(record),
              !HarborLoopbackTCP.isListening(record.port), !HarborLoopbackTCP.isListening(record.port + 1) else {
            throw Failure.stopFailed
        }
        if record.promotedWARP {
            try? fm.removeItem(atPath: record.directoryPath)
            guard !fm.fileExists(atPath: record.directoryPath) else { throw Failure.stopFailed }
        } else {
            try? fm.removeItem(atPath: record.configurationPath)
            try? fm.removeItem(atPath: record.configurationPath + ".pid")
            try? fm.removeItem(atPath: record.directoryPath)
            guard !fm.fileExists(atPath: record.configurationPath),
                  !fm.fileExists(atPath: record.directoryPath) else { throw Failure.stopFailed }
        }
        let previous = journal
        journal.engines.removeValue(forKey: id)
        do { try persist() } catch {
            journal = previous
            throw Failure.persistenceFailed
        }
        children.removeValue(forKey: id)
    }

    private func stopProcess(_ record: HarborProxyAgentEngineRecord) async -> Bool {
        guard record.identity.isCurrent else {
            // A recycled PID is never signaled. The old port must also be
            // free before a restart or removal of its configuration.
            // Process identity can disappear just before the kernel releases
            // its listener sockets. Allow a bounded grace interval without
            // sending any signal to a new or unknown listener owner.
            let deadline = ContinuousClock.now + .seconds(1)
            repeat {
                if !HarborLoopbackTCP.isListening(record.port) && !HarborLoopbackTCP.isListening(record.port + 1) {
                    return true
                }
                if Task.isCancelled { return false }
                try? await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            return false
        }
        guard validPaths(record), record.identity.matchesExecutable(at: executable(record.kind)) else { return false }
        if let child = children[record.id], child.processIdentifier == record.identity.pid {
            return await HarborProxyCommand.stop(child)
        }
        let identity = record.identity
        // A recovered record must describe this exact command, not just a
        // process running the same executable. Never signal another owner's
        // engine based only on a PID stored in the journal.
        let expected = executable(record.kind).path + (record.kind == .xray
            ? " run -config " + record.configurationPath
            : " -d " + record.directoryPath + " -f " + record.configurationPath)
        guard parentPID(identity.pid) == 1 || (isolatedVerification != nil && parentPID(identity.pid) == getpid()),
              let command = try? await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
                  arguments: ["-ww", "-p", String(identity.pid), "-o", "command="],
                  timeout: 3, outputLimit: 16_384),
              command.status == 0,
              String(decoding: command.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == expected,
              identity.isCurrent else { return false }
        _ = Darwin.kill(identity.pid, SIGTERM)
        for _ in 0..<15 where identity.isCurrent {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if identity.isCurrent {
            _ = Darwin.kill(identity.pid, SIGKILL)
            for _ in 0..<20 where identity.isCurrent {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return !identity.isCurrent
    }

    private func executable(_ kind: HarborProxyAgentEngineKind) -> URL {
        root.appendingPathComponent(kind.rawValue)
    }

    private func validPaths(_ record: HarborProxyAgentEngineRecord) -> Bool {
        guard (18200...19398).contains(record.port), record.configurationDigest.count == 32 else { return false }
        let file = URL(fileURLWithPath: record.configurationPath).standardizedFileURL
        let directory = URL(fileURLWithPath: record.directoryPath).standardizedFileURL
        let base = root.standardizedFileURL
        if record.promotedWARP {
            return record.kind == .mihomo && directory.deletingLastPathComponent().path == base.path
                && uuidSuffix(directory.lastPathComponent, prefix: "warp-probe-")
                && file.path == directory.appendingPathComponent("config.json").path
        }
        return file.deletingLastPathComponent().path == base.path && file.pathExtension == "json"
            && file.deletingPathExtension().lastPathComponent == "probe-runtime-\(record.id.uuidString)"
            && directory.path == file.deletingPathExtension().appendingPathExtension("data").path
    }

    private func uuidSuffix(_ name: String, prefix: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    private func privateRead(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidRecord }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw Failure.invalidRecord
        }
        return data
    }

    private func configurationValid(_ record: HarborProxyAgentEngineRecord) -> Bool {
        guard validPaths(record) else { return false }
        let file = URL(fileURLWithPath: record.configurationPath)
        let directory = URL(fileURLWithPath: record.directoryPath)
        var info = stat()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              let data = try? privateRead(file, limit: 1_048_576),
              Data(SHA256.hash(data: data)) == record.configurationDigest else { return false }
        return configurationValid(data, kind: record.kind, port: record.port)
    }

    private func configurationValid(_ data: Data, kind: HarborProxyAgentEngineKind, port: Int) -> Bool {
        guard let document = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        if kind == .xray {
            let keys: Set<String> = ["log", "dns", "inbounds", "outbounds", "routing"]
            guard Set(document.keys).isSubset(of: keys),
                  let inbounds = document["inbounds"] as? [[String: Any]], inbounds.count == 2,
                  inbounds.allSatisfy({ $0["listen"] as? String == "127.0.0.1" }),
                  inbounds.contains(where: { $0["protocol"] as? String == "http" && $0["port"] as? Int == port }),
                  inbounds.contains(where: { $0["protocol"] as? String == "socks" && $0["port"] as? Int == port + 1 }),
                  let outbounds = document["outbounds"] as? [[String: Any]],
                  outbounds.allSatisfy({ ["vless", "vmess", "trojan", "shadowsocks", "freedom", "blackhole"].contains($0["protocol"] as? String ?? "") })
            else { return false }
        } else {
            let keys: Set<String> = ["port", "socks-port", "allow-lan", "bind-address", "mode", "log-level",
                "dns", "proxies", "rules", "geodata-mode", "hosts"]
            guard Set(document.keys).isSubset(of: keys),
                  document["allow-lan"] as? Bool == false, document["bind-address"] as? String == "127.0.0.1",
                  document["port"] as? Int == port, document["socks-port"] as? Int == port + 1,
                  let proxies = document["proxies"] as? [[String: Any]],
                  !proxies.isEmpty, proxies.count <= 2,
                  proxies.allSatisfy({ ["openvpn", "masque", "socks5", "wireguard", "vless", "vmess", "trojan", "ss"].contains($0["type"] as? String ?? "")
                      && $0["skip-cert-verify"] as? Bool != true }) else { return false }
            if proxies.count == 2 {
                guard proxies[0]["type"] as? String == "openvpn",
                      proxies[0]["name"] as? String == "selected",
                      let dialer = proxies[0]["dialer-proxy"] as? String,
                      ["underlay", "warp"].contains(dialer),
                      proxies[1]["name"] as? String == dialer,
                      proxies[1]["dialer-proxy"] == nil else { return false }
            } else if proxies[0]["dialer-proxy"] != nil { return false }
        }
        return true
    }

    private func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard withUnsafeMutablePointer(to: &info, { proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, $0, size) }) == size else {
            return nil
        }
        return Int32(info.pbi_ppid)
    }

    private func routeAlive(_ route: HarborProxyAgentRoute) -> Bool {
        guard route.engines.count == (route.underlayID == nil ? 1 : 2),
              Set(route.engines.map(\.id)) == Set([route.primaryID] + (route.underlayID.map { [$0] } ?? [])),
              let primary = journal.engines[route.primaryID],
              primary.dependencyIDs == Set(route.underlayID.map { [$0] } ?? []) else { return false }
        return route.engines.allSatisfy { item in
            guard let record = journal.engines[item.id], record.identity.isCurrent,
                  configurationValid(record) else { return false }
            return HarborLoopbackTCP.isListening(record.port) && HarborLoopbackTCP.isListening(record.port + 1)
        }
    }

    private func refreshedRoute(_ route: HarborProxyAgentRoute) -> HarborProxyAgentRoute {
        HarborProxyAgentRoute(nodeID: route.nodeID, endpointSignature: route.endpointSignature,
            primaryID: route.primaryID, underlayID: route.underlayID, underlayNodeID: route.underlayNodeID,
            warpEndpoint: route.warpEndpoint, ruleMode: route.ruleMode, forcedDomains: route.forcedDomains,
            localHostAddresses: route.localHostAddresses, observedExitIP: route.observedExitIP,
            engines: route.engines.compactMap { journal.engines[$0.id] },
            nativeUnderlaySignature: route.nativeUnderlaySignature)
    }

    private func snapshot() -> HarborProxyAgentSnapshot {
        .init(gateways: journal.ports.sorted().map { port in
            .init(port: port, ready: gateways[port]?.isReady == true,
                  route: journal.routes[port].map(refreshedRoute), healthy: healthy[port] == true,
                  lastHealth: lastHealth[port], routingBackendID: gateways[port]?.activeBackendID)
        }, engines: Array(journal.engines.values),
            pendingLaunchPorts: (journal.pendingLaunches ?? [:]).mapValues(\.port), operationInProgress: busy,
            verifiesCandidatesBeforeSwitch: true, supportsMihomoResident: true,
            mihomoResident: residentSnapshot(), supportsMihomoIdleStart: true, supportsProbeTarget: true,
            supportsMihomoApplicationPolicy: true)
    }

    private func persist() throws {
        for (port, route) in Array(journal.routes) { journal.routes[port] = refreshedRoute(route) }
        let data = try JSONEncoder().encode(journal)
        guard data.count <= 1_048_576 else { throw Failure.persistenceFailed }
        let marker = activeMarker
        let needsKeepAlive = !applicationSession && !restartSuppressed &&
            (!journal.ports.isEmpty || !journal.engines.isEmpty || !(journal.pendingLaunches ?? [:]).isEmpty || mihomoResident.hasState || mihomoResident.operationInProgress)
        let hadMarker = fm.fileExists(atPath: marker.path)
        // Create the restart marker before the journal commit. After the
        // atomic rename succeeds, marker cleanup is best-effort and cannot
        // falsely report that a durable transaction was rolled back.
        if needsKeepAlive && !hadMarker { try atomicWrite(Data("active".utf8), to: marker) }
        do { try atomicWrite(data, to: journalURL) }
        catch {
            if needsKeepAlive && !hadMarker { try? fm.removeItem(at: marker) }
            throw error
        }
        if !needsKeepAlive && hadMarker { try? fm.removeItem(at: marker) }
    }

    private func atomicWrite(_ data: Data, to destination: URL) throws {
        let staged = root.appendingPathComponent(".agent-\(UUID().uuidString)")
        let fd = Darwin.open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.persistenceFailed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? fm.removeItem(at: staged) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(staged.path, destination.path) == 0 else { throw Failure.persistenceFailed }
    }

    /// Check inactive services too: they may become active without warning.
    private func systemReferences(_ port: Int) -> Bool {
        guard let prefs = SCPreferencesCreate(nil, "com.codexharbor.proxy-agent" as CFString, nil),
              let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { return true }
        if let effective = SCDynamicStoreCopyProxies(nil) as? [String: Any],
           HarborSystemProxyNetworkSetup.usesLoopback(effective, httpPort: port) { return true }
        return services.contains { service in
            guard let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  let values = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] else { return false }
            return HarborSystemProxyNetworkSetup.usesLoopback(values, httpPort: port)
        }
    }

    /// Reconcile the interval between a recovery launch and identity commit.
    /// Restart intents refer to existing configurations, never delete them.
    private func recoverPendingRestarts() async throws {
        for id in journal.pendingRestarts ?? [] {
            guard var record = journal.engines[id], configurationValid(record) else {
                throw Failure.invalidRecord
            }
            let identity: HarborProcessIdentity?
            if let child = children[id], child.isRunning {
                identity = HarborProcessIdentity.capture(pid: child.processIdentifier)
                guard identity != nil else { throw Failure.invalidRecord }
            } else if record.identity.isCurrent {
                identity = record.identity
            } else {
                let expected = executable(record.kind).path + (record.kind == .xray
                    ? " run -config " + record.configurationPath
                    : " -d " + record.directoryPath + " -f " + record.configurationPath)
                let result = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
                    arguments: ["-axww", "-o", "uid=", "-o", "pid=", "-o", "ppid=", "-o", "command="],
                    timeout: 3, outputLimit: 2_000_000)
                guard result.status == 0 else { throw Failure.stopFailed }
                let matches = String(decoding: result.data, as: UTF8.self)
                    .split(whereSeparator: \.isNewline).compactMap { line -> HarborProcessIdentity? in
                        let fields = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
                        guard fields.count == 4, UInt32(fields[0]) == getuid(), fields[2] == "1",
                              fields[3] == expected, let pid = Int32(fields[1]),
                              let found = HarborProcessIdentity.capture(pid: pid),
                              found.matchesExecutable(at: executable(record.kind))
                        else { return nil }
                        return found
                    }
                guard matches.count <= 1 else { throw Failure.invalidRecord }
                identity = matches.first
            }
            if let identity {
                guard identity.isCurrent,
                      identity.matchesExecutable(at: executable(record.kind)) else {
                    throw Failure.invalidRecord
                }
                record.identity = identity
            } else {
                guard !HarborLoopbackTCP.isListening(record.port),
                      !HarborLoopbackTCP.isListening(record.port + 1) else { throw Failure.stopFailed }
            }
            let previous = journal
            journal.engines[id] = record
            journal.pendingRestarts?.remove(id)
            do { try persist() } catch { journal = previous; throw error }
        }
    }

    private func restartEngine(_ id: UUID) async -> Bool {
        guard var record = journal.engines[id], configurationValid(record),
              record.kind == .mihomo, record.dependencyIDs.isEmpty,
              journal.pendingRestarts?.contains(id) != true, !record.identity.isCurrent,
              !HarborLoopbackTCP.isListening(record.port), !HarborLoopbackTCP.isListening(record.port + 1) else { return false }
        let beforeIntent = journal
        journal.pendingRestarts = (journal.pendingRestarts ?? []).union([id])
        do { try persist() } catch { journal = beforeIntent; return false }
        let process = Process()
        configureMihomo(process, file: URL(fileURLWithPath: record.configurationPath),
                  directory: URL(fileURLWithPath: record.directoryPath))
        do {
            try process.run()
            children[id] = process
            guard let identity = HarborProcessIdentity.capture(pid: process.processIdentifier),
                  identity.matchesExecutable(at: executable(record.kind)) else {
                throw Failure.invalidRecord
            }
            record.identity = identity
            let previous = journal
            journal.engines[id] = record
            journal.pendingRestarts?.remove(id)
            do { try persist() } catch { journal = previous; throw error }
            let deadline = ContinuousClock.now + .seconds(8)
            while process.isRunning, ContinuousClock.now < deadline {
                if HarborLoopbackTCP.isListening(record.port), HarborLoopbackTCP.isListening(record.port + 1),
                   identity.isCurrent { return true }
                try await Task.sleep(for: .milliseconds(75))
            }
        } catch {}
        if await HarborProxyCommand.stop(process) {
            try? await recoverPendingRestarts()
        }
        return false
    }

    private func verify(_ route: HarborProxyAgentRoute) async -> Bool {
        guard let record = journal.engines[route.primaryID], routeAlive(route), networkOnline else { return false }
        if let isolatedVerification { return await isolatedVerification(record.port) && routeAlive(route) }
        async let http = probe(port: record.port, scheme: "http")
        async let socks = probe(port: record.port + 1, scheme: "socks5h")
        let (a, b) = await (http, socks)
        guard a && b && routeAlive(route) else { return false }
        if route.nodeID == HarborIndependentWARP.nodeID {
            return await HarborWARPConnectivity.check(httpPort: record.port).verified && routeAlive(route)
        }
        return true
    }

    private func probe(port: Int, scheme: String, seconds: Int = 5) async -> Bool {
        return await withTaskGroup(of: Bool.self) { group in
            let targets = ["https://www.gstatic.com/generate_204", "https://example.com/"]
            for (index, target) in targets.enumerated() {
                group.addTask {
                    if index > 0 {
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
                    }
                    guard !Task.isCancelled else { return false }
                    let result = try? await HarborProxyCommand.run(URL(fileURLWithPath: "/usr/bin/curl"),
                        arguments: ["--disable", "--silent", "--fail", "--max-time", String(seconds), "--max-filesize", "16384",
                            "--proto", "=https", "--proxy", "\(scheme)://127.0.0.1:\(port)", "--noproxy", "",
                            "--output", "/dev/null", "--write-out", "%{http_code}", "--url", target],
                        timeout: TimeInterval(seconds) + 0.5, outputLimit: 32)
                    guard let result, result.status == 0,
                          let code = Int(String(decoding: result.data, as: UTF8.self)),
                          (200..<300).contains(code) else { return false }
                    return !target.hasSuffix("generate_204") || code == 204
                }
            }
            for await verified in group where verified {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    private func restoreFailedSystemProxy(port: Int) async {
        guard networkOnline, !hasLiveController else { return }
        if let isolatedSystemProxyRelease {
            isolatedSystemProxyRelease(port)
            return
        }
        guard isolatedVerification == nil, HarborSystemProxy.ownedHTTPPort == port else { return }
        do {
            if try await HarborSystemProxy.restoreFailedListener(port) {
                NSLog("HarborProxy resident: restored managed system proxy after route failure")
            }
        } catch {
            NSLog("HarborProxy resident: could not restore managed system proxy after route failure")
        }
    }

    private func repairDeadSystemProxy(port: Int?) async {
        guard !repairingDeadSystemProxy else { return }
        if let port, HarborLoopbackTCP.isListening(port), HarborLoopbackTCP.isListening(port + 1) {
            return
        }
        if let isolatedSystemProxyRelease, let port {
            isolatedSystemProxyRelease(port)
            return
        }
        guard isolatedVerification == nil, HarborSystemProxy.hasBackup,
              .now >= deadSystemProxyRetryAfter else { return }
        deadSystemProxyRetryAfter = .now + .seconds(10)
        repairingDeadSystemProxy = true
        defer { repairingDeadSystemProxy = false }
        do {
            if try await HarborSystemProxy.restoreDeadManagedListener(port) {
                NSLog("HarborProxy resident: released system settings for a dead listener")
            }
        } catch {
            NSLog("HarborProxy resident: dead listener settings could not be restored; will retry")
        }
    }

    private func tick() async {
        if catalogTransfer?.expired() == true { catalogTransfer = nil }
        guard !starting, !busy, !repairingDeadSystemProxy, applicationQuitWork == nil else { return }
        if startupError != nil {
            await repairDeadSystemProxy(port: nil)
            if isolatedVerification == nil, !HarborSystemProxy.currentUsesManagedListener {
                try? fm.removeItem(at: activeMarker)
            }
            return
        }
        if mihomoResident.hasState || mihomoResident.operationInProgress {
            guard !mihomoResident.operationInProgress,
                  !applicationSession || mihomoStartedInSession else { return }
            if mihomoResident.snapshot == nil {
                if mihomoRecoveryError != "RESIDENT_RESTART_LIMIT" {
                    await recoverMihomoResident()
                    try? persist()
                }
                if mihomoResident.snapshot == nil, mihomoRecoveryError != nil || !hasLiveController {
                    await repairDeadSystemProxy(port: mihomoResident.intendedPort)
                }
                return
            }
            // A locally healthy resident core remains selected. Detached
            // WAN failures do not authorize changing the system proxy.
            // No periodic external health probe is needed without a GUI.
            await mihomoResident.maintainAuxiliary()
            await mihomoResident.refreshAutomaticSelection()
            mihomoResident.scheduleAutomaticProbe()
            return
        }
        busy = true
        defer { busy = false }
        if !hasLiveController && journal.ports.isEmpty && journal.engines.isEmpty && (journal.pendingLaunches ?? [:]).isEmpty {
            guard !applicationSession else { return }
            if let idleSince, Date.now.timeIntervalSince(idleSince) >= 60 { exit(0) }
            if idleSince == nil { idleSince = .now }
            return
        }
        idleSince = nil
        guard !hasLiveController else { return } // The responsive UI coordinates live switching.
        guard isolatedVerification != nil else {
            await repairDeadSystemProxy(port: HarborSystemProxy.ownedHTTPPort)
            return
        }
        refreshDefaultRoute()
        let generation = recoveryGeneration
        let epoch = networkEpoch
        func valid() -> Bool {
            refreshDefaultRoute()
            return !hasLiveController && networkOnline && generation == recoveryGeneration && epoch == networkEpoch
        }
        try? await recoverPendingLaunches()
        try? await recoverPendingRestarts()
        guard !hasLiveController, generation == recoveryGeneration else { return }
        // Retire abandoned candidates/old drained backends, dependents first.
        for _ in 0..<6 {
            let removable = journal.engines.values.filter { record in
                !journal.routes.values.contains(where: { $0.engines.contains(where: { $0.id == record.id }) })
                    && !journal.engines.values.contains(where: { $0.dependencyIDs.contains(record.id) })
                    && gateways.values.allSatisfy { $0.connectionCount(backendID: record.id) == 0 }
            }
            guard !removable.isEmpty else { break }
            let count = journal.engines.count
            for record in removable {
                guard !hasLiveController, generation == recoveryGeneration else { return }
                try? await retireEngine(record.id)
            }
            if journal.engines.count == count { break }
        }
        guard valid() else { return }
        for port in journal.ports.sorted() {
            guard valid() else { return }
            guard let gateway = gateways[port] else { continue }
            if !gateway.isReady {
                healthy[port] = false
                try? await gateway.start()
                if !gateway.isReady { await restoreFailedSystemProxy(port: port) }
            }
            if journal.routes[port] == nil, !systemReferences(port) { try? stopGateway(port) }
        }
        var handled = Set<UUID>()
        for route in Array(journal.routes.values) where handled.insert(route.primaryID).inserted {
            guard valid() else { return }
            let id = route.primaryID
            let ports = journal.routes.filter { $0.value.primaryID == id }.map(\.key)
            var state = recovery[id] ?? Recovery()
            guard .now >= state.nextAttempt else { continue }
            let alive = routeAlive(route)
            let due = Date.now.timeIntervalSince(lastProbe[id] ?? .distantPast) >= HarborProxyHealthPolicy.healthInterval
            if alive && !due && ports.allSatisfy({ healthy[$0] == true && gateways[$0]?.isReady == true && gateways[$0]?.activeBackendID == id }) { continue }
            lastProbe[id] = .now
            let verified = alive ? await verify(route) : false
            guard valid() else { return }
            if verified {
                if publishRecoveredRoute(route, ports: ports) {
                    recovery.removeValue(forKey: id)
                } else {
                    state.nextAttempt = .now + .seconds(10)
                    recovery[id] = state
                }
                continue
            }
            if state.cooling { state.policy.cooldownElapsed(); state.cooling = false }
            let action = state.policy.recordFailure(engineUnavailable: !alive)
            if case .recheck(let delay) = action {
                for port in ports { healthy[port] = false }
                state.nextAttempt = .now + .seconds(delay)
                recovery[id] = state
                continue
            }
            guard state.policy.beginRecovery() else {
                scheduleFailure(&state)
                recovery[id] = state
                continue
            }
            for port in ports {
                gateways[port]?.suspendRouting(closeExisting: true)
                healthy[port] = false
                await restoreFailedSystemProxy(port: port)
                guard valid() else { return }
            }
            // Recovery uses the same verified configuration and ports; no
            // unapproved node, different network class or direct fallback.
            let ids = [route.primaryID] + (route.underlayID.map { [$0] } ?? [])
            var stopped = true
            for engineID in ids {
                guard valid() else { return }
                guard journal.pendingRestarts?.contains(engineID) != true,
                      let record = journal.engines[engineID], await stopProcess(record) else { stopped = false; break }
                guard valid() else { return }
            }
            var rebuilt = stopped
            if rebuilt {
                for engineID in ids.reversed() {
                    guard valid() else { return }
                    if !(await restartEngine(engineID)) { rebuilt = false; break }
                    guard valid() else { return }
                }
            }
            let verifiedRebuild = rebuilt ? await verify(route) : false
            guard valid() else { return }
            if verifiedRebuild && publishRecoveredRoute(route, ports: ports) {
                recovery.removeValue(forKey: id)
            } else {
                guard valid() else { return }
                scheduleFailure(&state)
                recovery[id] = state
            }
        }
    }

    /// Publish only when the forwarding target actually changes successfully.
    /// A failed listener bind or journal write never counts as network health.
    private func publishRecoveredRoute(_ route: HarborProxyAgentRoute, ports: [Int]) -> Bool {
        guard routeAlive(route), let target = try? backend(route) else { return false }
        var recovered = Set<Int>()
        for port in ports {
            guard let gateway = gateways[port], gateway.isReady else {
                healthy[port] = false; continue
            }
            do {
                try gateway.route(to: target)
                guard gateway.activeBackendID == target.id else { throw Failure.invalidRecord }
                recovered.insert(port)
            } catch { healthy[port] = false }
        }
        let oldSuspension = journal.suspendedPorts
        journal.suspendedPorts?.subtract(recovered)
        do { try persist() } catch {
            journal.suspendedPorts = oldSuspension
            for port in recovered {
                gateways[port]?.suspendRouting(closeExisting: true)
                healthy[port] = false
            }
            return false
        }
        for port in recovered {
            healthy[port] = true
            lastHealth[port] = .now
        }
        return recovered.count == ports.count
    }

    private func scheduleFailure(_ state: inout Recovery) {
        switch state.policy.recoveryFailed() {
        case .recover(let delay): state.nextAttempt = .now + .seconds(delay)
        case .cooldown(let delay):
            state.cooling = true
            state.nextAttempt = .now + .seconds(delay)
        default: state.nextAttempt = .now + .seconds(60)
        }
    }
}
