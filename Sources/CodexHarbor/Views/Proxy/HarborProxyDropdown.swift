import SwiftUI

struct HarborProxyDropdown<Value: Hashable>: View {
    struct Choice: Identifiable {
        let id: Value
        let title: String
        var icon: String?
        var detail: String?
        var enabled = true
    }

    let title: String
    var icon: String?
    var accessibilityTitle: String?
    var compact = false
    var menuWidth: CGFloat = 216
    let choices: [Choice]
    let selection: Value?
    let onSelect: (Value) -> Void
    @State private var expanded = false
    @State private var hovered: Value?

    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: compact ? 5 : 7) {
                if let icon {
                    Image(systemName: icon)
                        .foregroundStyle(HarborColors.blue)
                }
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: compact ? 10 : 11.5, weight: .medium))
            .padding(.horizontal, compact ? 7 : 10)
            .frame(height: compact ? 24 : 32)
            .background(expanded ? selectionBackground : Color.primary.opacity(0.035),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(expanded ? HarborColors.blue.opacity(0.27) : HarborColors.cardBorder)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(HarborInteractivePlainButtonStyle(tint: HarborColors.blue, cornerRadius: 8))
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityAddTraits(expanded ? .isSelected : [])
        .popover(isPresented: $expanded, arrowEdge: .top) {
            Group {
                if choices.count > 7 {
                    ScrollView {
                        choiceList
                    }
                    .frame(height: 280)
                } else {
                    choiceList
                }
            }
            .padding(6)
            .frame(width: menuWidth)
            .onExitCommand { expanded = false }
        }
    }

    private var selectionBackground: Color { HarborColors.blue.opacity(0.09) }

    private var choiceList: some View {
        VStack(spacing: 2) {
            ForEach(choices) { choice in
                choiceRow(choice)
            }
        }
    }

    private func choiceRow(_ choice: Choice) -> some View {
        let selected = choice.id == selection
        return Button {
            expanded = false
            onSelect(choice.id)
        } label: {
            HStack(spacing: 9) {
                if let icon = choice.icon {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selected ? HarborColors.blue : .secondary)
                        .frame(width: 16)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(choice.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    if let detail = choice.detail {
                        Text(detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 5)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(HarborColors.blue)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(minHeight: 31, alignment: .leading)
            .background(selected ? selectionBackground : (hovered == choice.id ? Color.primary.opacity(0.045) : .clear),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(HarborInteractivePlainButtonStyle(tint: HarborColors.blue, cornerRadius: 6))
        .onHover { inside in
            if inside { hovered = choice.id }
            else if hovered == choice.id { hovered = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!choice.enabled)
        .help(choice.detail ?? choice.title)
    }
}
