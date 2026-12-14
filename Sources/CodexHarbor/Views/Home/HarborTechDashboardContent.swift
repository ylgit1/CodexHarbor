import ChatGPTBridgeCore
import CodexHarborCore
import SwiftUI

struct HarborTechDashboardContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject var bridge: ChatGPTBridgeViewModel
    @ObservedObject var proxy: HarborProxyManager

    let effectiveConnectionKind: CodexConnectionKind?
    let activeDisplayName: String
    let connected: Bool
    let accountExpiryText: String?
    let onSwitchCodex: () -> Void
    let onSelectProxy: () -> Void

    @State private var subscriptionCount = 0
    @State private var candidateCount = 0
    @State private var requests = 0
    @State private var tokens = 0
    @State private var checking = false
    @State private var feedback: String?

    var body: some View {
        HarborGlassWorkbenchContent(
            snapshot: snapshot,
            onSelectProxy: onSelectProxy, onSwitchCodex: onSwitchCodex, onCheckMCP: checkMCP,
            onRefresh: refresh, feedback: feedback
        )
        .onReceive(proxy.$nodes) { nodes in updateCounts(nodes, subscriptions: proxy.subscriptions) }
        .onReceive(proxy.$subscriptions) { subscriptions in updateCounts(proxy.nodes, subscriptions: subscriptions) }
        .onReceive(model.$activityEvents.receive(on: RunLoop.main)) { _ in updateUsage() }
        .onReceive(model.$codexTokenUsageRecords.receive(on: RunLoop.main)) { _ in updateUsage() }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
            feedback = nil
        }
    }

    private var snapshot: HarborGlassWorkbenchSnapshot {
        let node = proxy.automaticSelected ? proxy.automaticMember : proxy.activeNode
        let ready = proxy.running && proxy.proxyRouteReady && node != nil && !proxy.requiresRecovery
            && proxy.connectionPhase != .offline && proxy.switchingNodeID == nil
        let lastProbe = node.flatMap { proxy.probeResults[$0.id] }
        let location = node.flatMap { proxy.serverLocation(for: $0) ?? HarborVPNGate.publisherLocation(for: $0) }
        let detail = node.map {
            [location?.displayRegion, $0.protocolName.uppercased(), proxy.systemManaged ? "系统代理" : "本地代理"]
                .compactMap { $0 }.joined(separator: " · ")
        } ?? (proxy.mihomoWaitingForNode ? "Mihomo 已就绪" : proxy.status)
        let bridgeReady = bridge.configuration.enabled && bridge.overallReady && !bridge.toolCatalogRefreshRequired
        return HarborGlassWorkbenchSnapshot(
            proxyName: node?.displayName ?? "待选择节点",
            proxyDetail: detail,
            proxyStatus: proxyStatus(ready: ready),
            proxyReady: ready,
            proxyLatency: node.flatMap { node in
                guard let lastProbe, proxy.isUsable(lastProbe, for: node) else { return nil }
                return lastProbe.milliseconds
            },
            kernel: proxy.connectedEngineName ?? "Mihomo",
            routing: proxy.routingMode.title,
            subscriptionCount: subscriptionCount,
            candidateCount: candidateCount,
            codex: .init(name: activeDisplayName, detail: codexDetail,
                         status: connected ? "使用中" : "待连接", ready: connected),
            chatGPT: .init(name: bridge.configuration.transportMode.displayName,
                           detail: "\(bridge.configuration.allowedRoots.count) 个目录已授权",
                           status: bridge.toolCatalogRefreshRequired ? "待刷新" : bridgeReady ? "运行中" :
                            bridge.configuration.enabled ? "待连接" : "已停止", ready: bridgeReady),
            requests: requests.formatted(),
            tokens: compactTokens,
            activity: model.logs.last
        )
    }

    private func proxyStatus(ready: Bool) -> String {
        if proxy.requiresRecovery { return "等待恢复" }
        if proxy.switchingNodeID != nil { return "正在切换" }
        if proxy.connectionPhase == .offline { return "网络离线" }
        if proxy.mihomoWaitingForNode { return "待连接" }
        if proxy.running && proxy.checkingConnectivity { return "正在检测" }
        if ready { return "已连接" }
        if proxy.running && !proxy.proxyRouteReady { return "待确认" }
        return "待连接"
    }

    private var codexDetail: String {
        if let accountExpiryText, effectiveConnectionKind == .account { return accountExpiryText }
        switch effectiveConnectionKind {
        case .account: return "ChatGPT 账户"
        case .harborKey: return "托管密钥"
        case .apiKey: return "自定义 API"
        case nil: return "选择 Codex 连接"
        }
    }

    private var compactTokens: String {
        if tokens >= 1_000_000 {
            return (Double(tokens) / 1_000_000).formatted(.number.precision(.fractionLength(0...2))) + "M"
        }
        if tokens >= 1_000 {
            return (Double(tokens) / 1_000).formatted(.number.precision(.fractionLength(0...1))) + "K"
        }
        return tokens.formatted()
    }

    private func updateCounts(_ nodes: [HarborProxyNode], subscriptions: [HarborProxySubscription]) {
        let subscriptionIDs = Set(subscriptions.map(\.id))
        let gateIDs = Set(subscriptions.filter { HarborProxyCommunitySource.matching($0.url) == .vpnGate }.map(\.id))
        let ordinary = nodes.filter { subscriptionIDs.contains($0.subscriptionID) && !gateIDs.contains($0.subscriptionID) }
        let volunteers = nodes.filter { gateIDs.contains($0.subscriptionID) }
        subscriptionCount = HarborProxyNodeDeduplication.onePerAddress(ordinary).count
        candidateCount = HarborProxyNodeDeduplication.onePerAddress(volunteers).count
    }

    private func updateUsage() {
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: now)) ?? now
        requests = model.activityEvents.count { $0.kind == .codexRequest && $0.timestamp >= start && $0.timestamp <= now }
        tokens = CodexConnectionKind.allCases.reduce(0) { total, kind in
            total + model.codexTokenSummary(for: kind, profileID: nil, since: start, until: now).totalTokens
        }
    }

    private func refresh() {
        guard !checking, !bridge.isWorking, !bridge.isDiagnosing, !model.isCheckingConnectionHealth else { return }
        checking = true
        Task { @MainActor in
            defer { checking = false }
            await bridge.refresh()
            await model.refreshConnectionHealth(logResult: false)
            feedback = "已刷新 Codex 与 ChatGPT 接入状态"
        }
    }

    private func checkMCP() {
        guard !checking, !bridge.isDiagnosing, !bridge.isWorking else { return }
        guard bridge.configuration.enabled else {
            feedback = "尚未启用 ChatGPT 接入，请先配置"
            return
        }
        checking = true
        Task { @MainActor in
            defer { checking = false }
            await bridge.runPipelineDiagnostics()
            feedback = bridge.diagnosticResults.first { $0.status == .failed || $0.status == .warning }?.message
                ?? (bridge.overallReady ? "MCP 链路检测通过" : "MCP 连接仍未就绪")
        }
    }
}
