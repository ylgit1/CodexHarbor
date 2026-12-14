import AppKit
import ChatGPTBridgeCore
import SwiftUI

enum HarborSettingsSection: String, CaseIterable {
    case general = "通用"
    case localAccess = "ChatGPT 接入"
    case permissions = "权限"
    case about = "关于"
}

enum HarborStartupPage: String, CaseIterable {
    case workbench = "工作台"
    case lastUsed = "上次页面"
}

struct HarborSettingsView: View {
    @ObservedObject var bridge: ChatGPTBridgeViewModel
    @Binding var section: HarborSettingsSection
    @Binding var appearance: HarborAppearance
    @Binding var glass: Bool
    @Binding var glassMotion: Bool
    @Binding var startupPage: HarborStartupPage
    let onConfigure: (BridgeTransportMode) -> Void
    let onAddRoot: () -> Void
    let onRemoveRoot: (String) -> Void

    @ObservedObject private var environment = HarborRuntimeEnvironment.shared
    @ObservedObject private var login = HarborProxyManager.shared
    @State private var usageCardEnabled = HarborCodexUsageCard.isInstalled
    @State private var usageCardBusy = false
    @State private var usageCardMessage: String?
    @State private var usageCardError = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                Text("设置")
                    .font(.system(size: 26, weight: .bold))
                    .frame(height: 43, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                HarborSegmentControl(
                    options: HarborSettingsSection.allCases.map { ($0, $0.rawValue) },
                    selection: $section
                )
                .frame(width: 420)
                .accessibilityLabel("应用设置分类")

                switch section {
                case .general:
                    appearanceCard
                    startupCard
                    quotaCard
                case .localAccess:
                    bridgeLoginCard
                    HarborLocalAccessView(bridge: bridge, presentation: .configuration,
                                          onConfigure: onConfigure, onAddRoot: onAddRoot,
                                          onRemoveRoot: onRemoveRoot)
                case .permissions:
                    permissionsCard
                case .about:
                    applicationCard
                    environmentCard
                        .task { environment.refresh() }
                }
            }
            .frame(maxWidth: 1060, alignment: .topLeading)
            .padding(.horizontal, 26)
            .padding(.vertical, 23)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollIndicators(.automatic)
        .onAppear { login.refreshGUILoginStatus() }
    }

    private var appearanceCard: some View {
        panel("外观", icon: "moon") {
            settingRow("界面颜色") {
                HarborSegmentControl(options: HarborAppearance.allCases.map { ($0, $0.title) },
                                     selection: $appearance)
                    .frame(width: 220)
                    .accessibilityLabel("界面颜色")
            }
            rowDivider
            toggleRow("玻璃效果", detail: "显示背景透光和边缘高光。", isOn: $glass)
            rowDivider
            toggleRow("玻璃动效", detail: "在导航和分段按钮上启用滑动、放大与悬停高光。",
                      isOn: $glassMotion)
                .disabled(!glass)
        }
    }

    private var startupCard: some View {
        panel("启动", icon: "power") {
            toggleRow("登录时打开 Harbor", isOn: Binding(
                get: { login.guiLoginEnabled },
                set: { value in Task { await login.configureGUILogin(value) } }
            ))
            .disabled(login.guiLoginChanging)
            rowDivider
            settingRow("启动后打开") {
                HarborSegmentControl(options: HarborStartupPage.allCases.map { ($0, $0.rawValue) },
                                     selection: $startupPage)
                    .frame(width: 174)
                    .accessibilityLabel("启动后打开")
            }
        }
    }

    private var quotaCard: some View {
        panel("Codex", icon: "point.3.connected.trianglepath.dotted") {
            settingRow("套餐额度", detail: "ChatGPT 在前台时，在 MacBook 刘海旁显示额度。") {
                if usageCardBusy {
                    ProgressView().controlSize(.small)
                }
                Toggle("套餐额度", isOn: Binding(
                    get: { usageCardEnabled },
                    set: { changeUsageCard($0 ? .enable : .disable) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(usageCardBusy)
            }
            if let usageCardMessage {
                Text(usageCardMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(usageCardError ? HarborColors.red : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
        }
        .task {
            usageCardEnabled = HarborCodexUsageCard.isInstalled
            if HarborCodexUsageCard.requiresNotchMigration { changeUsageCard(.enable) }
        }
    }

    private func changeUsageCard(_ action: HarborCodexUsageCard.Action) {
        guard !usageCardBusy else { return }
        usageCardBusy = true
        usageCardMessage = nil
        Task {
            defer {
                usageCardEnabled = HarborCodexUsageCard.isInstalled
                UserDefaults.standard.set(usageCardEnabled, forKey: HarborCodexUsageCard.enabledKey)
                usageCardBusy = false
            }
            do {
                usageCardMessage = try await Task.detached(priority: .userInitiated) {
                    try HarborCodexUsageCard.perform(action)
                }.value
                usageCardError = false
            } catch {
                usageCardMessage = error.localizedDescription
                usageCardError = true
            }
        }
    }

    private var bridgeLoginCard: some View {
        panel("本地服务", icon: "display") {
            toggleRow("登录时启动 ChatGPT 接入", isOn: Binding(
                get: { bridge.configuration.launchAtLogin },
                set: { value in Task { await bridge.setLaunchAtLogin(value) } }
            ))
        }
    }

    private var permissionsCard: some View {
        panel("本机权限", icon: "checkmark.shield") {
            toggleRow("可信项目开发",
                      detail: "已信任的目录允许自动执行修改、构建和项目脚本。",
                      isOn: Binding(
                get: { bridge.trustedDevelopmentEnabled },
                set: { value in Task { await bridge.setTrustedDevelopment(value) } }
            ))
            rowDivider
            toggleRow("完全授权（高风险）",
                      detail: "允许 Shell、文件修改和 Git Push 直接执行。",
                      isOn: Binding(
                get: { bridge.unrestrictedDevelopmentAccessEnabled },
                set: { value in Task { await bridge.setUnrestrictedDevelopmentAccess(value) } }
            ))
            rowDivider
            HarborUIAutomationSettings()
        }
    }

    private var applicationCard: some View {
        panel("Codex Harbor", icon: "shippingbox") {
            settingRow("版本") {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    .foregroundStyle(.secondary)
            }
            rowDivider
            settingRow("GitHub") {
                Link("查看项目与开源许可", destination: URL(string: "https://github.com/ylgit1/CodexHarbor")!)
                    .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .secondary))
            }
        }
    }

    private var environmentCard: some View {
        panel("运行环境", icon: "cpu") {
            environmentRow("macOS 14 或更新", ready: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 14)
            rowDivider
            environmentRow("ChatGPT 桌面版", ready: environment.chatGPTDesktop)
            rowDivider
            environmentRow("OpenAI 本地管道", ready: environment.tunnelClient)
            rowDivider
            environmentRow("Cloudflared", ready: environment.cloudflared)
            rowDivider
            environmentRow("Git", ready: environment.git)
            HStack {
                if !environment.chatGPTDesktop {
                    Link("下载 ChatGPT 桌面版", destination: URL(string: "https://chatgpt.com/download/")!)
                        .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .secondary))
                }
                Spacer()
                Button("重新检测") { environment.refresh() }
                    .buttonStyle(HarborActionButtonStyle(tint: HarborColors.blue, prominence: .secondary))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 13)
        }
    }

    private func environmentRow(_ title: String, ready: Bool) -> some View {
        settingRow(title) {
            HarborStatusBadge(title: ready ? "已就绪" : "按需配置",
                              color: ready ? HarborColors.green : .secondary)
        }
    }

    private var rowDivider: some View {
        Divider().opacity(0.45).padding(.horizontal, 16)
    }

    private func panel<Content: View>(_ title: String, icon: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        HarborCard(padding: 0) {
            VStack(spacing: 0) {
                Label(title, systemImage: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 15)
                    .padding(.bottom, 7)
                    .accessibilityAddTraits(.isHeader)
                content()
            }
        }
    }

    private func toggleRow(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        settingRow(title, detail: detail) {
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
        }
    }

    private func settingRow<Control: View>(_ title: String, detail: String? = nil,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 50)
    }
}
