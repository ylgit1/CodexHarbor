import Charts
import SwiftUI

struct HarborGlassWorkbenchSnapshot {
    struct Service {
        let name: String
        let detail: String
        let action: String
        let warning: Bool
    }

    struct Node: Identifiable {
        let id: String
        let name: String
        let flag: String
        let kind: String
        let latency: String
        let latencyTime: String?
        let selected: Bool
        let pending: Bool
    }

    struct Change: Identifiable {
        let id: UUID
        let title: String
        let detail: String
        let time: String
        let succeeded: Bool
    }

    struct Trend: Equatable {
        let labels: [String]
        let counts: [Int]
        let tokens: String
    }

    let title: String
    let connectionName: String
    let kind: String
    let status: String
    let success: Bool?
    let expiry: String?
    let hasConnections: Bool
    let today: Trend
    let week: Trend
    let proxy: Service
    let chatGPT: Service
    let checking: Bool
    let canSwitch: Bool
    let favorites: [Node]
    let recent: [Node]
    let changes: [Change]
}

struct HarborGlassWorkbenchContent: View {
    let snapshot: HarborGlassWorkbenchSnapshot
    let onSelectProxy: () -> Void
    let onSwitchCodex: () -> Void
    let onCheckMCP: () -> Void
    let onRefresh: () -> Void
    let onAnalytics: () -> Void
    let onSelectNode: (String) -> Void
    var feedback: String? = nil

    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.colorScheme) private var scheme
    @State private var showToday = false
    @State private var showRecent: Bool?

    private var p: HarborGlassPalette { .init(scheme: scheme) }
    private var amber: Color { Color(harborRGB: p.dark ? 0xffbd7a : 0x9b4a07) }
    private var recent: Bool { showRecent ?? snapshot.favorites.isEmpty }
    private var trend: HarborGlassWorkbenchSnapshot.Trend { showToday ? snapshot.today : snapshot.week }

    var body: some View {
        GeometryReader { view in
            let compact = view.size.height < 632
            let extra = max(0, min(160, view.size.height - 676))
            let edge: CGFloat = view.size.width < 900 ? 20 : 32
            let gap: CGFloat = compact ? 14 : 20 + extra * 0.04
            let upper: CGFloat = compact ? 251 : 289 + extra * 0.4
            ScrollView {
                VStack(alignment: .leading, spacing: gap) {
                    heading
                        .frame(height: compact ? 62 : 76 + extra * 0.13)
                    HStack(spacing: 0) {
                        activityGraph
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, compact ? 20 : 25)
                            .padding(.vertical, compact ? 18 : 22)
                        Rectangle().fill(p.hairline).frame(width: 1).padding(.vertical, 23)
                        services
                            .frame(width: max(278, min(402, (min(view.size.width, 1190) - 2 * edge) * 0.35)))
                    }
                    .frame(height: upper)
                    .background {
                        ZStack {
                            HarborGlassSurface(radius: 23, tint: p.panel)
                            if glass, let artwork = HarborGlassArtwork.backdrop {
                                GeometryReader { rect in
                                    Image(nsImage: artwork).resizable().scaledToFill()
                                        .frame(width: rect.size.width, height: rect.size.height, alignment: .trailing)
                                        .clipped()
                                        .opacity(0.28)
                                        .mask(
                                            LinearGradient(
                                                colors: [.clear, .black], startPoint: .leading, endPoint: .trailing))
                                }
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 23).strokeBorder(p.rim))
                            .shadow(color: p.shadow.opacity(0.7), radius: 14, y: 7)
                    }
                    if snapshot.favorites.isEmpty && snapshot.recent.isEmpty {
                        if !snapshot.changes.isEmpty { changes }
                    } else {
                        quickNodes(compact: compact)
                    }
                }
                .padding(.bottom, 12).padding(.horizontal, edge).padding(.top, compact ? 14 : 24 + extra * 0.10)
                .frame(maxWidth: 1190)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .overlay(alignment: .bottom) {
            if let feedback {
                Text(feedback).font(.system(size: 13, weight: .medium))
                    .lineLimit(3).padding(.vertical, 10).padding(.horizontal, 18)
                    .harborGlassSurface(radius: 16, tint: p.menu).padding(16).allowsHitTesting(false)
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 16) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 27, weight: .medium)).foregroundStyle(p.accent)
                .frame(width: 56, height: 56).harborGlassSurface(radius: 19, tint: p.panel)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Text(snapshot.title).font(.system(size: 28, weight: .bold))
                        .lineLimit(1).minimumScaleFactor(0.8).help(snapshot.title)
                        .accessibilityAddTraits(.isHeader)
                    Text(snapshot.kind).font(.system(size: 12, weight: .medium)).foregroundStyle(p.muted)
                        .padding(.horizontal, 9).padding(.vertical, 4).background(p.panel, in: Capsule())
                        .fixedSize().help(snapshot.expiry ?? snapshot.kind)
                }
                HStack(spacing: 6) {
                    Image(
                        systemName: snapshot.success == nil
                            ? "info.circle"
                            : snapshot.success == true ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(snapshot.success == nil ? p.muted : snapshot.success == true ? p.green : amber)
                    Text(snapshot.status).lineLimit(1).foregroundStyle(snapshot.success == false ? amber : p.muted)
                    if snapshot.hasConnections && !snapshot.connectionName.isEmpty {
                        Text("· " + snapshot.connectionName).lineLimit(1).foregroundStyle(p.muted)
                            .help(snapshot.connectionName)
                    }
                }.font(.system(size: 13, weight: .medium))
            }
            Spacer(minLength: 4)
            Button(action: onSwitchCodex) {
                HarborCapsuleLabel(
                    title: snapshot.hasConnections ? "切换连接" : "添加连接",
                    leading: .symbol(snapshot.hasConnections ? "arrow.left.arrow.right" : "plus"),
                    size: .navigation, emphasized: true
                )
                .padding(.horizontal, 6).foregroundStyle(.white)
                .harborGlassSurface(radius: 99, tint: p.accent, fallback: p.accent)
                .contentShape(Capsule())
            }.buttonStyle(.plain).fixedSize()
        }
        .contextMenu { Button("刷新状态", action: onRefresh) }
    }

    private var activityGraph: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("请求趋势").font(.system(size: 17, weight: .semibold))
                Text("全部连接").font(.system(size: 12)).foregroundStyle(p.muted)
                Spacer()
                HarborLiquidSelection(
                    values: [true, false], selection: showToday, spacing: 1, inset: 3,
                    radius: 99, onSelect: { showToday = $0 }
                ) { today, selected in
                    Text(today ? "今天" : "近 7 天").font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? p.text : p.muted).frame(width: 61, height: 26)
                }.fixedSize()
            }
            Button(action: onAnalytics) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(trend.counts.reduce(0, +), format: .number)
                        .font(.system(size: 35, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("次请求").font(.system(size: 13, weight: .medium)).foregroundStyle(p.muted)
                    Text("·").foregroundStyle(p.muted).padding(.horizontal, 4)
                    Text(trend.tokens).font(.system(size: 14, weight: .medium)).foregroundStyle(p.muted)
                }
                .lineLimit(1).minimumScaleFactor(0.8).contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看使用统计")
            WorkbenchPlot(trend: trend, hourly: showToday).equatable()
                .frame(maxHeight: .infinity).padding(.top, 5)
        }
    }

    private var services: some View {
        VStack(spacing: 0) {
            service(icon: "globe.asia.australia", title: "网络代理", info: snapshot.proxy, action: onSelectProxy)
            Rectangle().fill(p.hairline).frame(height: 1)
            service(icon: "display", title: "ChatGPT 接入", info: snapshot.chatGPT, action: onCheckMCP)
                .disabled(snapshot.checking)
        }.padding(.horizontal, 24).padding(.vertical, 4)
    }

    private func service(
        icon: String, title: String, info: HarborGlassWorkbenchSnapshot.Service,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: icon).font(.system(size: 15, weight: .medium))
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    HStack(spacing: 4) {
                        Text(info.action)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                    }.foregroundStyle(p.accent).font(.system(size: 12.5, weight: .semibold))
                }.foregroundStyle(p.muted)
                Text(info.name).font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(p.text).lineLimit(1).minimumScaleFactor(0.8)
                HStack(spacing: 6) {
                    if info.warning { Image(systemName: "exclamationmark.triangle.fill") }
                    Text(info.detail).lineLimit(2).minimumScaleFactor(0.9)
                }.foregroundStyle(info.warning ? amber : p.muted)
                    .font(.system(size: 12.5, weight: info.warning ? .medium : .regular))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("\(info.name) · \(info.detail)")
    }

    private func quickNodes(compact: Bool) -> some View {
        let nodes = recent ? snapshot.recent : snapshot.favorites
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("常用节点").font(.system(size: 17, weight: .semibold))
                Spacer()
                HarborLiquidSelection(
                    values: [false, true], selection: recent,
                    spacing: 2, inset: 3, radius: 99, onSelect: { showRecent = $0 }
                ) { value, selected in
                    Text(value ? "最近使用" : "我的收藏")
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? p.text : p.muted).frame(width: 80, height: 28)
                }.fixedSize()
            }.frame(height: 34)
            if nodes.isEmpty {
                Button(action: onSelectProxy) {
                    Label(recent ? "前往网络代理选择节点" : "前往网络代理收藏节点", systemImage: recent ? "network" : "star")
                        .frame(maxWidth: .infinity).frame(height: compact ? 112 : 135)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(p.accent)
            } else {
                HStack(spacing: 12) {
                    ForEach(nodes) { node in
                        Button {
                            guard snapshot.canSwitch, !node.pending, !node.selected else { return }
                            onSelectNode(node.id)
                        } label: {
                            jump(node, compact: compact)
                        }
                        .buttonStyle(WorkbenchNodeButtonStyle())
                        .disabled(!snapshot.canSwitch || node.pending || node.selected)
                        .accessibilityAddTraits(node.selected ? .isSelected : [])
                        .help([node.name, node.latency, node.latencyTime].compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, compact ? 16 : 22)
        .harborGlassSurface(radius: 22, tint: p.panel)
    }

    private func jump(_ node: HarborGlassWorkbenchSnapshot.Node, compact: Bool) -> some View {
        let selected = node.selected
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: compact ? 5 : 8) {
                Text(node.flag).font(.system(size: compact ? 18 : 21))
                Text(node.name).font(.system(size: compact ? 14 : 16, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).allowsTightening(true).minimumScaleFactor(0.76)
                    .foregroundStyle(selected ? p.accent : p.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: selected ? "checkmark.circle.fill" : node.pending ? "hourglass" : "arrow.up.right")
                    .font(.system(size: selected ? 16 : 13, weight: .semibold))
                    .foregroundStyle(selected ? p.accent : p.muted.opacity(0.8))
            }.frame(height: 29)
            Text(node.kind).font(.system(size: 12, weight: .medium)).foregroundStyle(p.muted).padding(.top, 4)
            Spacer(minLength: 1)
            HStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(p.muted)
                Text(node.latency).font(.system(size: 12, weight: .medium))
                    .monospacedDigit().foregroundStyle(p.muted)
                Spacer(minLength: 1)
                if selected || node.pending {
                    Text(node.pending ? "切换中" : "使用中")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(p.accent)
                }
            }.frame(height: 19).lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.horizontal, compact ? 12 : 17).padding(.vertical, 15)
        .frame(maxWidth: .infinity).frame(height: compact ? 112 : 135)
        .harborGlassSurface(radius: 17, tint: selected ? p.selected.opacity(0.86) : p.panel.opacity(0.8), raised: false)
        .overlay {
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .strokeBorder(selected ? p.accent.opacity(0.54) : p.rim.opacity(0.45), lineWidth: selected ? 1.25 : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 17))
    }

    private var changes: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近连接变更").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("查看统计", action: onAnalytics).buttonStyle(.plain).foregroundStyle(p.accent)
            }.frame(height: 56)
            ForEach(snapshot.changes) { change in
                Rectangle().fill(p.hairline).frame(height: 1)
                HStack(spacing: 12) {
                    Image(systemName: change.succeeded ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(change.succeeded ? p.green : amber)
                    Text(change.title).font(.system(size: 14, weight: .semibold)).frame(width: 114, alignment: .leading)
                    Text(change.detail).lineLimit(1)
                    Spacer()
                    Text(change.time).font(.system(size: 12)).monospacedDigit().foregroundStyle(p.muted)
                }.frame(height: 49)
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 5)
        .harborGlassSurface(radius: 22, tint: p.panel)
    }
}

/// The current node is read-only, not unavailable. Keep its blue selected
/// surface and status legible instead of applying the default disabled fade.
private struct WorkbenchNodeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.88 : 1)
    }
}

/// Keep Swift Charts independent of frequent proxy state changes.
private struct WorkbenchPlot: View, Equatable {
    let trend: HarborGlassWorkbenchSnapshot.Trend
    let hourly: Bool
    @Environment(\.colorScheme) private var scheme
    private var p: HarborGlassPalette { .init(scheme: scheme) }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.trend == rhs.trend && lhs.hourly == rhs.hourly
    }

    var body: some View {
        let peak = max(1, trend.counts.max() ?? 0)
        let magnitude = max(1, Int(pow(10.0, floor(log10(Double(peak) / 3)))))
        let step = ([1, 2, 5, 10].first { $0 * magnitude * 4 >= peak } ?? 10) * magnitude
        let ceiling = max(3, (peak + step - 1) / step) * step
        if trend.counts.allSatisfy({ $0 == 0 }) {
            Label("这段时间还没有请求", systemImage: "chart.xyaxis.line")
                .foregroundStyle(p.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {

            Chart {
                ForEach(trend.counts.indices, id: \.self) { i in
                    let num = trend.counts[i]
                    AreaMark(x: .value("日期", i), y: .value("请求次数", num))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [p.accent.opacity(0.26), p.accent.opacity(0.012)], startPoint: .top,
                                endPoint: .bottom))
                    LineMark(x: .value("日期", i), y: .value("请求次数", num))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(p.accent)
                    if !hourly || i == trend.counts.count - 1 {
                        PointMark(x: .value("日期", i), y: .value("请求次数", num))
                            .symbolSize(i == trend.counts.count - 1 ? 94 : 48)
                            .foregroundStyle(p.accent)
                        PointMark(x: .value("日期", i), y: .value("请求次数", num))
                            .symbolSize(i == trend.counts.count - 1 ? 23 : 14)
                            .foregroundStyle(Color.white)
                    }
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: 0...(hourly ? 23 : 6), range: .plotDimension(startPadding: 14, endPadding: 18))
            .chartYScale(domain: 0...ceiling)
            .chartXAxis {
                AxisMarks(values: hourly ? [0, 4, 8, 12, 16, 20, 23] : [0, 1, 2, 3, 4, 5, 6]) { value in
                    AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) {
                        if let i = value.as(Int.self), trend.labels.indices.contains(i) {
                            Text(trend.labels[i]).font(
                                .system(size: 11.5, weight: i == trend.counts.count - 1 ? .semibold : .medium)
                            )
                            .foregroundStyle(i == trend.counts.count - 1 ? p.accent : p.muted).padding(.top, 6)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: Array(stride(from: 0, through: ceiling, by: step))) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.7, dash: [3, 4])).foregroundStyle(p.hairline)
                    AxisValueLabel {
                        Text(String(value.as(Int.self) ?? 0)).font(.system(size: 11)).foregroundStyle(p.muted)
                    }
                }
            }

        }
    }
}
