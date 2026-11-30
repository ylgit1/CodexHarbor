import Foundation
import Darwin

/// Registration changes may terminate the job. Only an empty, validated
/// runtime is eligible, including after an interrupted installation.
public enum HarborProxyLoginPolicy {
    public static let plistName = HarborProxyAgentConstants.label + ".plist"

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    public static func isQuiescent(root: URL) -> Bool {
        let protected = ["proxy-agent-active", "mihomo-resident.json",
                         "legacy-migration.json", "active-process.json", "system-recovery.json",
                         "mihomo-upgrade-intent.json", "mihomo-upgrade-runtime.json"]
        guard !protected.contains(where: { exists(root.appendingPathComponent($0)) }) else { return false }
        let journal = root.appendingPathComponent("proxy-agent-journal.json")
        guard exists(journal) else { return true }
        guard let bytes = try? HarborProxyPrivateFile.read(journal, limit: 1_048_576),
              let doc = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              doc["version"] as? Int == HarborProxyAgentConstants.protocolVersion else { return false }
        func empty(_ value: Any?) -> Bool {
            if let a = value as? [Any] { return a.isEmpty }
            if let d = value as? [String: Any] { return d.isEmpty }
            return false
        }
        return ["ports", "routes", "engines"].allSatisfy { empty(doc[$0]) }
            && ["pendingLaunches", "pendingRestarts", "suspendedPorts"].allSatisfy {
                doc[$0] == nil || doc[$0] is NSNull || empty(doc[$0])
            }
    }

    /// A legacy job can be retired only if it is the exact service we own.
    /// Reject foreign commands, symlinks and unsigned/unrelated helpers.
    public static func legacyHelper(at plist: URL) throws -> URL {
        let bytes = try HarborProxyPrivateFile.read(plist, limit: 64 * 1024)
        guard let doc = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              doc["Label"] as? String == HarborProxyAgentConstants.label,
              let args = doc["ProgramArguments"] as? [String], args.count == 1,
              args[0].hasPrefix("/"), args[0].hasSuffix(".app/Contents/Helpers/HarborProxyAgent"),
              let services = doc["MachServices"] as? [String: Bool],
              services == [HarborProxyAgentConstants.label: true],
              doc["Program"] == nil else {
            throw HarborProxyError.invalid("旧后台服务不是可确认的 Harbor 代理，未执行迁移")
        }
        return URL(fileURLWithPath: args[0]).standardizedFileURL
    }
}
