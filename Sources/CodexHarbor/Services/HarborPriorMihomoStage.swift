import CodexHarborCore
import Foundation
import HarborProxyRuntime

/// Cleanup for a temporary listener left by an interrupted update.
@MainActor
final class HarborPriorMihomoStage {
    private struct Record: Decodable {
        let stagingPort: Int
    }

    private let recordURL: URL
    private let core: HarborMihomoResidentCore

    init(root: URL) {
        recordURL = root.appendingPathComponent("mihomo-upgrade-intent.json")
        core = HarborMihomoResidentCore(executable: root.appendingPathComponent("mihomo"), root: root,
                                       upgradeStaging: true)
    }

    var exists: Bool { FileManager.default.fileExists(atPath: recordURL.path) || core.hasState }

    func retire() async throws {
        let data = try HarborProxyPrivateFile.read(recordURL, limit: 4096)
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard (24000...24996).contains(record.stagingPort), !HarborSystemProxy.referencesListener(record.stagingPort) else {
            throw HarborProxyError.invalid("临时代理入口仍被引用或无法确认")
        }
        if core.hasState {
            try await core.recover(restartIfMissing: false)
            guard core.intendedPort == nil || core.intendedPort == record.stagingPort else {
                throw HarborProxyError.invalid("临时代理端口与运行记录不一致")
            }
            try await core.stop()
        }
        try FileManager.default.removeItem(at: recordURL)
    }
}
