import Darwin
import Foundation
import Testing
import CodexHarborCore
@testable import HarborProxyRuntime

@Suite("Resident runtime recovery", .serialized)
@MainActor
struct HarborResidentRecoveryTests {
    private enum FixtureError: Error { case missingBinary, noPort, runtime(String) }

    @Test("A second proxy owner waits for the original runtime lease")
    func runtimeLeaseHandoff() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-proxy-lease-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let owner = try #require(try HarborProxyRuntimeLease.acquire(root: root))
        let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false }, applicationSession: true)
        await runtime.start()
        let busy = await runtime.handle(.init(.inspect), peerPID: getpid())
        #expect(busy.errorCode == "RUNTIME_ALREADY_OWNED")
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("proxy-agent-journal.json").path))
        try owner.close()
        let ready = await runtime.handle(.init(.inspect), peerPID: getpid())
        #expect(ready.errorCode == nil)
        #expect(ready.snapshot?.mihomoResident == nil)
    }

    private func freePair(_ range: ClosedRange<Int>) throws -> Int {
        for port in stride(from: range.lowerBound, through: range.upperBound, by: 2).shuffled() {
            if !HarborLoopbackTCP.isListening(port) && !HarborLoopbackTCP.isListening(port + 1) {
                return port
            }
        }
        throw FixtureError.noPort
    }

    private func call(_ runtime: HarborProxyAgentRuntime, _ command: HarborProxyAgentCommand) async throws -> HarborProxyAgentSnapshot {
        let reply = await runtime.handle(.init(command), peerPID: getpid())
        if let error = reply.errorCode { throw FixtureError.runtime(error) }
        return try #require(reply.snapshot)
    }

    @Test("Legacy Xray engine requests fail closed without starting a process")
    func rejectsLegacyEngine() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-reject-xray-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in true })
        defer {
            runtime.releaseListenersForTesting()
            try? fm.removeItem(at: root)
        }
        await runtime.start()
        let port = try freePair(18200...19398)
        let request = HarborProxyAgentCommand.startEngine(id: UUID(), kind: .xray,
            port: port, configuration: Data("{}".utf8), dependencies: [])
        let rejected = await runtime.handle(.init(request), peerPID: getpid())
        #expect(rejected.errorCode != nil)
        let state = try await call(runtime, .inspect)
        #expect(state.engines.isEmpty)
        #expect(!HarborLoopbackTCP.isListening(port))
        #expect(!HarborLoopbackTCP.isListening(port + 1))
    }

    @Test("Corrupt journal fails closed without deleting the evidence")
    func damagedJournal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-resident-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("proxy-agent-journal.json")
        let broken = Data("not-json".utf8)
        try broken.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in true })
        await runtime.start()
        let reply = await runtime.handle(.init(.inspect), peerPID: getpid())
        #expect(reply.errorCode == "JOURNAL_RECOVERY_FAILED")
        #expect(reply.snapshot?.gateways.isEmpty == true)
        #expect(try Data(contentsOf: path) == broken)
    }

    @Test("Application quit can fall back to the existing legacy cleanup")
    func legacyQuitFallback() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("harbor-legacy-quit-\(UUID())")
        let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false })
        defer {
            runtime.releaseListenersForTesting()
            try? fm.removeItem(at: root)
        }
        await runtime.start()
        let port = try freePair(35992...36190)
        let controller = UUID()
        let opened = await runtime.handle(.init(.openGateway(port: port)), peerPID: getpid(), sessionID: controller)
        try #require(opened.errorCode == nil)
        let quit = await runtime.handle(.init(.finishApplicationQuit), peerPID: getpid(), sessionID: controller)
        #expect(quit.errorCode == "LEGACY_RUNTIME_ACTIVE")
        let stopped = await runtime.handle(.init(.stopGateway(port: port)), peerPID: getpid(), sessionID: controller)
        #expect(stopped.errorCode == nil)
        #expect(!HarborLoopbackTCP.isListening(port))
    }
}
