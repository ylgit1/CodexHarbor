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

    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) {
            HarborLiquidSelection(
                values: [.connections, .analytics, .localAccess, .networkProxy],
                selection: selection, axis: .vertical, spacing: 7, inset: 2,
                radius: 99, showsTrack: false, onSelect: onSelect
            ) { page, selected in
                HarborCapsuleLabel(title: page.title, leading: .symbol(page.icon),
                                   size: .navigation, emphasized: selected)
                    .foregroundStyle(selected ? palette.accent : palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("侧栏导航")

            Spacer(minLength: 12)
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Rectangle().fill(palette.hairline).frame(height: 1).padding(.horizontal, 4)
                HarborCapsuleLabel(title: "版本 \(version)", leading: .symbol("rectangle.stack"), size: .small)
                    .foregroundStyle(palette.muted)
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 8)
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if glass {
                LinearGradient(colors: [palette.tint, palette.panel, palette.tint],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                HarborColors.sidebarBackground
            }
        }
    }
}
