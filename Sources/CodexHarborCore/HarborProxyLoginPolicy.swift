import Foundation
import Darwin
import ServiceManagement

/// Retires the former launchd service. The current proxy runs in an application session.
public enum HarborProxyLoginPolicy {
    public static let plistName = HarborProxyAgentConstants.label + ".plist"
    package static let helperPath = "Contents/Helpers/HarborProxyAgent"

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

    /// Use the exact legacy label, agent executable and Mach service declaration.
    public static func legacyHelper(at plist: URL) throws -> URL {
        let bytes = try HarborProxyPrivateFile.read(plist, limit: 64 * 1024)
        guard let doc = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              doc["Label"] as? String == HarborProxyAgentConstants.label,
              let args = doc["ProgramArguments"] as? [String], args.count == 1,
              args[0].hasPrefix("/"), args[0].hasSuffix(".app/Contents/Helpers/HarborProxyAgent"),
              let services = doc["MachServices"] as? [String: Bool],
              services == [HarborProxyAgentConstants.label: true],
              doc["Program"] == nil else {
            throw HarborProxyError.invalid("无法确认旧后台服务的归属")
        }
        return URL(fileURLWithPath: args[0]).standardizedFileURL
    }

    private struct LoadedHelper: Equatable {
        let program: URL
        let plist: URL
        let pid: pid_t?
    }

    private static func loadedHelper(_ result: HarborProxyCommand.Output) throws -> LoadedHelper? {
        if result.status == 113 { return nil } // launchctl could not find the specified service
        guard result.status == 0 else { throw HarborProxyError.invalid("无法读取旧代理后台任务") }
        var fields: [String: String] = [:]
        for line in String(decoding: result.data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t"),
                  let separator = line.range(of: " = ") else { continue }
            fields[String(line[line.index(after: line.startIndex)..<separator.lowerBound])] =
                String(line[separator.upperBound...])
        }
        func path(_ key: String) -> URL? {
            guard let value = fields[key], value.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: value).standardizedFileURL
        }
        let pid = fields["pid"].flatMap(pid_t.init)
        guard fields["type"] == "LaunchAgent", let program = path("program"), let plist = path("path"),
              fields["pid"] == nil || (pid ?? 0) > 1 else {
            throw HarborProxyError.invalid("无法确认旧代理后台任务的程序和配置文件")
        }
        return LoadedHelper(program: program, plist: plist, pid: pid)
    }

    @MainActor
    package static func retireOldService(appBundle: URL, httpPort: Int) async throws {
        let defaults = UserDefaults.standard
        let oldRegistrationKey = "networkProxySMAppServiceChosen"
        let legacyPlist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/" + plistName)
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")
        let wasRegistered = defaults.bool(forKey: oldRegistrationKey)
            && isBundledServiceRegistered()
        try await retireOldService(
            appBundle: appBundle, legacyPlist: legacyPlist,
            target: "gui/\(getuid())/\(HarborProxyAgentConstants.label)", bundledRegistration: wasRegistered
        ) { arguments in
            try await HarborProxyCommand.run(launchctl, arguments: arguments, timeout: 3, outputLimit: 65_536)
        } restoreNetwork: {
            let portList = try await Task.detached(priority: .utility) {
                try listenerPorts(root: HarborProxyAgentConstants.root, httpPort: httpPort)
            }.value
            if HarborSystemProxy.hasBackup { try await HarborSystemProxy.restore() }
            let stillReferenced = await Task.detached(priority: .utility) {
                portList.contains(where: HarborSystemProxy.referencesListener)
            }.value
            guard !stillReferenced else {
                throw HarborProxyError.invalid("系统代理仍指向旧入口，无法关闭旧代理服务")
            }
        } unregisterBundledService: {
            // The plist was removed from the new package. If macOS still
            // knows the service, request removal of that exact registration.
            if isBundledServiceRegistered() {
                try await SMAppService.agent(plistName: plistName).unregister()
            }
        }
        defaults.removeObject(forKey: oldRegistrationKey)
    }

    private static func isBundledServiceRegistered() -> Bool {
        let status = SMAppService.agent(plistName: plistName).status
        return status == .enabled || status == .requiresApproval
    }

    @MainActor
    package static func retireOldService(
        appBundle: URL, legacyPlist: URL, target: String, bundledRegistration: Bool = false,
        launchctl: ([String]) async throws -> HarborProxyCommand.Output,
        restoreNetwork: () async throws -> Void,
        unregisterBundledService: () async throws -> Void
    ) async throws {
        let bundle = appBundle.standardizedFileURL
        let legacyPlist = legacyPlist.standardizedFileURL
        let declared = try exists(legacyPlist) ? legacyHelper(at: legacyPlist) : nil
        let loaded = try await loadedHelper(launchctl(["print", target]))
        let declaredHelper = bundle.appendingPathComponent(helperPath)
        let installedHelper = URL(fileURLWithPath: "/Applications/Codex Harbor.app")
            .appendingPathComponent(helperPath)
        if let declared, declared != declaredHelper && declared != installedHelper {
            throw HarborProxyError.invalid("旧代理指向另一应用路径，无法安全清理")
        }
        var oldProcess: HarborProcessIdentity?
        var isBundled = false
        if let loaded {
            let bundledPlist = bundle.appendingPathComponent("Contents/Library/LaunchAgents/" + plistName)
            isBundled = loaded.plist == bundledPlist && loaded.program == declaredHelper
            let isLegacy = loaded.plist == legacyPlist &&
                (declared.map { $0 == loaded.program } ??
                    (loaded.program == declaredHelper || loaded.program == installedHelper))
            guard isLegacy || isBundled else {
                throw HarborProxyError.invalid("无法确认旧代理后台任务由 Codex Harbor 安装")
            }
            if let pid = loaded.pid {
                if let identity = HarborProcessIdentity.capture(pid: pid) {
                    // An in-place app replacement moves the old executable
                    // while launchd still reports the original program path.
                    if !identity.matchesExecutable(at: loaded.program) {
                        do {
                            try await Task.detached(priority: .utility) {
                                try HarborAgentSigningRequirement.verifyRunningPeer(
                                    pid, identifier: HarborProxyAgentConstants.label)
                            }.value
                        } catch {
                            throw HarborProxyError.invalid("无法验证被替换的旧代理进程")
                        }
                        guard identity.isCurrent else {
                            throw HarborProxyError.invalid("旧代理进程身份已变化，请重试启动")
                        }
                    }
                    oldProcess = identity
                } else if Darwin.kill(pid, 0) == 0 || errno != ESRCH {
                    throw HarborProxyError.invalid("旧代理进程身份已变化，请重试启动")
                }
            }
            try await restoreNetwork()
        }
        if loaded != nil || bundledRegistration {
            try Task.checkCancellation()
            var current = try await loadedHelper(launchctl(["print", target]))
            guard current == nil || current == loaded else {
                throw HarborProxyError.invalid("旧代理后台任务已变化，请重试启动")
            }
            if isBundled || bundledRegistration {
                try await unregisterBundledService()
                current = try await loadedHelper(launchctl(["print", target]))
            }
            if let current {
                guard current == loaded else {
                    throw HarborProxyError.invalid("旧代理后台任务已变化，请重试启动")
                }
                let removed = try await launchctl(["bootout", target])
                guard removed.status == 0 || removed.status == 113,
                      try await loadedHelper(launchctl(["print", target])) == nil else {
                    throw HarborProxyError.invalid("旧代理后台任务尚未关闭")
                }
            }
            if let oldProcess {
                let deadline = ContinuousClock.now + .seconds(2)
                while oldProcess.isCurrent {
                    guard ContinuousClock.now < deadline else {
                        throw HarborProxyError.invalid("旧代理进程尚未退出")
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        if let declared, exists(legacyPlist) {
            guard try legacyHelper(at: legacyPlist) == declared else {
                throw HarborProxyError.invalid("旧代理登记文件已变化，请重试启动")
            }
            try FileManager.default.removeItem(at: legacyPlist)
        }
    }

    package static func listenerPorts(root: URL, httpPort: Int) throws -> Set<Int> {
        struct AgentPorts: Decodable {
            let version: Int
            let ports: Set<Int>
        }
        struct ResidentPort: Decodable { let httpPort: Int }
        var ports: Set<Int> = [httpPort, HarborProxyPortPolicy.defaultHTTPPort]
        let agent = root.appendingPathComponent("proxy-agent-journal.json")
        if exists(agent) {
            let record = try JSONDecoder().decode(AgentPorts.self,
                from: HarborProxyPrivateFile.read(agent, limit: 1_048_576))
            guard record.version == HarborProxyAgentConstants.protocolVersion, record.ports.count <= 2 else {
                throw HarborProxyError.invalid("无法确认旧代理运行记录中的本地端口")
            }
            ports.formUnion(record.ports)
        }
        let resident = root.appendingPathComponent("mihomo-resident.json")
        if exists(resident) {
            let record = try JSONDecoder().decode(ResidentPort.self,
                from: HarborProxyPrivateFile.read(resident, limit: HarborProxyCatalogTransfer.totalLimit))
            ports.insert(record.httpPort)
        }
        guard ports.allSatisfy({ (1024...65534).contains($0) }) else {
            throw HarborProxyError.invalid("旧代理运行记录中存在无效端口")
        }
        return ports
    }
}
