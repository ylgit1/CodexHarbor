import SwiftUI

/// Desktop chrome shared by the workbench and the original feature views.
struct HarborGlassWorkspace<Content: View>: View {
    let page: HarborMainPage
    var onSelect: (HarborMainPage) -> Void
    var onShowActivity: () -> Void
    @ViewBuilder var content: Content

    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        GeometryReader { viewport in
            let width = viewport.size.width
            let sidebarWidth: CGFloat = width <= 1120 ? 154 : 183
            VStack(spacing: 0) {
                HarborGlassToolbar(current: page, onSelect: onSelect, onShowActivity: onShowActivity)
                    .frame(height: 44)
                    .background(glass ? palette.panel : palette.solid)
                    .overlay(alignment: .bottom) { Rectangle().fill(palette.rim).frame(height: 1) }
                HStack(spacing: 0) {
                    HarborSidebarView(selection: page, onSelect: onSelect)
                        .frame(width: sidebarWidth)
                        .overlay(alignment: .trailing) { Rectangle().fill(palette.rim).frame(width: 1) }
                    content
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if glass {
                    ZStack {
                        palette.frame
                        RadialGradient(
                            colors: [Color(harborRGB: 0xad91f5).opacity(palette.dark ? 0.13 : 0.28), .clear],
                            center: UnitPoint(x: 0.04, y: 0.03), startRadius: 0, endRadius: width * 0.44
                        )
                        RadialGradient(
                            colors: [Color(harborRGB: 0x7ad7f5).opacity(palette.dark ? 0.16 : 0.42), .clear],
                            center: UnitPoint(x: 0.91, y: 1.06), startRadius: 0, endRadius: width * 0.48
                        )
                        if !palette.dark {
                            RadialGradient(colors: [.white.opacity(0.52), .clear], center: .center,
                                           startRadius: 0, endRadius: width * 0.56)
                        }
                    }
                    .accessibilityHidden(true)
                } else {
                    palette.solid
                }
            }
        }
        .background { HarborGlassWallpaper() }
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(palette.text)
        .tint(palette.accent)
    }
}

private struct HarborGlassToolbar: View {
    let current: HarborMainPage
    let onSelect: (HarborMainPage) -> Void
    let onShowActivity: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        ZStack {
            HStack {
                HStack(spacing: 8) {
                    HarborBrandMark(size: 28)
                    Text("Codex Harbor").font(.system(size: 15, weight: .bold))
                }
                Spacer(minLength: 0)
                HarborToolbarIcon(icon: "bell", title: "查看活动记录", action: onShowActivity)
            }
            .padding(.leading, 88) // Space for the macOS window controls.
            .padding(.trailing, 16)

            HarborLiquidSelection(
                values: [.home, .settings], selection: current,
                spacing: 3, inset: 3, radius: 99, wideLens: true, onSelect: onSelect
            ) { page, selected in
                HarborCapsuleLabel(title: page.title, leading: .symbol(page.icon),
                                   size: .regular, emphasized: selected)
                    .foregroundStyle(selected ? palette.text : palette.muted)
                    .frame(minWidth: 102)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("顶部导航")
        }
        .background {
            if #available(macOS 15, *) {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .accessibilityHidden(true)
            }
        }
    }
}

struct HarborBrandMark: View {
    var size: CGFloat

    var body: some View {
        Group {
            if let image = HarborGlassArtwork.mark {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "shippingbox.fill").font(.system(size: size * 0.53))
                    .foregroundStyle(HarborColors.blue)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct HarborToolbarIcon: View {
    let icon: String
    let title: String
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        Button(action: action) {
            HarborCapsuleLabel(title: nil, leading: .symbol(icon), size: .regular)
                .frame(width: 32, height: 32)
                .harborGlassSurface(radius: 99, tint: palette.tint, fallback: palette.solid, raised: false)
                .contentShape(Circle())
        }
        .buttonStyle(HarborInteractivePlainButtonStyle(cornerRadius: 16))
        .accessibilityLabel(title)
        .help(title)
    }
}
