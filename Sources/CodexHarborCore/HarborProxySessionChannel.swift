import Darwin
import Foundation

/// An app-owned helper communicates only over its inherited pair of pipes.
/// Frames are bounded and both pipe directions run off the app's main actor.
package final class HarborProxySessionChannel: @unchecked Sendable {
    package struct Frame: Codable, Sendable {
        package let id: UUID
        package let payload: Data

        package init(id: UUID, payload: Data) {
            self.id = id
            self.payload = payload
        }
    }

    private static let frameLimit = (HarborProxyAgentConstants.messageLimit * 4 / 3) + 1024
    private let input: FileHandle
    private let output: FileHandle
    private let writer = DispatchQueue(label: "com.codexharbor.proxy-session.write", qos: .utility)

    package init(input: FileHandle, output: FileHandle) throws {
        guard fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw HarborProxyAgentTransport.Failure.disconnected
        }
        self.input = input
        self.output = output
    }

    /// Keep proxy logs and child-process stdin on ordinary file descriptors.
    package static func inheritedPipes() throws -> HarborProxySessionChannel {
        func duplicatePipe(_ fd: Int32) throws -> FileHandle {
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO else {
                throw HarborProxyAgentTransport.Failure.disconnected
            }
            let duplicate = fcntl(fd, F_DUPFD_CLOEXEC, 3)
            guard duplicate >= 0 else { throw HarborProxyAgentTransport.Failure.disconnected }
            return FileHandle(fileDescriptor: duplicate, closeOnDealloc: true)
        }
        let input = try duplicatePipe(STDIN_FILENO)
        let output = try duplicatePipe(STDOUT_FILENO)
        let null = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
        guard null >= 0 else { throw HarborProxyAgentTransport.Failure.disconnected }
        defer { Darwin.close(null) }
        guard dup2(null, STDIN_FILENO) >= 0, dup2(null, STDOUT_FILENO) >= 0 else {
            throw HarborProxyAgentTransport.Failure.disconnected
        }
        return try .init(input: input, output: output)
    }

    package func frames() -> AsyncStream<Frame> {
        let stream = AsyncStream<Frame>.makeStream(bufferingPolicy: .bufferingOldest(64))
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { stream.continuation.finish() }
            do {
                while let header = try read(4) {
                    let size = header.reduce(0) { ($0 << 8) | Int($1) }
                    guard (1...Self.frameLimit).contains(size), let body = try read(size),
                          let frame = try? JSONDecoder().decode(Frame.self, from: body),
                          frame.payload.count <= HarborProxyAgentConstants.messageLimit,
                          case .enqueued = stream.continuation.yield(frame) else { return }
                }
            } catch {
                // Closing either endpoint ends this private session.
            }
        }
        return stream.stream
    }

    package func send(_ frame: Frame, onFailure: @escaping @Sendable () -> Void = {}) {
        writer.async { [self] in
            do {
                let body = try JSONEncoder().encode(frame)
                guard frame.payload.count <= HarborProxyAgentConstants.messageLimit,
                      body.count <= Self.frameLimit else { onFailure(); return }
                var length = UInt32(body.count).bigEndian
                let header = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
                try output.write(contentsOf: header)
                try output.write(contentsOf: body)
            } catch {
                onFailure()
            }
        }
    }

    package func closeWriting() {
        writer.async { [output] in try? output.close() }
    }

    private func read(_ count: Int) throws -> Data? {
        var data = Data()
        while data.count < count {
            guard let part = try input.read(upToCount: count - data.count), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }
}

@MainActor
package final class HarborProxySessionProcess {
    private let process = Process()
    private let channel: HarborProxySessionChannel
    private let onDisconnect: @MainActor () -> Void
    private var pending: [UUID: HarborProxyAgentTransport.PendingReply] = [:]
    private var disconnected = false

    package init(executable: URL, arguments: [String], onDisconnect: @escaping @MainActor () -> Void) throws {
        let requests = Pipe()
        let replies = Pipe()
        for parentEnd in [requests.fileHandleForWriting, replies.fileHandleForReading] {
            guard fcntl(parentEnd.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw HarborProxyAgentTransport.Failure.disconnected
            }
        }
        channel = try HarborProxySessionChannel(input: replies.fileHandleForReading, output: requests.fileHandleForWriting)
        self.onDisconnect = onDisconnect
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = requests
        process.standardOutput = replies
        try process.run()
        try? requests.fileHandleForReading.close()
        try? replies.fileHandleForWriting.close()
        let frames = channel.frames()
        Task { [weak self] in
            for await frame in frames {
                self?.pending.removeValue(forKey: frame.id)?.finish(.success(frame.payload))
            }
            self?.close()
        }
    }

    package func begin(_ request: Data) -> HarborProxyAgentTransport.PendingReply {
        enqueue(request).reply
    }

    package func send(_ request: Data, timeout: Duration) async throws -> Data {
        try Task.checkCancellation()
        let (id, reply) = enqueue(request)
        defer { pending.removeValue(forKey: id) }
        return try await reply.value(timeout: timeout)
    }

    package func close() {
        guard !disconnected else { return }
        disconnected = true
        channel.closeWriting()
        for reply in pending.values { reply.finish(.failure(HarborProxyAgentTransport.Failure.disconnected)) }
        pending.removeAll()
        onDisconnect()
    }

    private func enqueue(_ request: Data) -> (id: UUID, reply: HarborProxyAgentTransport.PendingReply) {
        let id = UUID()
        let reply = HarborProxyAgentTransport.PendingReply()
        guard !disconnected else {
            reply.finish(.failure(HarborProxyAgentTransport.Failure.disconnected))
            return (id, reply)
        }
        guard pending.count < 64 else {
            reply.finish(.failure(HarborProxyAgentTransport.Failure.timeout))
            return (id, reply)
        }
        pending[id] = reply
        channel.send(.init(id: id, payload: request)) { [weak self] in
            Task { @MainActor [weak self] in self?.close() }
        }
        return (id, reply)
    }
}
