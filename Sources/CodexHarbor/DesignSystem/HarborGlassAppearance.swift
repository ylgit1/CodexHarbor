import AppKit
import SwiftUI

enum HarborAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let preferenceKey = "com.codexharbor.appearance.theme"
    static let glassPreferenceKey = "com.codexharbor.appearance.glass"
    static let glassMotionPreferenceKey = "com.codexharbor.appearance.glassMotion"

    var id: Self { self }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct HarborGlassEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private struct HarborGlassMotionKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var harborGlassEnabled: Bool {
        get { self[HarborGlassEnabledKey.self] }
        set { self[HarborGlassEnabledKey.self] = newValue }
    }

    var harborGlassMotionEnabled: Bool {
        get { self[HarborGlassMotionKey.self] }
        set { self[HarborGlassMotionKey.self] = newValue }
    }
}

extension Color {
    init(harborRGB value: UInt32) {
        self.init(
            red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }
}

struct HarborGlassPalette {
    let scheme: ColorScheme
    var dark: Bool { scheme == .dark }
    var text: Color { Color(harborRGB: dark ? 0xedf1ff : 0x1b243b) }
    var muted: Color { Color(harborRGB: dark ? 0xb3bdd4 : 0x52617a) }
    var accent: Color { Color(harborRGB: dark ? 0x6995ff : 0x235ad6) }
    var solid: Color { Color(harborRGB: dark ? 0x20283b : 0xf7f8fc) }
    var frame: Color { Color(harborRGB: dark ? 0x151f35 : 0xedf3ff).opacity(dark ? 0.93 : 0.87) }
    var panel: Color { Color(harborRGB: dark ? 0x242e46 : 0xffffff).opacity(dark ? 0.72 : 0.66) }
    var tint: Color { Color(harborRGB: dark ? 0x313d57 : 0xf5f7ff).opacity(0.71) }
    var selected: Color { Color(harborRGB: dark ? 0x313f6a : 0xe2eaff) }
    var menu: Color { Color(harborRGB: dark ? 0x242c43 : 0xf5f7fd) }
    var rim: Color { Color(harborRGB: dark ? 0xcfdef5 : 0xffffff).opacity(dark ? 0.22 : 0.85) }
    var hairline: Color { Color(harborRGB: dark ? 0xaabaec : 0x8798b8).opacity(dark ? 0.16 : 0.23) }
    var glint: Color { Color(harborRGB: dark ? 0xceddff : 0xffffff).opacity(dark ? 0.10 : 0.42) }
    var fringe: Color { Color(harborRGB: dark ? 0x6290df : 0x7aa9e8).opacity(dark ? 0.13 : 0.15) }
    var shadow: Color { Color(harborRGB: dark ? 0x040b1f : 0x40568c).opacity(dark ? 0.30 : 0.16) }
    var green: Color { Color(harborRGB: dark ? 0x9de1c8 : 0x14694e) }
    var greenFill: Color { Color(harborRGB: dark ? 0x243f3f : 0xd5f2e8).opacity(0.85) }
}

@MainActor
enum HarborGlassArtwork {
    private static let resources: Bundle = {
        let name = "CodexHarbor_CodexHarbor"
        if let url = Bundle.main.url(forResource: name, withExtension: "bundle"),
           let packaged = Bundle(url: url) {
            return packaged
        }
        // The deployed app places the SwiftPM bundle inside Contents/Resources.
        // SwiftPM's fallback also names the original build directory.
        return Bundle.main.bundleURL.pathExtension == "app" ? .main : .module
    }()
    static let backdrop = image("HarborGlassBackdrop", extension: "jpg")
    static let mark = image("HarborGlassMark", extension: "png")

    private static func image(_ name: String, extension suffix: String) -> NSImage? {
        resources.url(forResource: name, withExtension: suffix).flatMap(NSImage.init(contentsOf:))
    }
}

struct HarborGlassWallpaper: View {
    @Environment(\.harborGlassEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { viewport in
            if enabled, let image = HarborGlassArtwork.backdrop {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .clipped()
                    .overlay {
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color(harborRGB: 0x101c39).opacity(0.73), Color(harborRGB: 0x142442).opacity(0.55)]
                                : [Color(harborRGB: 0xe9e5ff).opacity(0.13), Color(harborRGB: 0xc5edff).opacity(0.10)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        )
                    }
            } else {
                HarborColors.background
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct HarborGlassSurface: View {
    let radius: CGFloat
    var tint: Color? = nil
    var fallback = HarborColors.cardBackground
    var raised = true

    @Environment(\.harborGlassEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if enabled {
            shape.fill(tint ?? palette.panel)
                .overlay {
                    shape.fill(LinearGradient(
                        stops: [.init(color: palette.glint, location: 0),
                                .init(color: .clear, location: 0.52),
                                .init(color: palette.fringe, location: 1)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                }
                .overlay {
                    shape.strokeBorder(LinearGradient(
                        colors: [palette.rim, palette.hairline, palette.rim.opacity(0.55)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ), lineWidth: 1)
                }
                .shadow(color: raised ? palette.shadow : .clear, radius: raised ? 9 : 0, x: 0, y: raised ? 4 : 0)
        } else {
            shape.fill(fallback)
                .overlay { shape.strokeBorder(HarborColors.cardBorder, lineWidth: 1) }
        }
    }
}

extension View {
    func harborGlassSurface(
        radius: CGFloat = HarborRadius.card,
        tint: Color? = nil,
        fallback: Color = HarborColors.cardBackground,
        raised: Bool = true
    ) -> some View {
        background {
            HarborGlassSurface(radius: radius, tint: tint, fallback: fallback, raised: raised)
                .allowsHitTesting(false)
        }
    }

    func harborSheetSurface() -> some View {
        modifier(HarborSheetSurface())
    }
}

private struct HarborSheetSurface: ViewModifier {
    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let palette = HarborGlassPalette(scheme: scheme)
        content.presentationBackground {
            if glass {
                LinearGradient(colors: [palette.menu, palette.selected, palette.menu],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                HarborColors.cardBackground
            }
        }
    }
}
