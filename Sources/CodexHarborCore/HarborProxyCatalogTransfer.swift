import CryptoKit
import Foundation

/// One bounded in-memory upload over authenticated XPC. No credentials are
/// written to disk while incomplete. Only start/update commands can commit.
package struct HarborProxyCatalogTransfer {
    package static let chunkLimit = 512 * 1024
    package static let totalLimit = 24 * 1024 * 1024
    package let id: UUID
    package let owner: UUID
    private let length: Int
    private let digest: Data
    private let started: ContinuousClock.Instant
    private var lastActivity: ContinuousClock.Instant
    private var buffer = Data()

    package init(id: UUID, owner: UUID, length: Int, digest: Data,
                 now: ContinuousClock.Instant = .now) throws {
        guard length > HarborProxyAgentConstants.messageLimit, length <= Self.totalLimit,
              digest.count == 32 else { throw Self.invalid() }
        self.id = id
        self.owner = owner
        self.length = length
        self.digest = digest
        started = now
        lastActivity = now
    }

    package func expired(now: ContinuousClock.Instant = .now) -> Bool {
        now - lastActivity >= .seconds(30) || now - started >= .seconds(120)
    }

    package mutating func append(offset: Int, chunk: Data,
                                now: ContinuousClock.Instant = .now) throws {
        guard !expired(now: now), offset == buffer.count, !chunk.isEmpty,
              chunk.count <= Self.chunkLimit, chunk.count <= length - buffer.count else { throw Self.invalid() }
        buffer.append(chunk)
        lastActivity = now
    }

    package func finish(now: ContinuousClock.Instant = .now) throws -> HarborProxyAgentCommand {
        guard !expired(now: now), buffer.count == length,
              Data(SHA256.hash(data: buffer)) == digest,
              let request = try? JSONDecoder().decode(HarborProxyAgentRequest.self, from: buffer),
              request.version == HarborProxyAgentConstants.protocolVersion else { throw Self.invalid() }
        switch request.command {
        case .startMihomoResident(let nodes, _, _, _, _, _, _, _, _, _, _, _), .updateMihomoResident(let nodes, _):
            guard nodes.count <= 10_000, !nodes.isEmpty,
                  Set(nodes.map(\.id)).count == nodes.count,
                  nodes.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 256 }) else { throw Self.invalid() }
            return request.command
        default: throw Self.invalid()
        }
    }

    private static func invalid() -> HarborProxyError { .invalid("节点目录传输不完整或超出限制") }
}
