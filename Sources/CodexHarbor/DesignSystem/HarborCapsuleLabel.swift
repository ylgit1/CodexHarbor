import AppKit
import SwiftUI

/// A label sized by its content and by the curve of the capsule around it.
struct HarborCapsuleLabel: View {
    enum Size {
        case small, regular, navigation

        var pointSize: CGFloat {
            switch self {
            case .small: 10
            case .regular: 12
            case .navigation: 13
            }
        }

        var height: CGFloat {
            switch self {
            case .small: 24
            case .regular: 32
            case .navigation: 38
            }
        }
    }

    enum Graphic {
        case symbol(String)
        case flag(String)
        case dot(Color)
    }

    enum Suffix {
        case symbol(String)
        case count(Int)
    }

    let title: String?
    var leading: Graphic?
    var trailing: Suffix?
    var size: Size = .regular
    var emphasized = false
    var monospaced = false

    @ScaledMetric(relativeTo: .body) private var fontScale: CGFloat = 1

    var body: some View {
        let pointSize = size.pointSize * fontScale
        let weight: NSFont.Weight = emphasized ? .semibold : .medium
        let font = NSFont.systemFont(ofSize: pointSize, weight: weight)
        let height = max(size.height, ceil(font.ascender - font.descender) + 10)
        let leadingInk = leading.map { inkHeight(of: $0, pointSize: pointSize, font: font) }
        let trailingInk: CGFloat? = switch trailing {
        case .symbol(let name): inkHeight(of: .symbol(name), pointSize: pointSize * 0.8, font: font)
        case .count: font.capHeight + 4
        case nil: nil
        }
        let gap = max(4, pointSize * 0.46)
        let textInk = max(font.capHeight, (font.ascender - font.descender) * 0.76)
        let firstInk = leadingInk ?? (title == nil ? trailingInk ?? textInk : textInk)
        let lastInk = trailingInk ?? (title == nil ? leadingInk ?? textInk : textInk)
        HStack(alignment: .firstTextBaseline, spacing: gap) {
            if let leading { graphic(leading, pointSize: pointSize, capHeight: font.capHeight) }
            if let title {
                Text(title)
                    .font(.system(size: pointSize, weight: emphasized ? .semibold : .medium,
                                  design: monospaced ? .monospaced : .default))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            if let trailing {
                switch trailing {
                case .symbol(let name):
                    graphic(.symbol(name), pointSize: pointSize * 0.8, capHeight: font.capHeight)
                        .foregroundStyle(.secondary)
                case .count(let count):
                    Text(count, format: .number)
                        .font(.system(size: pointSize * 0.82, weight: .medium))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.primary.opacity(0.06), in: Capsule())
                }
            }
        }
        .padding(.leading, edgeInset(height: height, inkHeight: firstInk, pointSize: pointSize))
        .padding(.trailing, edgeInset(height: height, inkHeight: lastInk, pointSize: pointSize))
        .frame(minHeight: height)
        .accessibilityElement(children: .combine)
    }

    private func edgeInset(height: CGFloat, inkHeight: CGFloat, pointSize: CGFloat) -> CGFloat {
        let radius = height / 2
        let halfInk = min(radius * 0.88, inkHeight / 2 + 1)
        let curveDepth = radius - sqrt(max(0, radius * radius - halfInk * halfInk))
        return (max(5, pointSize * 0.57) + curveDepth).rounded(.up)
    }

    private func inkHeight(of graphic: Graphic, pointSize: CGFloat, font: NSFont) -> CGFloat {
        switch graphic {
        case .symbol(let name):
            let glyph = HarborCapsuleSymbol.resolve(name, pointSize: pointSize, emphasized: emphasized)
            return glyph.map { min($0.image.size.height, $0.alignment.height + pointSize * 0.2) } ?? font.capHeight
        case .flag: return pointSize
        case .dot: return pointSize * 0.55
        }
    }

    @ViewBuilder
    private func graphic(_ graphic: Graphic, pointSize: CGFloat, capHeight: CGFloat) -> some View {
        switch graphic {
        case .symbol(let name):
            if let glyph = HarborCapsuleSymbol.resolve(name, pointSize: pointSize, emphasized: emphasized) {
                let lane = ceil(pointSize * 1.40)
                let fitted = min(1, lane / max(1, glyph.image.size.width))
                let width = glyph.image.size.width * fitted
                let height = glyph.image.size.height * fitted
                Image(nsImage: glyph.image)
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: width, height: height)
                    .offset(x: (glyph.image.size.width / 2 - glyph.alignment.midX) * fitted)
                    .frame(width: lane)
                    .alignmentGuide(.firstTextBaseline) { dimensions in
                        dimensions.height - glyph.alignment.minY * fitted
                            + (capHeight - glyph.alignment.height * fitted) / 2
                    }
                    .accessibilityHidden(true)
            } else {
                Image(systemName: name)
                    .font(.system(size: pointSize, weight: emphasized ? .semibold : .medium))
                    .accessibilityHidden(true)
            }
        case .flag(let flag):
            Text(flag)
                .font(.system(size: pointSize))
                .frame(width: ceil(pointSize * 1.4))
                .accessibilityHidden(true)
        case .dot(let color):
            let diameter = max(5, pointSize * 0.55)
            Circle().fill(color)
                .frame(width: diameter, height: diameter)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + capHeight / 2 }
                .accessibilityHidden(true)
        }
    }
}

/// AppKit symbol metrics are stable for a point size and weight.
@MainActor
private final class HarborCapsuleSymbol {
    private static let cache: NSCache<NSString, HarborCapsuleSymbol> = {
        let cache = NSCache<NSString, HarborCapsuleSymbol>()
        cache.countLimit = 128
        return cache
    }()

    let image: NSImage
    let alignment: CGRect

    private init(_ image: NSImage) {
        self.image = image
        self.alignment = image.alignmentRect
    }

    static func resolve(_ name: String, pointSize: CGFloat, emphasized: Bool) -> HarborCapsuleSymbol? {
        let key = "\(name)|\(pointSize)|\(emphasized)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: emphasized ? .semibold : .medium,
                                           scale: .medium)) else { return nil }
        let glyph = HarborCapsuleSymbol(image)
        cache.setObject(glyph, forKey: key)
        return glyph
    }
}

struct HarborCapsuleTag: View {
    let title: String
    var leading: HarborCapsuleLabel.Graphic?
    var color: Color = .secondary
    var fill: Color?

    var body: some View {
        HarborCapsuleLabel(title: title, leading: leading, size: .small, emphasized: true)
            .foregroundStyle(color)
            .background(fill ?? color.opacity(0.12), in: Capsule())
    }
}
