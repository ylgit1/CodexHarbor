import CryptoKit
import Foundation
import Testing
import CodexHarborCore

@Suite("Proxy catalog transfer and lifecycle preferences")
struct HarborProxyCatalogTransferTests {
    @Test("Legacy preferences preserve explicit recovery intent without changing GUI behavior")
    func preferences() {
        let fresh = HarborProxyConnectionPreferences(legacyResume: nil, intended: nil, keepOnQuit: nil, hasOwnedProxy: false)
        #expect(fresh.resume && !fresh.intended && fresh.keepOnQuit && !fresh.shouldResume)
        let stopped = HarborProxyConnectionPreferences(legacyResume: true, intended: false, keepOnQuit: true, hasOwnedProxy: false)
        #expect(stopped.resume && !stopped.shouldResume)
        let disabled = HarborProxyConnectionPreferences(legacyResume: false, intended: true, keepOnQuit: true, hasOwnedProxy: true)
        #expect(!disabled.shouldResume && disabled.keepOnQuit)
        let closing = HarborProxyConnectionPreferences(legacyResume: true, intended: true, keepOnQuit: false, hasOwnedProxy: false)
        #expect(closing.shouldResume && !closing.keepOnQuit)
        let migrated = HarborProxyConnectionPreferences(legacyResume: true, intended: nil, keepOnQuit: nil, hasOwnedProxy: false)
        #expect(migrated.shouldResume)
    }

    @Test("Incomplete, oversized, out of order, expired or altered uploads are rejected")
    func invalidUploads() throws {
        let bytes = Data(repeating: 42, count: HarborProxyAgentConstants.messageLimit + 1)
        let hash = Data(SHA256.hash(data: bytes))
        let now = ContinuousClock.now
        var transfer = try HarborProxyCatalogTransfer(id: UUID(), owner: UUID(), length: bytes.count, digest: hash, now: now)
        #expect(throws: HarborProxyError.self) { try transfer.finish(now: now) }
        #expect(throws: HarborProxyError.self) { try transfer.append(offset: 1, chunk: Data([1]), now: now) }
        #expect(throws: HarborProxyError.self) { try transfer.append(offset: 0, chunk: bytes, now: now) }
        #expect(throws: HarborProxyError.self) { try transfer.append(offset: 0, chunk: Data([1]), now: now + .seconds(31)) }
        #expect(throws: HarborProxyError.self) {
            try HarborProxyCatalogTransfer(id: UUID(), owner: UUID(), length: HarborProxyCatalogTransfer.totalLimit + 1, digest: hash)
        }
        for offset in stride(from: 0, to: bytes.count, by: HarborProxyCatalogTransfer.chunkLimit) {
            let end = min(bytes.count, offset + HarborProxyCatalogTransfer.chunkLimit)
            try transfer.append(offset: offset, chunk: Data(repeating: 0, count: end - offset), now: now)
        }
        #expect(throws: HarborProxyError.self) { try transfer.finish(now: now) }
    }
}
