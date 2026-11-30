import CodexHarborCore
import SwiftUI

struct HarborProxyRouteDiagnosticsSheet: View {
    let proxy: HarborProxyManager
    @Environment(\.dismiss) private var dismiss
    @State private var refreshID = UUID()
    @State private var routes: [HarborProxyRouteObservation] = []
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("分流诊断").font(.title3.weight(.semibold))
                Spacer()
                Button {
                    refreshID = UUID()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(loading)
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            Text("显示经过 Harbor 的活动连接。打开目标网站后刷新，可查看实际命中的规则。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if routes.isEmpty {
                Text("当前没有可查看的活动连接")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(routes) { route in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(route.destination)
                                .font(.system(.body, design: .monospaced).weight(.medium))
                                .textSelection(.enabled)
                            Spacer()
                            Text(route.network.uppercased())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !route.chains.isEmpty {
                            Text(route.chains.joined(separator: " → ")).font(.callout)
                        }
                        let rule = [route.rule, route.rulePayload].filter { !$0.isEmpty }.joined(separator: " · ")
                        Text(rule.isEmpty ? "内核未报告命中规则" : rule)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 5)
                }
                .listStyle(.bordered)
            }
        }
        .padding(20)
        .frame(width: 560, height: 395)
        .task(id: refreshID) {
            loading = true
            error = nil
            routes = []
            defer { if !Task.isCancelled { loading = false } }
            do {
                let observed = try await proxy.inspectRouting()
                if !Task.isCancelled { routes = observed }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
