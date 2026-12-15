import SwiftUI

enum HarborMainPage: String, CaseIterable, Identifiable {
    case home
    case connections
    case analytics
    case localAccess
    case networkProxy
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "工作台"
        case .connections: "Codex 连接"
        case .analytics: "使用统计"
        case .localAccess: "ChatGPT 接入"
        case .networkProxy: "网络代理"
        case .settings: "设置"
        }
    }

    var icon: String {
        switch self {
        case .home: "house.fill"
        case .connections: "point.3.connected.trianglepath.dotted"
        case .analytics: "chart.xyaxis.line"
        case .localAccess: "display"
        case .networkProxy: "network"
        case .settings: "gearshape"
        }
    }
}

struct HarborSidebarView: View {
    let selection: HarborMainPage
    let onSelect: (HarborMainPage) -> Void

    var body: some View {
        GeometryReader { bounds in
            let small = bounds.size.width < 170
            HarborLiquidSelection(
                values: [.connections, .analytics, .localAccess, .networkProxy],
                selection: selection, axis: .vertical, spacing: small ? 4 : 5, inset: 0,
                radius: 99, showsTrack: false,
                sectionTitle: { page in
                    switch page {
                    case .connections: "工作区"
                    case .localAccess: "服务"
                    default: nil
                    }
                }, onSelect: onSelect
            ) { page, selected in
                HarborNavigationLabel(page: page, small: small, selected: selected)
            }
            .padding(.horizontal, small ? 8 : 11)
            .padding(.top, min(46, max(16, (bounds.size.height - 596) * 0.16 + 18)).rounded())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("侧栏导航")
        }
    }
}

private struct HarborNavigationLabel: View {
    let page: HarborMainPage
    let small: Bool
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.harborGlassEnabled) private var glass

    private var symbol: String {
        switch page {
        case .analytics: "chart.bar.fill"
        case .localAccess: "desktopcomputer"
        case .networkProxy: "globe.asia.australia"
        default: page.icon
        }
    }

    private var color: Color {
        let dark = scheme == .dark
        switch page {
        case .connections: return Color(harborRGB: dark ? 0xbeafff : 0x6047cb)
        case .localAccess: return Color(harborRGB: dark ? 0x75debd : 0x087c68)
        case .networkProxy: return Color(harborRGB: dark ? 0x8ccaff : 0x1465bc)
        default: return HarborGlassPalette(scheme: scheme).accent
        }
    }

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        HStack(spacing: small ? 8 : 11) {
            Image(systemName: symbol)
                .font(.system(size: small ? 15.5 : 17, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(color)
                .frame(width: small ? 28 : 31, height: small ? 28 : 31)
                .background {
                    let shape = RoundedRectangle(cornerRadius: small ? 9 : 10, style: .continuous)
                    shape.fill(color.opacity(0.12))
                    if glass {
                        shape.fill(LinearGradient(colors: [.white.opacity(palette.dark ? 0.14 : 0.6),
                                                           .white.opacity(0.03), color.opacity(0.065)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(shape.strokeBorder(palette.rim, lineWidth: 0.8))
                            .shadow(color: color.opacity(0.085), radius: 3, y: 2)
                    }
                }
            Text(page.title)
                .font(.system(size: small ? 12.5 : 13.5, weight: .semibold))
                .foregroundStyle(selected ? palette.accent : palette.text)
                .lineLimit(1).allowsTightening(true).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
                .overlay(alignment: .trailing) {
                    if selected {
                        Circle().fill(palette.accent).frame(width: 5, height: 5)
                    }
                }
        }
        .padding(.horizontal, small ? 8 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: small ? 44 : 48)
    }
}
