import SwiftUI

struct HarborGlassWorkbenchSnapshot {
    struct Service {
        let name: String
        let detail: String
        let status: String
        let ready: Bool
    }

    let proxyName: String
    let proxyDetail: String
    let proxyStatus: String
    let proxyReady: Bool
    let proxyLatency: Int?
    let kernel: String
    let routing: String
    let subscriptionCount: Int
    let candidateCount: Int
    let codex: Service
    let chatGPT: Service
    let requests: String
    let tokens: String
    let activity: HarborLogEntry?
}

struct HarborGlassWorkbenchContent: View {
    let snapshot: HarborGlassWorkbenchSnapshot
    let onSelectProxy: () -> Void
    let onSwitchCodex: () -> Void
    let onCheckMCP: () -> Void
    let onRefresh: () -> Void
    var feedback: String? = nil

    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var palette: HarborGlassPalette { .init(scheme: scheme) }

    var body: some View {
        GeometryReader { viewport in
            let contentWidth = max(0, min(viewport.size.width, 1050) - 56)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    HStack(spacing: 13) {
                        proxyOverview
                            .frame(width: max(0, (contentWidth - 13) * 1.55 / 2.55))
                        services.frame(maxWidth: .infinity)
                    }
                    overviewMetrics
                    lastActivity
                    if let feedback {
                        Label(feedback, systemImage: "info.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.muted)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 12)
                .frame(maxWidth: 1050, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .scrollIndicators(.automatic)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("工作台")
                .font(.system(size: 33, weight: .bold))
                .tracking(-1.45)
                .accessibilityAddTraits(.isHeader)
            Text("当前连接与本地服务")
                .font(.system(size: 13))
                .foregroundStyle(palette.muted)
        }
        .frame(height: 63, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { Button("刷新状态", action: onRefresh) }
    }

    private var proxyOverview: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 9) {
                tile("globe.asia.australia", color: palette.accent, size: 35)
                VStack(alignment: .leading, spacing: 3) {
                    Text("网络代理").font(.system(size: 13, weight: .semibold))
                    Text("\(snapshot.kernel) · \(snapshot.routing)模式")
                        .font(.system(size: 11)).foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 3)
                badge(snapshot.proxyStatus, ready: snapshot.proxyReady)
            }
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(snapshot.proxyName)
                        .font(.system(size: 41, weight: .bold))
                        .tracking(-1.55)
                        .lineLimit(1)
                        .minimumScaleFactor(0.52)
                    Text(snapshot.proxyDetail)
                        .font(.system(size: 12)).foregroundStyle(palette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let latency = snapshot.proxyLatency {
                    VStack(alignment: .trailing, spacing: 4) {
                        (Text(latency, format: .number.grouping(.never))
                            .font(.system(size: 28, weight: .bold, design: .monospaced)).tracking(-1.7)
                         + Text(" ms").font(.system(size: 11, weight: .semibold)))
                            .foregroundStyle(palette.green)
                        Text("节点延迟").font(.system(size: 11)).foregroundStyle(palette.muted)
                    }
                    .padding(.vertical, 8).padding(.horizontal, 12)
                    .harborGlassSurface(radius: 13, tint: palette.tint, raised: false)
                }
            }
            Spacer(minLength: 0)
            VStack(spacing: 10) {
                Rectangle().fill(palette.hairline).frame(height: 1)
                HStack(spacing: 8) {
                    Text("\(snapshot.subscriptionCount) 个订阅节点")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.muted)
                    Spacer(minLength: 0)
                    Button(action: onSelectProxy) {
                        HarborCapsuleLabel(title: snapshot.proxyReady ? "切换节点" : "选择节点",
                                           leading: .symbol("arrow.right"), size: .navigation, emphasized: true)
                            .foregroundStyle(scheme == .dark ? palette.solid : .white)
                            .harborGlassSurface(radius: 99, tint: palette.accent, fallback: palette.accent)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(WorkbenchButtonStyle())
                }
            }
        }
        .padding(.horizontal, 19).padding(.top, 17).padding(.bottom, 15)
        .frame(height: 225)
        .background {
            if glass, let image = HarborGlassArtwork.backdrop {
                GeometryReader { geometry in
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .trailing)
                        .clipped()
                        .overlay {
                            LinearGradient(colors: palette.dark
                                ? [Color(harborRGB: 0x202a47).opacity(0.98), Color(harborRGB: 0x29375c).opacity(0.64)]
                                : [Color(harborRGB: 0xf5f7ff).opacity(0.96), Color(harborRGB: 0xedf4ff).opacity(0.35)],
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(palette.rim) }
                .shadow(color: palette.shadow, radius: 12, x: 0, y: 6)
                .accessibilityHidden(true)
            } else {
                HarborGlassSurface(radius: 22)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("当前代理连接")
    }

    private var services: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("连接与服务")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            serviceRow("Codex 连接", snapshot.codex, icon: "point.3.connected.trianglepath.dotted",
                       color: purple, actionTitle: "切换连接", action: onSwitchCodex)
            serviceRow("ChatGPT 接入", snapshot.chatGPT, icon: "desktopcomputer", color: palette.green,
                       actionTitle: "检测 MCP", action: onCheckMCP)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.top, 16).padding(.bottom, 14)
        .frame(height: 225)
        .harborGlassSurface(radius: 22)
    }

    private func serviceRow(_ title: String, _ service: HarborGlassWorkbenchSnapshot.Service, icon: String,
                            color: Color, actionTitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                tile(icon, color: color, size: 35)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(palette.muted)
                    Text(service.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(service.detail).font(.system(size: 11)).foregroundStyle(palette.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 5) {
                    badge(service.status, ready: service.ready)
                    Text(actionTitle).font(.system(size: 10, weight: .medium)).foregroundStyle(palette.accent)
                }
            }
            .padding(9)
            .frame(height: 76)
            .harborGlassSurface(radius: 14, tint: palette.tint, raised: false)
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(WorkbenchButtonStyle())
    }

    private var overviewMetrics: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("运行概览").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            HStack(spacing: 0) {
                overviewMetric("近 7 日请求", icon: "chart.xyaxis.line", color: palette.accent, value: snapshot.requests)
                Divider().frame(height: 32)
                overviewMetric("近 7 日 Token", icon: "square.stack.3d.up", color: purple, value: snapshot.tokens)
                Divider().frame(height: 32)
                overviewMetric("VPN Gate 候选", icon: "waveform.path",
                               color: Color(harborRGB: palette.dark ? 0xf6d5a5 : 0x83570f),
                               value: snapshot.candidateCount.formatted())
            }
            .frame(minHeight: 84)
            .harborGlassSurface(radius: 17)
        }
    }

    private func overviewMetric(_ title: String, icon: String, color: Color, value: String) -> some View {
        HStack(spacing: 9) {
            tile(icon, color: color, size: 35)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(palette.muted)
                Text(value).font(.system(size: 19, weight: .semibold)).monospacedDigit().lineLimit(1)
            }
        }
        .padding(.horizontal, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var lastActivity: some View {
        HStack(spacing: 9) {
            tile("clock.arrow.circlepath", color: palette.muted, size: 35)
            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.activity?.message ?? "暂无活动")
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                if let activity = snapshot.activity {
                    Text(activityLabel(activity.level))
                        .font(.system(size: 11)).foregroundStyle(palette.muted)
                }
            }
            Spacer(minLength: 0)
            if let activity = snapshot.activity {
                Text(activity.timeText).font(.system(size: 11, design: .monospaced)).foregroundStyle(palette.muted)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .harborGlassSurface(radius: 17)
    }

    private func tile(_ icon: String, color: Color, size: CGFloat) -> some View {
        Image(systemName: icon)
            .font(.system(size: size * 0.52, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(palette.dark ? 0.19 : 0.10), in: RoundedRectangle(cornerRadius: size * 0.31))
            .accessibilityHidden(true)
    }

    private func badge(_ title: String, ready: Bool) -> some View {
        HarborCapsuleTag(title: title, leading: .dot(ready ? palette.green : palette.muted),
                        color: ready ? palette.green : palette.muted,
                        fill: ready ? palette.greenFill : palette.tint)
    }

    private var purple: Color { Color(harborRGB: palette.dark ? 0xd6c5ff : 0x6543b9) }

    private func activityLabel(_ level: HarborLogEntry.Level) -> String {
        switch level {
        case .info: "活动记录"
        case .success: "操作完成"
        case .error: "需要检查"
        }
    }
}

private struct WorkbenchButtonStyle: ButtonStyle {
    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.harborGlassMotionEnabled) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(glass && motion && !reduceMotion && configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.87 : 1)
            .animation(glass && motion && !reduceMotion ? .easeOut(duration: 0.17) : nil, value: configuration.isPressed)
    }
}
