import AppKit
import SwiftUI

enum HarborSpacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 6
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let xxxl: CGFloat = 32
}

enum HarborRadius {
    static let small: CGFloat = 8
    static let medium: CGFloat = 10
    static let card: CGFloat = 14
    static let large: CGFloat = 18
}

enum HarborColors {
    static let blue = Color.accentColor
    static let green = Color(nsColor: .systemGreen)
    static let purple = Color(nsColor: .systemPurple)
    static let orange = Color(nsColor: .systemOrange)
    static let red = Color(nsColor: .systemRed)
    static let background = Color(nsColor: .windowBackgroundColor)
    static let sidebarBackground = Color(nsColor: .controlBackgroundColor)
    static let cardBackground = Color(nsColor: .textBackgroundColor)
    static let cardBorder = Color.primary.opacity(0.085)
}

/// A static surface for views that can be repeated in long or scrolling lists.
struct HarborCard<Content: View>: View {
    var padding: CGFloat = HarborSpacing.lg
    var interactive: Bool = true
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .harborGlassSurface(radius: 15, raised: interactive)
    }
}

/// Statuses are static. Live values still update when their model changes.
struct HarborStatusBadge: View {
    let title: String
    let color: Color
    var pulses: Bool? = nil
    @Environment(\.harborGlassEnabled) private var glass

    var body: some View {
        HarborCapsuleTag(title: title, leading: .dot(color),
                        fill: glass ? color.opacity(0.12) : Color.primary.opacity(0.035))
    }
}

struct HarborActionButtonStyle: ButtonStyle {
    enum Prominence {
        case prominent
        case secondary
    }

    let tint: Color
    let prominence: Prominence

    func makeBody(configuration: Configuration) -> some View {
        HarborActionButtonBody(
            configuration: configuration,
            tint: tint,
            prominence: prominence
        )
    }
}

private struct HarborActionButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let tint: Color
    let prominence: HarborActionButtonStyle.Prominence
    @Environment(\.isEnabled) private var enabled
    @Environment(\.harborGlassEnabled) private var glass
    @Environment(\.harborGlassMotionEnabled) private var motionEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        let prominent = prominence == .prominent
        let colored = tint == HarborColors.blue
        let primaryColor = glass && colored ? palette.accent : tint
        let animates = glass && motionEnabled && !reduceMotion && enabled
        configuration.label
            .font(.system(size: glass ? 12 : 11, weight: glass ? .semibold : .medium))
            .foregroundStyle(prominent ? (glass && colored && palette.dark ? palette.solid : .white) : tint)
            .padding(.horizontal, 12)
            .frame(minHeight: glass ? 34 : 32)
            .harborGlassSurface(
                radius: glass ? 10 : 8,
                tint: prominent ? primaryColor : (hovered ? palette.selected : palette.tint),
                fallback: prominent ? tint : Color.primary.opacity(0.035),
                raised: glass && (prominent || hovered)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .scaleEffect(animates ? (configuration.isPressed ? 0.98 : hovered ? 1.035 : 1) : 1)
            .animation(animates ? .interpolatingSpring(stiffness: 390, damping: 29) : nil, value: hovered)
            .animation(animates ? .easeOut(duration: 0.16) : nil, value: configuration.isPressed)
            .onHover { inside in
                if glass && enabled { hovered = inside }
            }
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.42)
    }
}

struct HarborInteractivePlainButtonStyle: ButtonStyle {
    var tint: Color = HarborColors.blue
    var cornerRadius: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        HarborInteractivePlainButtonBody(
            configuration: configuration,
            tint: tint,
            cornerRadius: cornerRadius
        )
    }
}

private struct HarborInteractivePlainButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let tint: Color
    let cornerRadius: CGFloat
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        configuration.label
            .background(
                configuration.isPressed ? tint.opacity(0.09) : Color.clear,
                in: RoundedRectangle(cornerRadius: cornerRadius)
            )
            .opacity(enabled ? 1 : 0.42)
    }
}

struct HarborSegmentControl<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value

    var body: some View {
        HarborLiquidSelection(values: options.map(\.0), selection: selection, radius: 99,
                              onSelect: { selection = $0 }) { value, selected in
            HarborCapsuleLabel(title: options.first { $0.0 == value }?.1 ?? "", emphasized: selected)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(minWidth: 46, maxWidth: .infinity)
        }
        .frame(minHeight: 39)
        .accessibilityElement(children: .contain)
    }
}
