import Foundation

package enum HarborProxyAgentTransport {
    package enum Failure: LocalizedError {
        case disconnected, timeout

        package var errorDescription: String? {
            switch self {
            case .disconnected: "代理服务控制连接已断开"
            case .timeout: "代理服务控制请求超时，需重新核对运行状态"
            }
        }
    }

    private final class ReplyGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, any Error>?
        private var result: Result<Data, any Error>?

        func attach(_ value: CheckedContinuation<Data, any Error>) {
            let early = lock.withLock { () -> Result<Data, any Error>? in
                if let result { return result }
                continuation = value
                return nil
            }
            if let early { value.resume(with: early) }
        }

        func finish(_ value: Result<Data, any Error>) {
            let target = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
                guard result == nil else { return nil }
                result = value
                defer { continuation = nil }
                return continuation
            }
            target?.resume(with: value)
        }
    }

    @MainActor
    package static func send(_ request: Data, over connection: NSXPCConnection,
                             timeout: Duration = .seconds(15)) async throws -> Data {
        let gate = ReplyGate()
        // Foundation calls these on an XPC queue. An inferred MainActor
        // closure traps in Swift 6 before it can report an unavailable agent.
        let rejected: @Sendable (any Error) -> Void = { _ in gate.finish(.failure(Failure.disconnected)) }
        let received: @Sendable (Data) -> Void = { gate.finish(.success($0)) }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            gate.finish(.failure(Failure.timeout))
        }
        defer { deadline.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                gate.attach(continuation)
                guard !Task.isCancelled else { return }
                guard let proxy = connection.remoteObjectProxyWithErrorHandler(rejected) as? HarborProxyAgentRPC else {
                    gate.finish(.failure(Failure.disconnected))
                    return
                }
                proxy.perform(request, reply: received)
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }
}
