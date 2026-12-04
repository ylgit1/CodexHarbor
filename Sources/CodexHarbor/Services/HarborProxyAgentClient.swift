import AppKit
import CodexHarborCore
import CryptoKit
import Darwin
import Foundation

/// The app owns its proxy helper and its private control channel.
@MainActor
final class HarborProxyAgentClient {
    static let shared = HarborProxyAgentClient()

    enum Failure: LocalizedError {
        case helperMissing, incompatibleHelper
        case disconnected, invalidReply, remote(String)
        var errorDescription: String? {
            switch self {
            case .helperMissing: "安装包缺少代理助手"
            case .incompatibleHelper: "安装包内的代理助手无法验证，请使用完整安装包"
            case .disconnected: "代理服务控制连接已断开"
            case .invalidReply: "代理服务返回无效响应"
            case .remote("AGENT_STARTING"): "Mihomo 正在初始化"
            case .remote("RUNTIME_ALREADY_OWNED"): "另一个 Harbor 代理进程正在使用本地内核，请稍后重试"
            case .remote("AGENT_FINISHING_QUIT"): "代理助手正在完成上次退出的清理"
            case .remote("LEGACY_RUNTIME_ACTIVE"): "上次留下的代理进程尚未清理"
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

    private var control: HarborProxySessionProcess?
    private var connectionID: UUID?
    private var connecting: Task<Void, any Error>?
    private var heartbeatTask: Task<Void, Never>?
    private var checkedLegacyService = false
    private var quitting = false
    private var pendingApplicationQuit: HarborProxyAgentTransport.PendingReply?

    private func connect() async throws -> HarborProxySessionProcess {
        if let control { return control }
        guard !quitting else { throw CancellationError() }
        if let connecting {
            try await connecting.value
        } else {
            let task = Task { try await self.openControl() }
            connecting = task
            defer { connecting = nil }
            try await task.value
        }
        guard let control else { throw Failure.disconnected }
        return control
    }

    private func openControl() async throws {
        let bundle = Bundle.main.bundleURL
        let helper = bundle.appendingPathComponent(HarborProxyLoginPolicy.helperPath)
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.helperMissing }
        do {
            try await Task.detached(priority: .utility) {
                try HarborAgentSigningRequirement.verifyPeer(at: helper, identifier: HarborProxyAgentConstants.label)
            }.value
        } catch {
            throw Failure.incompatibleHelper
        }
        try Task.checkCancellation()
        if !checkedLegacyService {
            try await HarborProxyLoginPolicy.retireOldService(
                appBundle: bundle, httpPort: HarborProxyManager.shared.configuredHTTPPort)
            checkedLegacyService = true
        }
        try Task.checkCancellation()
        let id = UUID()
        let session = try HarborProxySessionProcess(executable: helper, arguments: ["--application-session"]) {
            [weak self] in self?.invalidate(id)
        }
        connectionID = id
        control = session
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
    }

    private func invalidate(_ id: UUID) {
        guard connectionID == id else { return }
        connectionID = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        let old = control
        control = nil
        old?.close()
    }

    private func disconnect() {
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
        return try await sendSingle(request, timeout: timeout)
    }

    private func transferCatalog(_ bytes: Data, timeout: Duration) async throws -> HarborProxyAgentReply {
        guard bytes.count <= HarborProxyCatalogTransfer.totalLimit else {
            throw Failure.remote("CATALOG_TRANSFER_FAILED")
        }
        let id = UUID()
        let digest = Data(SHA256.hash(data: bytes))
        let session = try await connect()
        do {
            _ = try await call(.beginCatalogTransfer(id: id, length: bytes.count, digest: digest))
            for offset in stride(from: 0, to: bytes.count, by: HarborProxyCatalogTransfer.chunkLimit) {
                try Task.checkCancellation()
                let end = min(offset + HarborProxyCatalogTransfer.chunkLimit, bytes.count)
                _ = try await call(.appendCatalogTransfer(id: id, offset: offset, chunk: bytes.subdata(in: offset..<end)))
            }
            return try await call(.finishCatalogTransfer(id: id), timeout: timeout)
        } catch {
            // The transfer belongs to this helper. Cancelling it must leave the
            // active proxy and any other app requests on the channel running.
            if control === session,
               let abort = try? JSONEncoder().encode(HarborProxyAgentRequest(.abortCatalogTransfer(id: id))) {
                Task { _ = try? await session.send(abort, timeout: .seconds(2)) }
            }
            throw error
        }
    }

    private func sendSingle(_ request: Data, timeout: Duration) async throws -> HarborProxyAgentReply {
        let activeConnection = try await connect()
        try Task.checkCancellation()
        let activeConnectionID = connectionID
        let responseData: Data
        do {
            // Keep the continuation lifecycle separate from decoding. This
            // also avoids a Swift 6.3.3 Release optimizer ownership-check crash
            // when an optional snapshot is inspected in the same async SIL.
            responseData = try await activeConnection.send(request, timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch HarborProxyAgentTransport.Failure.timeout {
            throw HarborProxyAgentTransport.Failure.timeout
        } catch {
            if let activeConnectionID { invalidate(activeConnectionID) }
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

    func ensureMihomoAgent(requiringIdleStart: Bool = false) async throws -> HarborProxyAgentSnapshot {
        let state = try await inspect()
        guard state.supportsMihomoResident == true, state.supportsMihomoApplicationPolicy == true,
              !requiringIdleStart || (state.supportsMihomoIdleStart == true && state.supportsProbeTarget == true) else {
            throw Failure.incompatibleHelper
        }
        return state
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

    func beginApplicationQuit() {
        quitting = true
        connecting?.cancel()
        guard pendingApplicationQuit == nil, let control,
              let request = try? JSONEncoder().encode(HarborProxyAgentRequest(.finishApplicationQuit)) else { return }
        pendingApplicationQuit = control.begin(request)
    }

    func finishApplicationQuit() async throws {
        guard let pendingApplicationQuit else { return }
        defer {
            self.pendingApplicationQuit = nil
            disconnect()
        }
        _ = try Self.decodeReply(await pendingApplicationQuit.value(timeout: .seconds(18)))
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
