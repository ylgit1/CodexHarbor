import CodexHarborCore
import CryptoKit
import Darwin
import Foundation
import ServiceManagement

/// Persistent authenticated XPC control connection to the resident proxy
/// runtime. Never touches the separate ChatGPT Bridge launch agent.
@MainActor
final class HarborProxyAgentClient {
    static let shared = HarborProxyAgentClient()

    enum Failure: LocalizedError {
        case helperMissing, registrationFailed, approvalRequired, migrationUnsafe, disconnected, invalidReply, remote(String)
        var errorDescription: String? {
            switch self {
            case .helperMissing: "安装包缺少独立代理服务"
            case .registrationFailed: "无法注册用户级代理服务"
            case .approvalRequired: "请在代理设置中授权后台服务，或前往系统设置允许后台运行"
            case .migrationUnsafe: "请先正常断开代理并完成系统代理恢复，再迁移后台服务"
            case .disconnected: "代理服务控制连接已断开"
            case .invalidReply: "代理服务返回无效响应"
            case .remote("AGENT_STARTING"): "独立代理服务正在恢复上次连接"
            case .remote("LEGACY_RUNTIME_ACTIVE"): "旧版代理仍在运行，请先正常关闭旧连接"
            case .remote("RESIDENT_RUNTIME_ACTIVE"): "Mihomo 常驻服务正在运行"
            case .remote("RESIDENT_SELECTION_FAILED"): "节点选择未获内核确认，请检查实际选择"
            case .remote("RESIDENT_OPERATION_FAILED"): "Mihomo 常驻服务操作未完成"
            case .remote("CATALOG_TRANSFER_FAILED"): "节点目录传输未完成或超过安全限制，未确认更新"
            case .remote("SYSTEM_PROXY_REPAIR_IN_PROGRESS"): "正在恢复失效的 macOS 系统代理"
            case .remote("PROBE_CAPACITY"): "内核正在更新或测速名额已满，待复测"
            case .remote("PROBE_CONFIGURATION_CHANGED"): "节点配置已变化，本次测速已作废"
            case .remote("PROBE_CONTROLLER_UNAVAILABLE"): "内核测速接口未响应，本次未测"
            case .remote("PROBE_TARGET_FAILED"): "测试站点超时或代理握手失败"
            case .remote("SYSTEM_PROXY_STILL_REFERENCES_PORT"): "系统代理仍引用此端口，不能停止内核"
            case .remote("SWITCH_VERIFICATION_FAILED"): "新线路的 HTTP/SOCKS5 验证未通过，已保留原线路"
            case .remote("SWITCH_ROLLBACK_FAILED"): "新线路验证失败，旧线路未能恢复；已暂停转发"
            case .remote(let code): "代理服务操作失败（\(code)）"
            }
        }
    }

    private var connection: NSXPCConnection?
    private var connectionID: UUID?
    private var registering: Task<Void, any Error>?
    private var heartbeatTask: Task<Void, Never>?

    private var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(HarborProxyAgentConstants.label + ".plist")
    }
    private var domain: String { "gui/\(getuid())" }
    private var service: SMAppService { .agent(plistName: HarborProxyLoginPolicy.plistName) }
    private var hasBundledService: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents/" + HarborProxyLoginPolicy.plistName).path)
    }
    private let migrationKey = "networkProxySMAppServiceChosen"
    private var migrating = false
    private var hasLegacyPlist: Bool {
        var info = stat()
        return lstat(plistURL.path, &info) == 0 || errno != ENOENT
    }

    var loginServiceDescription: String {
        guard hasBundledService else { return "旧版后台服务（开发构建）" }
        if hasLegacyPlist && !UserDefaults.standard.bool(forKey: migrationKey) {
            return SMAppService.statusForLegacyPlist(at: plistURL) == .requiresApproval
                ? "已有后台配置等待系统授权" : "沿用现有后台配置"
        }
        switch service.status {
        case .enabled: return "已授权 · 登录时启动后台服务"
        case .requiresApproval: return "等待系统授权"
        case .notRegistered: return "尚未授权后台服务"
        case .notFound: return "后台服务配置未找到"
        @unknown default: return "后台服务状态未知"
        }
    }

    var isLoginServiceEnabled: Bool {
        hasBundledService && !hasLegacyPlist && service.status == .enabled
    }

    /// Explicit, idle-only migration. Once modern registration is selected,
    /// a missing approval never triggers a legacy registration fallback.
    func setLoginServiceEnabled(_ enabled: Bool) async throws {
        guard !migrating, registering == nil, hasBundledService,
              HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
            throw Failure.migrationUnsafe
        }
        migrating = true
        defer { migrating = false }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HarborProxyAgent")
        try HarborAgentSigningRequirement.verifyPeer(at: helper, identifier: HarborProxyAgentConstants.label)
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")
        let target = domain + "/" + HarborProxyAgentConstants.label
        let fm = FileManager.default
        if hasLegacyPlist {
            guard enabled else { throw Failure.migrationUnsafe }
            let legacy = try HarborProxyLoginPolicy.legacyHelper(at: plistURL)
            try HarborAgentSigningRequirement.verifyPeer(at: legacy, identifier: HarborProxyAgentConstants.label)
            // Retain the original registration file before changing launchd.
            let backup = HarborProxyAgentConstants.root.appendingPathComponent("registration-backups", isDirectory: true)
            try fm.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let saved = backup.appendingPathComponent("legacy-\(UUID().uuidString).plist")
            try HarborProxyPrivateFile.write(try HarborProxyPrivateFile.read(plistURL, limit: 65_536), to: saved)
            UserDefaults.standard.set(true, forKey: migrationKey)
            disconnect()
            guard HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
                throw Failure.migrationUnsafe
            }
            let loaded = try await HarborProxyCommand.run(launchctl, arguments: ["print", target], timeout: 3, outputLimit: 65_536)
            if loaded.status == 0 {
                let fields = String(decoding: loaded.data, as: UTF8.self)
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.contains("path = " + plistURL.path),
                      fields.contains("program = " + legacy.path),
                      HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
                    throw Failure.migrationUnsafe
                }
                let result = try await HarborProxyCommand.run(launchctl, arguments: ["bootout", target], timeout: 5, outputLimit: 0)
                guard result.status == 0 else { throw Failure.registrationFailed }
            }
            let checked = try await HarborProxyCommand.run(launchctl, arguments: ["print", target], timeout: 3, outputLimit: 0)
            guard checked.status != 0, HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
                throw Failure.migrationUnsafe
            }
            try fm.removeItem(at: plistURL)
        }
        guard HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
            throw Failure.migrationUnsafe
        }
        UserDefaults.standard.set(true, forKey: migrationKey)
        if enabled {
            if service.status == .enabled { return }
            if service.status == .requiresApproval { throw Failure.approvalRequired }
            let registered = try await HarborProxyCommand.run(launchctl, arguments: ["print", target], timeout: 3, outputLimit: 0)
            guard registered.status != 0 else { throw Failure.migrationUnsafe }
            try service.register()
            guard service.status == .enabled else { throw Failure.approvalRequired }
        } else {
            disconnect()
            let loginService = SMAppService.agent(plistName: HarborProxyLoginPolicy.plistName)
            if loginService.status == .enabled || loginService.status == .requiresApproval {
                try await loginService.unregister()
            }
        }
    }

    private func ensureRegistered() async throws {
        if let registering { return try await registering.value }
        let task = Task { try await self.registerIfNeeded() }
        registering = task
        defer { registering = nil }
        try await task.value
    }

    private func registerIfNeeded() async throws {
        guard !migrating else { throw Failure.migrationUnsafe }
        if hasBundledService && (UserDefaults.standard.bool(forKey: migrationKey) || !hasLegacyPlist) {
            guard !hasLegacyPlist, service.status == .enabled else { throw Failure.approvalRequired }
            return
        }
        if hasLegacyPlist && SMAppService.statusForLegacyPlist(at: plistURL) == .requiresApproval {
            throw Failure.approvalRequired
        }
        let target = domain + "/" + HarborProxyAgentConstants.label
        let executable = URL(fileURLWithPath: "/bin/launchctl")
        let status = try? await HarborProxyCommand.run(executable, arguments: ["print", target], timeout: 3, outputLimit: 0)
        if status?.status == 0 { return }

        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HarborProxyAgent")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.helperMissing }
        // Fail before registration if the helper has a different signer or
        // identifier. The same requirement is enforced on the XPC channel.
        do {
            try HarborAgentSigningRequirement.verifyPeer(at: helper, identifier: HarborProxyAgentConstants.label)
        } catch {
            throw Failure.registrationFailed
        }
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let plist: [String: Any] = [
            "Label": HarborProxyAgentConstants.label,
            "ProgramArguments": [helper.path],
            "MachServices": [HarborProxyAgentConstants.label: true],
            "RunAtLoad": false,
            "KeepAlive": ["PathState": [HarborProxyAgentConstants.activeMarker.path: true]],
            "ProcessType": "Standard", "ThrottleInterval": 10
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try HarborProbeFiles.replace(data, at: plistURL)
        let bootstrap = try await HarborProxyCommand.run(executable,
            arguments: ["bootstrap", domain, plistURL.path], timeout: 5, outputLimit: 0)
        if bootstrap.status != 0 {
            let checked = try? await HarborProxyCommand.run(executable, arguments: ["print", target], timeout: 3, outputLimit: 0)
            guard checked?.status == 0 else { throw Failure.registrationFailed }
        }
    }

    private func connect() async throws -> NSXPCConnection {
        if let connection { return connection }
        try await ensureRegistered()
        if let connection { return connection }
        let current = NSXPCConnection(machServiceName: HarborProxyAgentConstants.label, options: [])
        try HarborAgentSigningRequirement.authenticate(current, identifier: HarborProxyAgentConstants.label)
        current.remoteObjectInterface = NSXPCInterface(with: HarborProxyAgentRPC.self)
        let id = UUID()
        let disconnected: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.invalidate(id) }
        }
        current.invalidationHandler = disconnected
        current.interruptionHandler = disconnected
        connectionID = id
        connection = current
        current.resume()
        heartbeatTask = Task { @MainActor [weak self] in
            // Run on the UI actor itself so a stalled UI actually loses its
            // lease. Never reconnect from an obsolete heartbeat.
            while !Task.isCancelled {
                do { try await Task.sleep(for: HarborProxyControllerLease.heartbeatInterval) }
                catch { return }
                guard let self, self.connectionID == id else { return }
                guard HarborProxyManager.shared.canMaintainResidentProxy else { continue }
                _ = try? await self.call(.heartbeat)
            }
        }
        return current
    }

    private func invalidate(_ id: UUID) {
        guard connectionID == id else { return }
        connectionID = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        let old = connection
        connection = nil
        old?.invalidate()
    }

    func disconnect() {
        if let id = connectionID { invalidate(id) }
    }

    func call(_ command: HarborProxyAgentCommand, timeout: Duration = .seconds(15)) async throws -> HarborProxyAgentReply {
        try Task.checkCancellation()
        let request = try JSONEncoder().encode(HarborProxyAgentRequest(command))
        if request.count > HarborProxyAgentConstants.messageLimit {
            switch command {
            case .startMihomoResident, .updateMihomoResident:
                return try await transferCatalog(request, timeout: timeout)
            default: throw Failure.invalidReply
            }
        }
        return try await sendSingle(command, request: request, timeout: timeout)
    }

    private func transferCatalog(_ bytes: Data, timeout: Duration) async throws -> HarborProxyAgentReply {
        guard bytes.count <= HarborProxyCatalogTransfer.totalLimit else {
            throw Failure.remote("CATALOG_TRANSFER_FAILED")
        }
        let id = UUID()
        let digest = Data(SHA256.hash(data: bytes))
        _ = try await call(.beginCatalogTransfer(id: id, length: bytes.count, digest: digest))
        do {
            for offset in stride(from: 0, to: bytes.count, by: HarborProxyCatalogTransfer.chunkLimit) {
                try Task.checkCancellation()
                let end = min(offset + HarborProxyCatalogTransfer.chunkLimit, bytes.count)
                _ = try await call(.appendCatalogTransfer(id: id, offset: offset, chunk: bytes.subdata(in: offset..<end)))
            }
            return try await call(.finishCatalogTransfer(id: id), timeout: timeout)
        } catch {
            if !Task.isCancelled { _ = try? await call(.abortCatalogTransfer(id: id), timeout: .seconds(2)) }
            else { disconnect() }
            throw error
        }
    }

    private func sendSingle(_ command: HarborProxyAgentCommand, request: Data,
                            timeout: Duration) async throws -> HarborProxyAgentReply {
        let activeConnection = try await connect()
        try Task.checkCancellation()
        let activeConnectionID = connectionID
        let responseData: Data
        do {
            // Keep the continuation lifecycle separate from decoding. This
            // also avoids a Swift 6.3.3 Release optimizer ownership-check crash
            // when an optional snapshot is inspected in the same async SIL.
            responseData = try await HarborProxyAgentTransport.send(request, over: activeConnection, timeout: timeout)
        } catch {
            // Cancelled native latency requests must not disconnect the
            // shared authenticated channel or interrupt a Selector update.
            // Mihomo may finish its own bounded URL test after cancellation.
            let independentProbe: Bool
            if case .delayMihomoResident = command {
                switch error {
                case is CancellationError, HarborProxyAgentTransport.Failure.timeout:
                    independentProbe = true
                default: independentProbe = false
                }
            } else { independentProbe = false }
            if !independentProbe, let activeConnectionID {
                invalidate(activeConnectionID)
            }
            throw error
        }

        return try Self.decodeReply(responseData)
    }

    private static func decodeReply(_ data: Data) throws -> HarborProxyAgentReply {
        guard data.count <= HarborProxyAgentConstants.messageLimit else {
            throw Failure.invalidReply
        }

        let reply: HarborProxyAgentReply
        do {
            reply = try JSONDecoder().decode(HarborProxyAgentReply.self, from: data)
        } catch {
            throw Failure.invalidReply
        }

        if let snapshot = reply.snapshot,
           snapshot.version != HarborProxyAgentConstants.protocolVersion {
            throw Failure.invalidReply
        }
        if let errorCode = reply.errorCode {
            throw Failure.remote(errorCode)
        }
        return reply
    }

    func inspect() async throws -> HarborProxyAgentSnapshot {
        guard let snapshot = try await call(.inspect, timeout: .seconds(4)).snapshot else { throw Failure.invalidReply }
        return snapshot
    }

    /// Reuse the user's already approved launchd job. The old binary can be
    /// restarted only after every legacy listener and engine is released.
    func ensureMihomoAgent(requiringIdleStart: Bool = false) async throws -> HarborProxyAgentSnapshot {
        func supportsRequiredFeatures(_ snapshot: HarborProxyAgentSnapshot) -> Bool {
            snapshot.supportsMihomoResident == true &&
                snapshot.supportsMihomoApplicationPolicy == true &&
                (!requiringIdleStart || (snapshot.supportsMihomoIdleStart == true && snapshot.supportsProbeTarget == true))
        }
        let state = try await inspect()
        if supportsRequiredFeatures(state) { return state }
        guard state.gateways.isEmpty, state.engines.isEmpty, state.operationInProgress != true,
              (state.pendingLaunchPorts ?? [:]).isEmpty, state.mihomoResident == nil,
              HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
            throw Failure.migrationUnsafe
        }
        let legacy = hasLegacyPlist
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HarborProxyAgent").standardizedFileURL
        if legacy {
            guard try HarborProxyLoginPolicy.legacyHelper(at: plistURL) == helper else { throw Failure.migrationUnsafe }
        } else {
            guard hasBundledService, service.status == .enabled else { throw Failure.approvalRequired }
        }
        try HarborAgentSigningRequirement.verifyPeer(at: helper, identifier: HarborProxyAgentConstants.label)
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")
        let target = domain + "/" + HarborProxyAgentConstants.label
        let result = try await HarborProxyCommand.run(launchctl, arguments: ["print", target], timeout: 3, outputLimit: 65536)
        let fields = String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard result.status == 0,
              fields.contains("program = " + helper.path),
              !legacy || fields.contains("path = " + plistURL.path),
              HarborProxyLoginPolicy.isQuiescent(root: HarborProxyAgentConstants.root) else {
            throw Failure.migrationUnsafe
        }
        disconnect()
        if legacy {
            let unloaded = try await HarborProxyCommand.run(launchctl, arguments: ["bootout", target], timeout: 8, outputLimit: 0)
            guard unloaded.status == 0 else { throw Failure.registrationFailed }
            let loaded = try await HarborProxyCommand.run(launchctl, arguments: ["bootstrap", domain, plistURL.path],
                                                         timeout: 8, outputLimit: 0)
            guard loaded.status == 0 else { throw Failure.registrationFailed }
        } else {
            let stopped = try await HarborProxyCommand.run(launchctl, arguments: ["kill", "SIGTERM", target],
                                                          timeout: 4, outputLimit: 0)
            guard stopped.status == 0 else { throw Failure.registrationFailed }
        }
        for _ in 0..<5 {
            if let updated = try? await inspect(), supportsRequiredFeatures(updated) { return updated }
            disconnect()
            try await Task.sleep(for: .milliseconds(500))
        }
        throw Failure.registrationFailed
    }

    func startMihomo(nodes: [HarborProxyNode], selectedID: String?, httpPort: Int,
                     controllerPort: Int, ruleMode: Bool, forcedDomains: [String],
                     localHostAddresses: [String: [String]], relayRoute: HarborVPNGateResidentRoute? = nil,
                     resumeAtLogin: Bool, directDomains: [String]? = nil, directMode: Bool? = nil,
                     requestedAutomaticIDs: [String]? = nil) async throws -> HarborMihomoResidentSnapshot {
        let reply = try await call(.startMihomoResident(nodes: nodes, selectedID: selectedID,
            httpPort: httpPort, controllerPort: controllerPort, ruleMode: ruleMode,
            forcedDomains: forcedDomains, localHostAddresses: localHostAddresses, relayRoute: relayRoute,
            resumeAtLogin: resumeAtLogin, directDomains: directDomains, directMode: directMode,
            requestedAutomaticIDs: requestedAutomaticIDs), timeout: .seconds(20))
        guard let state = reply.snapshot?.mihomoResident, state.ready, state.selectedID == selectedID else {
            throw Failure.invalidReply
        }
        return state
    }

    func setMihomoLoginResume(_ enabled: Bool) async throws {
        _ = try await call(.setMihomoLoginResume(enabled), timeout: .seconds(5))
    }

    func selectMihomo(id: String, closeOld: Bool) async throws -> HarborProxyAgentReply {
        try await call(.selectMihomoResident(id: id, closeOld: closeOld), timeout: .seconds(15))
    }

    func selectMihomoCompatibility(node: HarborProxyNode, closeOld: Bool, relayRoute: HarborVPNGateResidentRoute? = nil) async throws -> HarborProxyAgentReply {
        try await call(.selectMihomoCompatibility(node: node, closeOld: closeOld, relayRoute: relayRoute), timeout: .seconds(25))
    }

    func updateMihomoRouting(policy: HarborMihomoResidentPolicy) async throws -> HarborMihomoResidentSnapshot {
        let reply = try await call(.updateMihomoRouting(policy: policy), timeout: .seconds(30))
        guard let state = reply.snapshot?.mihomoResident, state.ready, state.routingPolicy == policy else {
            throw Failure.invalidReply
        }
        return state
    }

    func updateMihomo(nodes: [HarborProxyNode], requestedAutomaticIDs: [String]? = nil) async throws -> HarborMihomoResidentSnapshot {
        let reply = try await call(.updateMihomoResident(nodes: nodes, requestedAutomaticIDs: requestedAutomaticIDs))
        guard let state = reply.snapshot?.mihomoResident, state.ready else { throw Failure.invalidReply }
        return state
    }

    func delayMihomo(id: String, timeoutMilliseconds: Int = 5000, endpointSignature: String? = nil,
                     target: URL) async throws -> Int {
        let reply = try await call(.delayMihomoResident(id: id, timeoutMilliseconds: timeoutMilliseconds,
                                                       endpointSignature: endpointSignature, target: target.absoluteString),
                                  timeout: .milliseconds(timeoutMilliseconds + 6000))
        guard let count = reply.count, count > 0 else { throw Failure.invalidReply }
        return count
    }

    func inspectMihomoRoutes() async throws -> [HarborProxyRouteObservation] {
        let reply = try await call(.inspectMihomoRoutes, timeout: .seconds(5))
        guard let routes = reply.routes else { throw Failure.invalidReply }
        return routes
    }

    func stopMihomo() async throws {
        let reply = try await call(.stopMihomoResident)
        guard let snapshot = reply.snapshot, snapshot.mihomoResident == nil else { throw Failure.invalidReply }
    }
}

/// App-side handle for an agent-owned fixed listener. All IPC is bounded and
/// asynchronous; packet forwarding never runs on the SwiftUI main actor.
@MainActor
final class HarborAgentGateway {
    let port: Int
    private let client = HarborProxyAgentClient.shared
    private(set) var isReady = false
    private(set) var routingBackendID: UUID?
    private(set) var lastVerifiedAt: Date?
    private(set) var verifiesCandidatesBeforeSwitch = false

    init(httpPort: Int) throws {
        port = try HarborProxyPortPolicy.validate(httpPort: httpPort)
    }

    func start() async throws {
        let reply = try await client.call(.openGateway(port: port))
        guard let snapshot = reply.snapshot else { throw HarborProxyAgentClient.Failure.invalidReply }
        refresh(snapshot)
        guard isReady else { throw HarborProxyAgentClient.Failure.disconnected }
    }

    func refresh(_ snapshot: HarborProxyAgentSnapshot) {
        let entry = snapshot.gateways.first(where: { $0.port == port })
        verifiesCandidatesBeforeSwitch = snapshot.verifiesCandidatesBeforeSwitch == true
        isReady = entry?.ready == true
        lastVerifiedAt = entry?.lastHealth
        routingBackendID = isReady ? entry?.routingBackendID : nil
    }

    @discardableResult
    func route(to route: HarborProxyAgentRoute, closeOldConnections: Bool = false,
               cancellation: HarborLatencyCancellation? = nil) async throws -> HarborProxyAgentSnapshot {
        let request = Task { try await client.call(.commit(port: port, route: route, closeOld: closeOldConnections)) }
        let observer = cancellation?.observe { request.cancel() }
        defer { if let observer { cancellation?.removeObserver(observer) } }
        do {
            let reply = try await withTaskCancellationHandler {
                try await request.value
            } onCancel: { request.cancel() }
            guard let snapshot = reply.snapshot,
                  snapshot.gateways.contains(where: {
                      $0.port == port && $0.ready && $0.route?.primaryID == route.primaryID
                          && $0.routingBackendID == route.primaryID
                  }) else { throw HarborProxyAgentClient.Failure.invalidReply }
            refresh(snapshot)
            return snapshot
        } catch {
            // Durable intent alone is not proof of a live route. Reconcile
            // both the journal and the actual forwarding target.
            if !Task.isCancelled, let snapshot = try? await client.inspect() {
                refresh(snapshot)
                if snapshot.gateways.contains(where: {
                    $0.port == port && $0.ready && $0.route?.primaryID == route.primaryID
                        && $0.routingBackendID == route.primaryID
                }) { return snapshot }
            }
            throw error
        }
    }

    func suspendRouting(closeExisting: Bool = false) async {
        if let snapshot = try? await client.call(.suspend(port: port, closeExisting: closeExisting)).snapshot {
            refresh(snapshot)
        } else if let snapshot = try? await client.inspect() {
            refresh(snapshot)
        } else {
            routingBackendID = nil
        }
    }

    func connectionCount(backendID: UUID) async -> Int? {
        try? await client.call(.connectionCount(port: port, backendID: backendID)).count
    }

    @discardableResult
    func closeConnections(backendID: UUID) async -> Bool {
        (try? await client.call(.closeConnections(port: port, backendID: backendID))) != nil
    }

    @discardableResult
    func stop() async -> Bool {
        do {
            let reply = try await client.call(.stopGateway(port: port))
            guard let snapshot = reply.snapshot else { return false }
            refresh(snapshot)
            return !snapshot.gateways.contains(where: { $0.port == port })
        } catch {
            if let snapshot = try? await client.inspect() {
                refresh(snapshot)
                return !snapshot.gateways.contains(where: { $0.port == port })
            }
            return false
        }
    }
}
