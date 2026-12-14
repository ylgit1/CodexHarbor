import SwiftUI

struct HarborRecentActivitySheet: View {
    let entries: [HarborLogEntry]
    let onClose: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = HarborGlassPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 11) {
            HarborWindowPanelHeader(title: "最近活动", onClose: onClose)
            if entries.isEmpty {
                Text("暂无活动")
                    .font(.system(size: 12)).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, minHeight: 72)
            } else {
                ForEach(entries.prefix(8)) { item in
                    HStack(spacing: 9) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(palette.muted)
                            .frame(width: 29, height: 29)
                            .harborGlassSurface(radius: 9, tint: palette.tint, raised: false)
                        Text(item.message).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                        Spacer(minLength: 8)
                        Text(item.timeText).font(.system(size: 11, design: .monospaced)).foregroundStyle(palette.muted)
                    }
                }
            }
        }
        .padding(17)
        .frame(width: 450)
        .harborSheetSurface()
        .onExitCommand(perform: onClose)
    }
}

private struct HarborWindowPanelHeader: View {
    let title: String
    let onClose: () -> Void

    var body: some View {
        HStack {
            Text(title).font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).frame(width: 30, height: 30)
            }
            .buttonStyle(HarborInteractivePlainButtonStyle(cornerRadius: 10))
            .accessibilityLabel("关闭")
        }
    }
}
