import Darwin
import Foundation
import Testing
@testable import CodexHarborCore

@Suite("Retiring the former proxy login service")
struct HarborProxyLoginPolicyTests {
    @Test("Active, malformed, and symbolic-link recovery records are not idle")
    func quiescence() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-login-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        #expect(HarborProxyLoginPolicy.isQuiescent(root: root))
        let journal = root.appendingPathComponent("proxy-agent-journal.json")
        let empty: [String: Any] = ["version": 1, "ports": [], "routes": [:], "engines": [], "pendingRestarts": []]
        try HarborProxyPrivateFile.write(JSONSerialization.data(withJSONObject: empty), to: journal)
        #expect(HarborProxyLoginPolicy.isQuiescent(root: root))
        for marker in ["proxy-agent-active", "mihomo-resident.json", "legacy-migration.json",
                       "active-process.json", "system-recovery.json"] {
            let file = root.appendingPathComponent(marker)
            try fm.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("missing"))
            #expect(!HarborProxyLoginPolicy.isQuiescent(root: root))
            try fm.removeItem(at: file)
        }
        for field in ["ports", "routes", "engines", "pendingLaunches", "pendingRestarts", "suspendedPorts"] {
            var busy = empty
            busy[field] = [1]
            try HarborProxyPrivateFile.replace(JSONSerialization.data(withJSONObject: busy), at: journal)
            #expect(!HarborProxyLoginPolicy.isQuiescent(root: root))
        }
        try HarborProxyPrivateFile.replace(Data("invalid".utf8), at: journal)
        #expect(!HarborProxyLoginPolicy.isQuiescent(root: root))
        try fm.removeItem(at: journal)
        try fm.createSymbolicLink(at: journal, withDestinationURL: root.appendingPathComponent("missing"))
        #expect(!HarborProxyLoginPolicy.isQuiescent(root: root))
    }

    @Test("Retirement accepts only the matching helper declaration")
    func legacyIdentity() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-legacy-plist-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("legacy.plist")
        let helper = "/Applications/Codex Harbor.app/Contents/Helpers/HarborProxyAgent"
        let label = HarborProxyAgentConstants.label
        let valid: [String: Any] = ["Label": label, "ProgramArguments": [helper],
                                    "MachServices": [label: true], "RunAtLoad": false]
        func bytes(_ doc: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: doc, format: .xml, options: 0)
        }
        try HarborProxyPrivateFile.write(bytes(valid), to: file)
        #expect(try HarborProxyLoginPolicy.legacyHelper(at: file).path == helper)
        for (field, value) in [("Label", "other"), ("ProgramArguments", ["/bin/sh"]),
                               ("MachServices", ["other": true]), ("Program", "/bin/sh")] as [(String, Any)] {
            var invalid = valid
            invalid[field] = value
            try HarborProxyPrivateFile.replace(bytes(invalid), at: file)
            #expect(throws: HarborProxyError.self) { try HarborProxyLoginPolicy.legacyHelper(at: file) }
        }
    }

    @Test("A FIFO in place of the login plist is rejected without waiting for a writer")
    func rejectsNamedPipe() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-login-fifo-\(UUID())")
        try #require(mkfifo(file.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(throws: HarborProxyError.self) { try HarborProxyLoginPolicy.legacyHelper(at: file) }
    }

    @MainActor
    @Test("An owned job is closed after restoring the system proxy, then its plist is removed")
    func retireOwnedJob() async throws {
        let fixture = try RetirementFixture()
        defer { fixture.cleanUp() }
        try await fixture.retire()
        #expect(fixture.actions == ["restore", "bootout"])
        #expect(!FileManager.default.fileExists(atPath: fixture.plist.path))
        try await fixture.retire()
        #expect(fixture.actions == ["restore", "bootout"])
    }

    @MainActor
    @Test("A failed system proxy restoration leaves the running job and its plist intact")
    func preserveReferencedJob() async throws {
        let fixture = try RetirementFixture()
        defer { fixture.cleanUp() }
        fixture.restorationFails = true
        await #expect(throws: HarborProxyError.self) { try await fixture.retire() }
        #expect(fixture.actions == ["restore"])
        #expect(fixture.loaded)
        #expect(FileManager.default.fileExists(atPath: fixture.plist.path))
    }

    @MainActor
    @Test("A foreign program using the former label is left alone")
    func leaveForeignProgram() async throws {
        let fixture = try RetirementFixture()
        defer { fixture.cleanUp() }
        fixture.program = "/bin/sleep"
        await #expect(throws: HarborProxyError.self) { try await fixture.retire() }
        #expect(fixture.actions.isEmpty)
        #expect(fixture.loaded)
        #expect(FileManager.default.fileExists(atPath: fixture.plist.path))
    }

    @MainActor
    @Test("An unloaded legacy declaration is removed without changing network settings")
    func removeDormantDeclaration() async throws {
        let fixture = try RetirementFixture()
        defer { fixture.cleanUp() }
        fixture.loaded = false
        try await fixture.retire()
        #expect(fixture.actions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.plist.path))
    }

    @MainActor
    @Test("An earlier bundled registration is unregistered after restoring the system proxy")
    func unregisterBundledJob() async throws {
        let fixture = try RetirementFixture()
        defer { fixture.cleanUp() }
        try FileManager.default.removeItem(at: fixture.plist)
        fixture.loadedPlist = fixture.app.appendingPathComponent("Contents/Library/LaunchAgents/" +
            HarborProxyLoginPolicy.plistName)
        try await fixture.retire()
        #expect(fixture.actions == ["restore", "unregister"])
        #expect(!fixture.loaded)
    }

    @Test("Retirement checks both previously recorded and current HTTP ports")
    func recordedListenerPorts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-retire-ports-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try HarborProxyPrivateFile.write(Data(#"{"version":1,"ports":[18100,18120]}"#.utf8),
                                        to: root.appendingPathComponent("proxy-agent-journal.json"))
        try HarborProxyPrivateFile.write(Data(#"{"httpPort":18140}"#.utf8),
                                        to: root.appendingPathComponent("mihomo-resident.json"))
        #expect(try HarborProxyLoginPolicy.listenerPorts(root: root, httpPort: 18160) ==
            [HarborProxyPortPolicy.defaultHTTPPort, 18100, 18120, 18140, 18160])
    }

    @MainActor
    private final class RetirementFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-retire-\(UUID())")
        let app: URL
        let plist: URL
        var loadedPlist: URL
        var program: String
        var loaded = true
        var restorationFails = false
        var actions: [String] = []

        init() throws {
            app = root.appendingPathComponent("Codex Harbor.app")
            plist = root.appendingPathComponent(HarborProxyLoginPolicy.plistName)
            loadedPlist = plist
            program = app.appendingPathComponent(HarborProxyLoginPolicy.helperPath).path
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let label = HarborProxyAgentConstants.label
            let declaration: [String: Any] = ["Label": label, "ProgramArguments": [program],
                                               "MachServices": [label: true]]
            try HarborProxyPrivateFile.write(
                PropertyListSerialization.data(fromPropertyList: declaration, format: .xml, options: 0), to: plist)
        }

        func retire() async throws {
            try await HarborProxyLoginPolicy.retireOldService(appBundle: app, legacyPlist: plist, target: "fixture") {
                arguments in
                if arguments == ["bootout", "fixture"] {
                    self.actions.append("bootout")
                    self.loaded = false
                    return .init(status: 0, data: Data())
                }
                #expect(arguments == ["print", "fixture"])
                guard self.loaded else { return .init(status: 113, data: Data()) }
                let description = "\ttype = LaunchAgent\n\tprogram = \(self.program)\n\tpath = \(self.loadedPlist.path)\n"
                return .init(status: 0, data: Data(description.utf8))
            } restoreNetwork: {
                self.actions.append("restore")
                if self.restorationFails { throw HarborProxyError.invalid("fixture") }
            } unregisterBundledService: {
                self.actions.append("unregister")
                self.loaded = false
            }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }
}
