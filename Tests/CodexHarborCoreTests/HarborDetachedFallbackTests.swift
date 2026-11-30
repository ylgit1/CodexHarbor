import Foundation
import Darwin
import Testing
import CodexHarborCore
@testable import HarborProxyRuntime

@Suite("Legacy automatic fallback is disabled")
@MainActor
struct HarborDetachedFallbackTests {
    @Test("Legacy grants are decoded but rejected by the authenticated Agent")
    func retiredGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("harbor-no-fallback-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let a = HarborProxyNode(id: "a", name: "a", protocolName: "vless",
            host: "example.invalid", port: 443, credential: "fixture")
        var b = a
        b.id = "b"
        let evidence = HarborProxyNetworkEvidence(kind: .residential, isp: nil,
            confidence: .singleSource, countryCode: "US", observedIP: "192.0.2.1")
        let grant = HarborDetachedFallbackGrant(primaryID: UUID(), sourceNode: a,
            sourceEvidence: evidence, candidates: [b])
        let request = HarborProxyAgentRequest(.grantDetachedFallback(grant))
        let restored = try JSONDecoder().decode(HarborProxyAgentRequest.self, from: JSONEncoder().encode(request))
        let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false })
        await runtime.start()
        let reply = await runtime.handle(restored, peerPID: getpid())
        #expect(reply.errorCode != nil)
        let revoke = await runtime.handle(.init(.grantDetachedFallback(nil)), peerPID: getpid())
        #expect(revoke.errorCode == nil)
        let snapshot = await runtime.handle(.init(.inspect), peerPID: getpid()).snapshot
        #expect(snapshot?.engines.isEmpty == true && snapshot?.gateways.isEmpty == true)
        runtime.releaseListenersForTesting()
    }

    @Test("Switch mode is persisted as an independent preference")
    func switchMode() throws {
        for mode in HarborProxySwitchMode.allCases {
            #expect(try JSONDecoder().decode(HarborProxySwitchMode.self,
                from: JSONEncoder().encode(mode)) == mode)
        }
    }
}
