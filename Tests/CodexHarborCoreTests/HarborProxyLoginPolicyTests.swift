import Foundation
import Testing
import CodexHarborCore

@Suite("Proxy login migration safety")
struct HarborProxyLoginPolicyTests {
    @Test("Migration refuses active, malformed, and symbolic-link recovery records")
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

    @Test("Legacy migration accepts only the matching helper declaration")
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

    @Test("Bundled login agent preserves one Mach service without a root daemon")
    func packagedPlist() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Resources/" + HarborProxyLoginPolicy.plistName)
        let doc = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        #expect(doc["Label"] as? String == HarborProxyAgentConstants.label)
        #expect(doc["BundleProgram"] as? String == "Contents/Helpers/HarborProxyAgent")
        #expect(doc["ProgramArguments"] == nil)
        #expect(doc["UserName"] == nil)
        #expect(doc["ProcessType"] as? String == "Standard")
        #expect(doc["RunAtLoad"] as? Bool == true)
        #expect((doc["KeepAlive"] as? [String: Bool]) == ["SuccessfulExit": false])
        #expect((doc["MachServices"] as? [String: Bool]) == [HarborProxyAgentConstants.label: true])
    }
}
