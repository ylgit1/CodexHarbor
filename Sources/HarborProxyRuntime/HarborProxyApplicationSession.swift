import CodexHarborCore
import Foundation

extension HarborProxyAgentRuntime {
    /// EOF also requests cleanup. It covers force quit and the case in which the
    /// app closes after handing off its quit request but before receiving a reply.
    @MainActor
    package func serveApplicationSession(_ channel: HarborProxySessionChannel, peerPID: Int32) async {
        let startup = Task { await start() }
        let sessionID = UUID()
        var requestsInFlight = 0
        for await frame in channel.frames() {
            guard requestsInFlight < 64,
                  let request = try? JSONDecoder().decode(HarborProxyAgentRequest.self, from: frame.payload) else {
                sendSessionReply(.init(errorCode: "INVALID_REQUEST"), to: frame.id, over: channel)
                continue
            }
            requestsInFlight += 1
            Task {
                defer { requestsInFlight -= 1 }
                let reply = await handle(request, peerPID: peerPID, sessionID: sessionID)
                sendSessionReply(reply, to: frame.id, over: channel)
            }
        }
        await startup.value
        _ = await handle(.init(.finishApplicationQuit), peerPID: peerPID, sessionID: sessionID)
    }

    private func sendSessionReply(_ reply: HarborProxyAgentReply, to id: UUID, over channel: HarborProxySessionChannel) {
        guard let payload = try? JSONEncoder().encode(reply) else { return }
        channel.send(.init(id: id, payload: payload))
    }
}
