import Foundation
import Testing
@testable import CodexHarborCore

struct HarborProxyAgentTransportTests {
    @Test("App-owned control sends a full-size request through inherited pipes")
    @MainActor
    func applicationSessionPipe() async throws {
        let process = try HarborProxySessionProcess(executable: URL(fileURLWithPath: "/bin/cat"), arguments: []) {}
        defer { process.close() }
        let data = Data(repeating: 0x41, count: HarborProxyAgentConstants.messageLimit)
        let reply = try await process.send(data, timeout: .seconds(5))
        #expect(reply == data)
    }

    private final class RejectingDelegate: NSObject, NSXPCListenerDelegate {
        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            false
        }
    }

    @Test("An unavailable XPC service reports its error safely from the XPC queue")
    @MainActor
    func rejectsConnectionWithoutAnActorTrap() async throws {
        let listener = NSXPCListener.anonymous()
        let delegate = RejectingDelegate()
        listener.delegate = delegate
        listener.resume()
        let client = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client.remoteObjectInterface = NSXPCInterface(with: HarborProxyAgentRPC.self)
        client.resume()
        defer {
            client.invalidate()
            listener.invalidate()
            withExtendedLifetime(delegate) {}
        }

        do {
            _ = try await HarborProxyAgentTransport.send(Data(), over: client, timeout: .seconds(4))
            Issue.record("A rejected XPC connection must not return a reply.")
        } catch HarborProxyAgentTransport.Failure.disconnected {
            // The old implementation trapped before delivering this error.
        }
    }
}
