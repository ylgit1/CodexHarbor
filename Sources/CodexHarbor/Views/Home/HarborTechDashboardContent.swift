import ChatGPTBridgeCore
import Combine
import CodexHarborCore
import SwiftUI

/// Connects the workbench's presentation to the existing service owners.
/// Nothing on the dashboard runs a probe or changes a connection implicitly.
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
    let onAnalytics: () -> Void
    let onLocalAccess: () -> Void

    @State private var summary: WorkbenchSummary?
    @State private var shortcuts: (favorites: [HarborProxyNode], recent: [HarborProxyNode]) = ([], [])
    @State private var requestedNode: String?
    @State private var checking = false
    @State private var feedback: String?

    private var profileID: UUID? {
        switch effectiveConnectionKind {
        case .account: model.selectedAccountProfileID
        case .harborKey, .apiKey: model.activeProfileID
        case nil: nil
        }
    }

    private var currentNodeID: String? {
        proxy.automaticSelected ? proxy.automaticMemberID : proxy.activeNodeID
    }

    private func updateShortcuts(_ catalog: [HarborProxyNode]) {
        shortcuts = WorkbenchNodes.groups(nodes: catalog, favorites: proxy.favoriteNodeIDs,
                                          recentIDs: proxy.recentNodeIDs, activeID: currentNodeID)
    }

    var body: some View {
        HarborGlassWorkbenchContent(
            snapshot: snapshot,
            onSelectProxy: onSelectProxy,
            onSwitchCodex: onSwitchCodex,
            onCheckMCP: checkMCP,
            onRefresh: refresh,
            onAnalytics: onAnalytics,
            onSelectNode: selectNode,
            feedback: feedback
        )
        .onReceive(proxy.$nodes) { updateShortcuts($0) }
        .onChange(of: currentNodeID) { _, _ in updateShortcuts(proxy.nodes) }
        .onChange(of: proxy.recentNodeIDs) { _, _ in updateShortcuts(proxy.nodes) }
        .onReceive(model.$activityEvents.combineLatest(model.$codexTokenUsageRecords)
            .debounce(for: .milliseconds(80), scheduler: RunLoop.main)) { _ in updateUsage() }
        .onChange(of: profileID) { _, _ in updateUsage() }
        .onChange(of: effectiveConnectionKind) { _, _ in updateUsage() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateUsage()
        }
        .task {
            // Advance buckets at the next local hour without polling the services.
            while !Task.isCancelled {
                let now = Date()
                guard let end = Calendar.current.dateInterval(of: .hour, for: now)?.end else { return }
                do { try await Task.sleep(for: .seconds(max(1, end.timeIntervalSince(now)))) } catch { return }
                updateUsage()
            }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            feedback = nil
        }
    }

    private var snapshot: HarborGlassWorkbenchSnapshot {
        let usage = summary ?? makeSummary()
        let node = proxy.automaticSelected ? proxy.automaticMember : proxy.activeNode
        let ready = proxy.running && proxy.proxyRouteReady && node != nil && !proxy.requiresRecovery
            && proxy.connectionPhase != .offline && proxy.switchingNodeID == nil
        let pending = proxy.switchingNodeID
        let bridgeReady = bridge.configuration.enabled && bridge.overallReady && !bridge.toolCatalogRefreshRequired
        let proxyWarning = proxy.requiresRecovery || proxy.connectionPhase == .offline ||
            proxy.lastSwitchFailure != nil || (proxy.running && !ready && pending == nil && !proxy.mihomoWaitingForNode)
        let proxyDetail: String
        if let id = pending {
            proxyDetail = "正在切换 · " + (proxy.nodes.first { $0.id == id }?.displayName ?? "所选节点")
        } else if proxyWarning {
            proxyDetail = proxy.lastSwitchFailure ?? proxy.status
        } else if let node, ready {
            proxyDetail = (proxy.systemManaged ? "系统代理" : "本地代理") + " · " + latencyText(for: node)
        } else if proxy.mihomoWaitingForNode {
            proxyDetail = "Mihomo 已就绪"
        } else {
            proxyDetail = proxy.running ? proxy.status : "未启用网络代理"
        }
        let proxyName = node?.displayName ?? (pending == nil ? "待选择节点" : "切换节点中")
        let bridgeDetail = !bridge.configuration.enabled ? "未启用 · 可按需配置" :
            bridge.toolCatalogRefreshRequired ? "工具目录待刷新" :
            bridgeReady ? "运行中 · \(bridge.configuration.allowedRoots.count) 个授权目录" : "接入尚未就绪"
        let latest = usage.latestRequest
        let status: String
        if model.requiresCodexReload {
            status = "连接已变更，等待重载 Codex"
        } else if let latest {
            status = "最近请求\(latest.succeeded ? "成功" : "未成功") · " + timestamp(latest.timestamp)
        } else {
            status = connected ? "当前连接暂无请求记录" : "尚未选择 Codex 连接"
        }

        return HarborGlassWorkbenchSnapshot(
            title: "个人工作台",
            connectionName: connected ? activeDisplayName : "",
            kind: effectiveConnectionKind == .account ? "ChatGPT 账户" : effectiveConnectionKind?.title ?? "Codex",
            status: status,
            success: model.requiresCodexReload ? nil : latest?.succeeded,
            expiry: accountExpiryText,
            hasConnections: !model.accountProfiles.isEmpty || !model.profiles.isEmpty,
            today: trend(usage.today),
            week: trend(usage.week),
            proxy: .init(name: proxyName, detail: proxyDetail,
                         action: proxyWarning ? "检查连接" : node == nil ? "选择节点" : "切换节点", warning: proxyWarning),
            chatGPT: .init(name: bridge.configuration.enabled ? bridge.configuration.transportMode.displayName : "未启用接入",
                           detail: bridgeDetail,
                           action: bridge.configuration.enabled ? (checking ? "检测中" : "检测 MCP") : "配置接入",
                           warning: bridge.configuration.enabled && !bridgeReady),
            checking: checking || bridge.isWorking || bridge.isDiagnosing,
            canSwitch: proxy.configurationLoaded && !proxy.requiresRecovery && proxy.connectionPhase != .stopping,
            favorites: shortcuts.favorites.map { nodeSnapshot($0, activeID: ready ? node?.id : nil, pending: pending) },
            recent: shortcuts.recent.map { nodeSnapshot($0, activeID: ready ? node?.id : nil, pending: pending) },
            changes: usage.changes.map { event in
                .init(id: event.id, title: event.kind.title,
                      detail: event.connectionKind.title + (event.succeeded ? " · 已完成" : " · 未成功"),
                      time: event.timestamp.formatted(date: .abbreviated, time: .shortened),
                      succeeded: event.succeeded)
            }
        )
    }

    private func makeSummary() -> WorkbenchSummary {
        WorkbenchSummary(events: model.activityEvents, records: model.codexTokenUsageRecords,
                         kind: effectiveConnectionKind, profileID: profileID)
    }

    private func updateUsage() {
        let next = makeSummary()
        if summary != next { summary = next }
    }

    private func trend(_ series: WorkbenchSummary.Series) -> HarborGlassWorkbenchSnapshot.Trend {
        let tokens: String
        if let total = series.tokens {
            if total >= 100_000_000 {
                tokens = (Double(total) / 100_000_000).formatted(.number.precision(.fractionLength(0...2))) + " 亿 Token"
            } else if total >= 10_000 {
                tokens = (Double(total) / 10_000).formatted(.number.precision(.fractionLength(0...1))) + " 万 Token"
            } else {
                tokens = total.formatted() + " Token"
            }
        } else {
            tokens = "暂无 Token 记录"
        }
        return .init(labels: series.labels, counts: series.counts, tokens: tokens)
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    private func lastMeasurement(_ node: HarborProxyNode) -> (text: String, time: String?) {
        guard let probe = proxy.probeResults[node.id], let date = probe.effectiveRealCheckedAt else {
            return ("尚未测速", nil)
        }
        guard proxy.measurementScope.accepts(probe, for: node) else { return ("当前线路未测", nil) }
        if let ms = probe.milliseconds { return ("上次 \(ms) ms", timestamp(date)) }
        return ("上次未通过", timestamp(date))
    }

    private func latencyText(for node: HarborProxyNode) -> String {
        let measurement = lastMeasurement(node)
        return [measurement.text, measurement.time].compactMap { $0 }.joined(separator: " · ")
    }

    private func nodeSnapshot(_ node: HarborProxyNode, activeID: String?, pending: String?) -> HarborGlassWorkbenchSnapshot.Node {
        let location = proxy.serverLocation(for: node) ?? HarborVPNGate.publisherLocation(for: node)
        let measurement = lastMeasurement(node)
        return .init(id: node.id, name: node.displayName, flag: location?.flag ?? "🌐",
                     kind: node.protocolName.uppercased(), latency: measurement.text,
                     latencyTime: measurement.time,
                     selected: node.id == activeID && !proxy.automaticSelected, pending: node.id == pending)
    }

    private func selectNode(_ id: String) {
        guard let node = proxy.nodes.first(where: { $0.id == id }), proxy.supportsCore(for: node) else {
            feedback = "所选节点不存在或当前内核不支持"
            return
        }
        guard proxy.configurationLoaded, !proxy.requiresRecovery else {
            feedback = "代理尚未就绪，请前往网络代理检查"
            return
        }
        feedback = nil
        requestedNode = id
        Task { @MainActor in
            // The first caller drains the whole queue, including subsequent clicks.
            await proxy.activate(id)
            guard proxy.switchingNodeID == nil, let target = requestedNode else { return }
            requestedNode = nil
            if let error = proxy.lastSwitchFailure { feedback = error }
            else if proxy.activeNodeID != target { feedback = proxy.detail }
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
        guard bridge.configuration.enabled else {
            onLocalAccess()
            return
        }
        guard !checking, !bridge.isDiagnosing, !bridge.isWorking else { return }
        checking = true
        Task { @MainActor in
            defer { checking = false }
            await bridge.runPipelineDiagnostics()
            feedback = bridge.diagnosticResults.first { $0.status == .failed || $0.status == .warning }?.message
                ?? (bridge.overallReady ? "MCP 链路检测通过" : "MCP 连接仍未就绪")
        }
    }
}
