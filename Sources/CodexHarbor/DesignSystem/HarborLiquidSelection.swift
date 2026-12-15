import SwiftUI

private struct HarborLiquidAnchor<Value: Hashable>: PreferenceKey {
    static var defaultValue: [Value: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Value: Anchor<CGRect>], nextValue: () -> [Value: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

/// A row or column of buttons with a single glass lens shared by its options.
struct HarborLiquidSelection<Value: Hashable, Label: View>: View {
    var values: [Value]
    var selection: Value
    var axis: Axis = .horizontal
    var spacing: CGFloat = 2
    var inset: CGFloat = 3
    var radius: CGFloat = 9
    var wideLens = false
    var showsTrack = true
    var sectionTitle: ((Value) -> String?)? = nil
    var onSelect: (Value) -> Void
    @ViewBuilder var label: (Value, Bool) -> Label

    @Environment(\.harborGlassEnabled) private var enabled
    @Environment(\.harborGlassMotionEnabled) private var motionEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: Value?
    @State private var pointerX: CGFloat?
    @State private var lastHighlighted: Value?
    @FocusState private var focused: Value?

    private var animates: Bool { enabled && motionEnabled && !reduceMotion }
    private var interactionTarget: Value? { animates ? (hovered ?? focused) : nil }
    private var hasSelection: Bool { values.contains(selection) }
    private var highlighted: Value? {
        interactionTarget ?? (hasSelection ? selection : lastHighlighted ?? values.first)
    }
    private var lifts: Bool { interactionTarget != nil }
    private var lensVisible: Bool { lifts || hasSelection }
    private var spring: Animation? { animates ? .interpolatingSpring(stiffness: 390, damping: 29) : nil }

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: spacing))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
        layout {
            ForEach(values, id: \.self) { value in
                let selected = selection == value
                let lifted = lifts && highlighted == value
                if let title = sectionTitle?(value) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.muted)
                        .padding(.leading, 12)
                        .frame(height: 16)
                        .padding(.bottom, 2)
                        .padding(.top, value == values.first ? 0 : 20)
                        .accessibilityAddTraits(.isHeader)
                }
                Button {
                    onSelect(value)
                } label: {
                    label(value, selected)
                        .scaleEffect(lifted ? (wideLens ? 1.115 : 1.065) : 1)
                        .animation(spring, value: lifted)
                        .background {
                            if !enabled && selected {
                                RoundedRectangle(cornerRadius: radius).fill(HarborColors.cardBackground)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused($focused, equals: value)
                .anchorPreference(key: HarborLiquidAnchor<Value>.self, value: .bounds) { [value: $0] }
                .onContinuousHover { phase in
                    guard animates else { return }
                    switch phase {
                    case .active(let point):
                        if hovered != value { hovered = value }
                        // Quantize the highlight so subpixel pointer movement does not redraw the track.
                        let newX = (point.x / 7).rounded() * 7
                        if pointerX != newX { pointerX = newX }
                    case .ended:
                        if hovered == value {
                            hovered = nil
                            pointerX = nil
                        }
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(inset)
        .backgroundPreferenceValue(HarborLiquidAnchor<Value>.self) { anchors in
            if enabled, let highlighted, let anchor = anchors[highlighted] {
                GeometryReader { geometry in
                    let bounds = geometry[anchor]
                    let width = max(1, bounds.width - 2 + (lifts ? (wideLens ? 14 : 7) : 0))
                    let height = max(1, bounds.height - 2 + (lifts ? (wideLens ? 10 : 5) : 0))
                    let lightX = pointerX.map { max(0, min(1, $0 / max(1, bounds.width))) } ?? 0.35
                    lens(width: width, height: height, lightX: lightX)
                        .position(x: bounds.midX, y: bounds.midY)
                        .opacity(lensVisible ? 1 : 0)
                        .animation(spring, value: bounds)
                        .animation(spring, value: lifts)
                        .animation(animates ? .easeOut(duration: 0.15) : nil, value: lensVisible)
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        }
        .background {
            if showsTrack {
                HarborGlassSurface(
                    radius: wideLens ? 99 : radius + 4, tint: palette.tint,
                    fallback: Color.primary.opacity(0.045), raised: false
                )
            }
        }
        .onChange(of: animates) { _, active in
            if !active {
                hovered = nil
                pointerX = nil
            }
        }
        .onChange(of: interactionTarget) { _, target in
            if let target { lastHighlighted = target }
        }
    }

    @ViewBuilder
    private func lens(width: CGFloat, height: CGFloat, lightX: CGFloat) -> some View {
        let shape = HarborGlassLens(radius: radius, lifted: lifts, lightX: lightX)
            .frame(width: width, height: height)
        if animates {
            shape.keyframeAnimator(initialValue: CGFloat.zero, trigger: highlighted) { lens, stretch in
                lens.scaleEffect(x: 1 + stretch / width, y: 1 - 0.13 * stretch / height)
            } keyframes: { _ in
                CubicKeyframe(wideLens ? 19 : 10, duration: 0.072)
                CubicKeyframe(0, duration: 0.208)
            }
        } else {
            shape
        }
    }
}

private struct HarborGlassLens: View {
    let radius: CGFloat
    let lifted: Bool
    let lightX: CGFloat

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if reduceTransparency { shape.fill(palette.solid) }
            else { shape.fill(.ultraThinMaterial) }
        }
            .overlay {
                shape.fill(LinearGradient(
                    colors: [palette.dark ? Color(harborRGB: 0x879ad1).opacity(0.36) : .white.opacity(0.66), palette.panel.opacity(0.31)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
            }
            .overlay {
                shape.fill(RadialGradient(
                    colors: [Color(harborRGB: palette.dark ? 0xc2d5ff : 0xffffff)
                        .opacity(lifted ? 0.64 : 0.25), .clear],
                    center: UnitPoint(x: lightX, y: 0.10), startRadius: 0, endRadius: 35
                ))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(
                    colors: [palette.rim, palette.fringe.opacity(lifted ? 1 : 0.56), palette.rim],
                    startPoint: .top, endPoint: .bottom
                ), lineWidth: 1)
            }
            .overlay {
                shape.inset(by: 2).strokeBorder(LinearGradient(
                    colors: [palette.rim.opacity(lifted ? 0.60 : 0.23), .clear,
                             palette.fringe.opacity(lifted ? 0.50 : 0.19)],
                    startPoint: .top, endPoint: .bottom
                ), lineWidth: 1)
            }
            .shadow(color: palette.shadow, radius: lifted ? 7 : 3, x: 0, y: lifted ? 3 : 1)
    }
}
