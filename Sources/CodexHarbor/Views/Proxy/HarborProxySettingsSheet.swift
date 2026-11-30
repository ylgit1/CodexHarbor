import AppKit
import CodexHarborCore
import SwiftUI

struct HarborProxySettingsSheet: View {
    @ObservedObject var proxy: HarborProxyManager
    @Environment(\.dismiss) private var dismiss
    @State private var section: Section = .connection
    @State private var port = ""
    @State private var forcedDomains = ""
    @State private var directDomains = ""
    @State private var portError: String?
    @State private var routingError: String?
    @State private var ordinaryTarget = ""
    @State private var probeTargetError: String?
    @State private var savingPort = false
    @State private var applyingRouting = false
    @State private var showRouteDiagnostics = false
    @State private var copiedAddress: String?

    private enum Section: String, CaseIterable, Identifiable {
        case connection = "连接"
        case routing = "分流"
        case tests = "订阅与测速"
        case background = "后台服务"
        case diagnostics = "连接诊断"
        case warp = "WARP 工具"

        var id: Self { self }

        var icon: String {
            switch self {
            case .connection: "network"
            case .routing: "point.topleft.down.to.point.bottomright.curvepath"
            case .tests: "speedometer"
            case .background: "power"
            case .diagnostics: "stethoscope"
            case .warp: "bolt.horizontal.circle"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("代理设置")
                    .font(.system(size: 24, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 19)
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        Text(section.rawValue)
                            .font(.system(size: 16, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        sectionContent
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(23)
                }
                .id(section)
                .scrollIndicators(.visible)
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .prominent))
                    .disabled(savingPort || applyingRouting)
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 13)
        }
        .frame(width: 742, height: 540)
        .background(HarborColors.cardBackground)
        .interactiveDismissDisabled(savingPort || applyingRouting)
        .sheet(isPresented: $showRouteDiagnostics) { HarborProxyRouteDiagnosticsSheet(proxy: proxy) }
        .onAppear {
            port = String(proxy.configuredHTTPPort)
            forcedDomains = proxy.forcedProxyDomains.joined(separator: "\n")
            directDomains = proxy.directProxyDomains.joined(separator: "\n")
            ordinaryTarget = proxy.ordinaryProbeTarget.absoluteString
            proxy.refreshLoginServiceStatus()
        }
    }

    private var sidebar: some View {
        VStack(spacing: 5) {
            ForEach(Section.allCases) { item in
                Button {
                    section = item
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: item.icon)
                            .frame(width: 17)
                            .foregroundStyle(section == item ? HarborColors.blue : .secondary)
                        Text(item.rawValue)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12, weight: section == item ? .semibold : .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 35)
                    .background(section == item ? HarborColors.blue.opacity(0.10) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(HarborInteractivePlainButtonStyle(tint: HarborColors.blue, cornerRadius: 8))
                .accessibilityAddTraits(section == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 156)
        .background(HarborColors.background)
    }

    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .connection: connectionSettings
        case .routing: routingSettings
        case .tests: probeSettings
        case .background: backgroundSettings
        case .diagnostics: connectionDiagnostics
        case .warp: warpTools
        }
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsGroup {
                settingRow("接管 macOS 系统代理", detail: "选中节点后，系统应用通过 Harbor 连接。") {
                    Toggle("接管 macOS 系统代理", isOn: Binding(
                        get: { proxy.autoManageSystemProxy },
                        set: { enabled in Task { await proxy.setSystemProxyPreference(enabled) } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .disabled(!proxy.canSetSystemProxyPreference || proxy.systemProxyChanging)
                }
                Divider()
                settingRow("节点切换方式", detail: proxy.switchMode == .immediate
                           ? "切换时关闭旧连接。"
                           : "新连接走新节点，旧连接继续完成。特殊隧道可能重连。") {
                    HarborProxyDropdown(
                        title: proxy.switchMode == .immediate ? "即时切换" : "平滑切换",
                        accessibilityTitle: "节点切换方式",
                        choices: [
                            .init(id: HarborProxySwitchMode.immediate, title: "即时切换", icon: "bolt"),
                            .init(id: HarborProxySwitchMode.smooth, title: "平滑切换", icon: "arrow.left.arrow.right")
                        ], selection: proxy.switchMode, onSelect: proxy.setSwitchMode
                    )
                    .fixedSize()
                    .disabled(!proxy.configurationLoaded)
                }
            }
            errorMessage(proxy.systemProxyChangeError)
            settingsGroup {
                settingRow("HTTP 监听端口", detail: "SOCKS5 使用相邻端口。停止代理后可更改。") {
                    TextField("18080", text: $port)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 76)
                        .accessibilityLabel("HTTP 监听端口")
                    Button("应用", action: savePort)
                        .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .secondary))
                        .disabled(savingPort || !proxy.configurationLoaded || proxy.busy || proxy.latencyTesting ||
                                  port == String(proxy.configuredHTTPPort))
                }
            }
            errorMessage(portError)
        }
    }

    private var routingSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup {
                settingRow("代理路由", detail: "强制代理域名在各模式下优先生效。") {
                    HarborProxyDropdown(title: proxy.routingMode.title, icon: "arrow.triangle.branch",
                        accessibilityTitle: "代理路由",
                        choices: HarborProxyRoutingMode.allCases.map { .init(id: $0, title: $0.title) },
                        selection: proxy.routingMode) { mode in
                            applyingRouting = true
                            routingError = nil
                            Task {
                                await proxy.setRoutingMode(mode)
                                if proxy.routingMode != mode { routingError = proxy.detail }
                                applyingRouting = false
                            }
                        }
                        .fixedSize()
                        .disabled(!proxy.configurationLoaded || proxy.busy || proxy.requiresRecovery || applyingRouting)
                }
            }
            Text("每行一个域名，自动包含子域名。强制代理优先于直连。")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 12) {
                domainEditor("强制代理域名", text: $forcedDomains)
                domainEditor("直连域名", text: $directDomains)
            }
            HStack {
                errorMessage(routingError)
                Spacer()
                Button("保存规则", action: saveRules)
                    .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .prominent))
                    .disabled(!proxy.configurationLoaded || proxy.busy || applyingRouting)
            }
        }
    }

    private var probeSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup {
                settingRow("每 24 小时自动更新订阅") {
                    Toggle("自动更新订阅", isOn: Binding(
                        get: { proxy.subscriptionAutoRefresh },
                        set: { proxy.setSubscriptionAutoRefresh($0) }
                    ))
                    .toggleStyle(.switch).labelsHidden()
                }
                Divider()
                settingRow("订阅更新后测速", detail: "仅测试新增或配置有变化的普通节点。") {
                    Toggle("订阅更新后测速", isOn: Binding(
                        get: { proxy.latencyAfterSubscriptionRefresh },
                        set: { proxy.setLatencyAfterSubscriptionRefresh($0) }
                    ))
                    .toggleStyle(.switch).labelsHidden()
                }
                Divider()
                settingRow("每 6 小时自动测速", detail: "每轮最多测试 40 个普通节点。") {
                    Toggle("定时测速", isOn: Binding(
                        get: { proxy.scheduledLatencyEnabled },
                        set: { proxy.setScheduledLatency($0) }
                    ))
                    .toggleStyle(.switch).labelsHidden()
                }
            }
            Text("测速限制").font(.system(size: 13, weight: .semibold))
            settingsGroup {
                settingRow("普通节点测速地址") {
                    TextField("HTTPS 地址", text: $ordinaryTarget)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 216)
                        .accessibilityLabel("普通节点 HTTPS 测速地址")
                    action("应用") {
                        do {
                            try proxy.setOrdinaryProbeTarget(ordinaryTarget)
                            ordinaryTarget = proxy.ordinaryProbeTarget.absoluteString
                            probeTargetError = nil
                        } catch { probeTargetError = error.localizedDescription }
                    }
                    .disabled(proxy.latencyTesting || ordinaryTarget == proxy.ordinaryProbeTarget.absoluteString)
                }
                Divider()
                limitRow("普通节点并发", field: \.ordinaryParallelism, range: 1...12)
                Divider()
                limitRow("普通节点超时", field: \.ordinaryTimeout, range: 1...20, unit: " 秒")
                Divider()
                limitRow("VPN Gate 并发", field: \.vpnGateParallelism, range: 1...4)
                Divider()
                limitRow("VPN Gate 手动测速连接超时", field: \.vpnGateTimeout, range: 30...32, unit: " 秒")
            }
            errorMessage(probeTargetError)
        }
        .disabled(!proxy.configurationLoaded)
    }

    private var backgroundSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsGroup {
                settingRow("代理后台服务", detail: proxy.loginServiceDescription) {
                    action(proxy.loginServiceEnabled ? "取消授权" : "授权") {
                        Task { await proxy.configureLoginService(!proxy.loginServiceEnabled) }
                    }
                    .disabled(!proxy.canChangeLoginService)
                    action("系统设置", run: proxy.openLoginItemSettings)
                }
                Divider()
                settingRow("登录时打开主界面") {
                    Toggle("登录时打开主界面", isOn: Binding(
                        get: { proxy.guiLoginEnabled },
                        set: { enabled in Task { await proxy.configureGUILogin(enabled) } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(proxy.loginServiceChanging)
                }
                Divider()
                settingRow("启动时恢复上次的普通节点", detail: "手动断开后，下次启动等待选点。") {
                    Toggle("启动时恢复上次节点", isOn: Binding(
                        get: { proxy.resumeNativeSelectionOnLaunch },
                        set: { proxy.setResumeNativeSelectionOnLaunch($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!proxy.configurationLoaded)
                }
            }
            settingsGroup {
                settingRow("Mihomo 内核", detail: "从安装包恢复内核和地区资源。") {
                    action(proxy.installingCore ? "正在修复…" : "修复内核") {
                        Task { await proxy.repairBundledMihomo() }
                    }
                    .disabled(!proxy.configurationLoaded || proxy.running || proxy.requiresRecovery || proxy.busy ||
                              proxy.latencyTesting || proxy.exitGeoUpdating || proxy.exitGeoCleaningUp)
                }
            }
            if !proxy.detail.isEmpty {
                Text(proxy.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var connectionDiagnostics: some View {
        let node = proxy.automaticSelected ? proxy.automaticMember : proxy.activeNode
        return VStack(alignment: .leading, spacing: 14) {
            settingsGroup {
                settingRow("当前连接", detail: node?.displayName ?? proxy.status) {
                    Text(proxy.connectedEngineName ?? "—")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let node {
                    let type = HarborProxyConnectionType.classify(node: node,
                        subscription: proxy.subscriptions.first { $0.id == node.subscriptionID },
                        evidence: proxy.networkEvidence(for: node))
                    Divider()
                    settingRow("连接类型", detail: type.title) { EmptyView() }.help(type.detail)
                    Divider()
                    settingRow("入口与出口 IP", detail: [
                        proxy.entranceLocation(for: node)?.ip ?? "待识别",
                        proxy.currentVerifiedExitIP ?? "待识别"
                    ].joined(separator: "  →  ")) {
                        if let checked = proxy.lastSuccessfulHealthCheckAt {
                            Text(checked, style: .time)
                                .font(.caption).foregroundStyle(.secondary)
                                .help("最近一次验证通过")
                        }
                    }
                    if let evidence = proxy.exitNetworkEvidence(for: node) {
                        Divider()
                        settingRow("出口类型", detail: exitType(of: evidence)) { EmptyView() }
                    }
                }
            }
            settingsGroup {
                addressRow("HTTP", port: proxy.localPort ?? proxy.configuredHTTPPort, scheme: "http")
                Divider()
                addressRow("SOCKS5", port: (proxy.localPort ?? proxy.configuredHTTPPort) + 1, scheme: "socks5")
            }
            HStack {
                action("分流诊断", icon: "point.topleft.down.to.point.bottomright.curvepath") {
                    showRouteDiagnostics = true
                }
                .disabled(!proxy.canInspectRouting)
                action("打开切换记录", icon: "doc.text") { _ = NSWorkspace.shared.open(proxy.switchLogURL) }
                    .disabled(!FileManager.default.fileExists(atPath: proxy.switchLogURL.path))
            }
        }
    }

    private var warpTools: some View {
        let canEdit = proxy.configurationLoaded && (!proxy.running || proxy.mihomoWaitingForNode)
            && !proxy.busy && !proxy.latencyTesting
        return VStack(alignment: .leading, spacing: 14) {
            settingsGroup {
                settingRow("WireGuard 配置", detail: proxy.hasImportedWARPProfile ? "已导入" : "尚未导入") {
                    action("导入配置", run: proxy.importWARPWireGuardProfile)
                        .disabled(!canEdit)
                }
                Divider()
                settingRow("WARP 延迟") {
                    action(proxy.latencyTesting ? "停止测速" : "开始测速") {
                        if proxy.latencyTesting { proxy.cancelLatencyTests() }
                        else { Task { await proxy.testRealLatency([HarborIndependentWARP.nodeID]) } }
                    }
                    .disabled(!proxy.mihomoInstalled || proxy.busy || proxy.latencyStopping)
                }
                Divider()
                settingRow("WARP 下载测速", detail: "通过隔离线路下载最多 4 MiB") {
                    action("开始测速") { Task { await proxy.testDownload(HarborIndependentWARP.nodeID) } }
                        .disabled(!canEdit || !proxy.mihomoInstalled)
                }
                if proxy.hasImportedWARPProfile {
                    Divider()
                    settingRow("WireGuard Endpoint") {
                        action("手动测试") { Task { await proxy.chooseWARPEndpointCandidates() } }
                            .disabled(!canEdit || !proxy.mihomoInstalled)
                    }
                }
            }
            if !proxy.warpEndpointResults.isEmpty {
                settingsGroup {
                    ForEach(proxy.warpEndpointResults) { result in
                        settingRow(result.endpoint, detail: result.milliseconds.map { "\($0) ms" } ?? result.failure ?? "未完成") {
                            action("使用") { proxy.applyWARPEndpoint(result.endpoint) }
                                .disabled(result.milliseconds == nil || !canEdit)
                        }
                    }
                }
            }
            settingsGroup {
                settingRow("MASQUE 凭据") {
                    if proxy.hasImportedWARPProfile {
                        action("改用 MASQUE", run: proxy.useLegacyWARPIdentity).disabled(!canEdit)
                    } else {
                        action("创建凭据") { Task { await proxy.createLegacyWARPCredentials() } }
                            .disabled(!canEdit)
                    }
                }
            }
            if !proxy.latencySummary.isEmpty {
                Text(proxy.latencySummary).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func exitType(of evidence: HarborProxyNetworkEvidence) -> String {
        let kind = switch evidence.kind {
        case .residential: "住宅网络"
        case .cellular: "移动网络"
        case .hosting: "机房网络"
        case .other: "其他网络"
        case .unknown: "待识别"
        }
        let confidence = switch evidence.confidence ?? .unknown {
        case .corroborated: "多源一致"
        case .conflicting: "证据冲突"
        case .singleSource: "单源"
        case .unknown: "待验证"
        }
        return "\(kind) · \(confidence)"
    }

    private func settingsGroup<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0, content: content)
            .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(HarborColors.cardBorder) }
    }

    private func settingRow<Control: View>(
        _ title: String, detail: String? = nil, @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                if let detail {
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: 45)
    }

    private func action(_ title: String, icon: String? = nil, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            if let icon { Label(title, systemImage: icon) }
            else { Text(title) }
        }
        .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .secondary))
    }

    private func limitRow(_ title: String, field: WritableKeyPath<HarborProxyProbeLimits, Int>,
                          range: ClosedRange<Int>, unit: String = "") -> some View {
        settingRow(title) {
            Text("\(proxy.probeLimits[keyPath: field])" + unit).monospacedDigit()
                .font(.callout)
            Stepper(title, value: Binding(
                get: { proxy.probeLimits[keyPath: field] },
                set: { proxy.setProbeLimit(field, value: $0) }
            ), in: range)
            .labelsHidden()
            .fixedSize()
        }
    }

    private func domainEditor(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 12, weight: .medium))
            TextEditor(text: text)
                .font(.system(size: 11.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(height: 122)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(HarborColors.cardBorder) }
                .accessibilityLabel(title)
        }
    }

    private func addressRow(_ label: String, port: Int, scheme: String) -> some View {
        let host = "127.0.0.1:\(port)"
        let url = "\(scheme)://\(host)"
        return settingRow(label, detail: host) {
            action(copiedAddress == url ? "已复制" : "复制", icon: copiedAddress == url ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
                copiedAddress = url
            }
            .accessibilityLabel("复制 \(label) 代理地址")
        }
    }

    @ViewBuilder private func errorMessage(_ error: String?) -> some View {
        if let error {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout).foregroundStyle(HarborColors.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func savePort() {
        guard let value = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            portError = "请输入 1024～65534 之间的数字端口"
            return
        }
        portError = nil
        savingPort = true
        Task {
            defer { savingPort = false }
            do {
                try await proxy.updateHTTPPort(value)
                port = String(proxy.configuredHTTPPort)
            } catch { portError = error.localizedDescription }
        }
    }

    private func saveRules() {
        let forced = forcedDomains.split(whereSeparator: \.isNewline).map(String.init)
        let direct = directDomains.split(whereSeparator: \.isNewline).map(String.init)
        routingError = nil
        applyingRouting = true
        Task {
            defer { applyingRouting = false }
            do {
                try await proxy.updateDomainRules(forced: forced, direct: direct)
                forcedDomains = proxy.forcedProxyDomains.joined(separator: "\n")
                directDomains = proxy.directProxyDomains.joined(separator: "\n")
            } catch { routingError = error.localizedDescription }
        }
    }
}
