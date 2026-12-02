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

    package enum HelperRefresh: String {
        case current, deferred, reloaded
    }

    private struct LoadedHelper: Equatable {
        let program: String?
        let plist: String?
        let pid: pid_t?
    }

    private static func loadedHelper(target: String) async throws -> LoadedHelper? {
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")
        let result = try await HarborProxyCommand.run(launchctl, arguments: ["print", target],
                                                      timeout: 3, outputLimit: 65_536)
        guard result.status == 0 else { return nil }
        var fields: [String: String] = [:]
        for line in String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t"),
                  let separator = line.range(of: " = ") else { continue }
            fields[String(line[line.index(after: line.startIndex)..<separator.lowerBound])] =
                String(line[separator.upperBound...])
        }
        func path(_ key: String) -> String? {
            guard let value = fields[key], value.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: value).standardizedFileURL.path
        }
        return LoadedHelper(program: path("program"), plist: path("path"), pid: fields["pid"].flatMap(pid_t.init))
    }

    package static func runningHelperPID(target: String) async throws -> pid_t? {
        try await loadedHelper(target: target)?.pid
    }

    /// Refresh an owned, idle job before any RPC. Preserve the registration
    /// so launchd opens the verified replacement on the next connection.
    @MainActor
    package static func refreshStaleHelper(target: String, legacyPlist: URL?, helper: URL, root: URL,
                                           mayReload: () -> Bool) async throws -> HelperRefresh {
        guard let loaded = try await loadedHelper(target: target) else { return .current }
        guard let pid = loaded.pid, pid > 1 else { return .current }
        if try HarborAgentSigningRequirement.runningPeerMatchesBundle(pid: pid, at: helper,
                                                                      identifier: HarborProxyAgentConstants.label) {
            return .current
        }
        guard loaded.program == helper.standardizedFileURL.path,
              legacyPlist.map({ loaded.plist == $0.standardizedFileURL.path }) ?? true else {
            throw HarborProxyError.invalid("后台代理助手来自另一份安装，请从已安装的 Codex Harbor 打开")
        }
        guard isQuiescent(root: root), mayReload() else { return .deferred }
        guard try await loadedHelper(target: target) == loaded, isQuiescent(root: root), mayReload() else {
            return .deferred
        }
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")
        let result = try await HarborProxyCommand.run(launchctl, arguments: ["kill", "SIGTERM", target],
                                                      timeout: 4, outputLimit: 0)
        guard result.status == 0 else {
            throw HarborProxyError.invalid("无法重新加载已停止转发的后台代理助手")
        }
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let updated = try await loadedHelper(target: target),
               updated.program == loaded.program, updated.plist == loaded.plist, updated.pid != pid {
                return .reloaded
            }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw HarborProxyError.invalid("旧版后台代理助手尚未退出，请稍后重试")
    }
}
