import Foundation

/// A single writer for a resident Selector. Actor isolation alone does not
/// serialize asynchronous HTTP requests; the drain owns the entire PUT/GET
/// sequence. A superseded request can never publish a stale UI selection.
public actor HarborMihomoSelectionQueue {
    public enum Result: Equatable, Sendable {
        case selected(String)
        case superseded
        case failed(actual: String?)
    }

    private struct Request {
        let name: String
        let closeOld: Bool
        let continuation: CheckedContinuation<Result, Never>
    }

    private let read: @Sendable () async throws -> String
    private let write: @Sendable (String) async throws -> Void
    private let close: @Sendable (String, Date) async throws -> Void
    private var pending: Request?
    private var draining = false
    private var needsCleanup = false
    private var pendingCleanup: (name: String, cutoff: Date)?
    private var cleaning = false

    public init(controller: HarborMihomoController) {
        read = { try await controller.selected() }
        write = { try await controller.select($0) }
        close = { try await controller.closeSelectedConnections(excluding: $0, startedBefore: $1) }
    }

    package init(read: @escaping @Sendable () async throws -> String,
                 write: @escaping @Sendable (String) async throws -> Void,
                 close: @escaping @Sendable (String, Date) async throws -> Void) {
        self.read = read
        self.write = write
        self.close = close
    }

    package func scheduleCleanup(excluding name: String) {
        pendingCleanup = (name, .now)
        guard !cleaning else { return }
        cleaning = true
        Task { await drainCleanups() }
    }

    private func drainCleanups() async {
        while let cleanup = pendingCleanup {
            pendingCleanup = nil
            do { try await close(cleanup.name, cleanup.cutoff) }
            catch { NSLog("HarborProxy: old connections could not all be closed") }
        }
        cleaning = false
    }

    public func submit(_ name: String, closeOld: Bool = true) async -> Result {
        await withCheckedContinuation { continuation in
            pending?.continuation.resume(returning: .superseded)
            pending = Request(name: name, closeOld: closeOld, continuation: continuation)
            guard !draining else { return }
            draining = true
            // Do not cancel an in-flight PUT when the submitting UI task
            // disappears: the kernel might already have applied the change.
            Task { await drain() }
        }
    }

    private func drain() async {
        while let request = pending {
            pending = nil
            let result = await perform(request)
            request.continuation.resume(returning: pending == nil ? result : .superseded)
        }
        draining = false
    }

    private func perform(_ request: Request) async -> Result {
        do {
            let current = try await read()
            guard pending == nil else { return .superseded }
            if current != request.name {
                needsCleanup = true
                try await write(request.name)
                let actual = try await read()
                guard actual == request.name else { return .failed(actual: actual) }
            }
            guard pending == nil else { return .superseded }
            if request.closeOld && needsCleanup {
                needsCleanup = false
                scheduleCleanup(excluding: request.name)
            }
            return .selected(request.name)
        } catch {
            // An interrupted or failed PUT does not prove that the previous
            // choice remains active. Reconcile rather than claim success.
            return .failed(actual: try? await read())
        }
    }
}
