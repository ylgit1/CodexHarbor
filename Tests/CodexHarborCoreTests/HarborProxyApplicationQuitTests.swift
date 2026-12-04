import Foundation
import Testing
import CodexHarborCore

@Suite("Application quit deadline")
@MainActor
struct HarborProxyApplicationQuitTests {
    @Test("A stalled cleanup cannot veto termination or send a second reply later")
    func stalledCleanup() async {
        let quit = HarborProxyApplicationQuit()
        let blocker = AsyncStream<Void>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let outcomes = AsyncStream<Bool>.makeStream()
        var replies = 0
        var cleanupFinished = false

        quit.begin(timeout: .milliseconds(75)) {
            for await _ in blocker.stream {}
            cleanupFinished = true
            finished.continuation.yield(())
        } reply: { timedOut in
            replies += 1
            outcomes.continuation.yield(timedOut)
        }
        quit.begin(timeout: .zero) { Issue.record("Repeated quit started a second cleanup") }
            reply: { _ in Issue.record("Repeated quit produced another reply") }

        var result = outcomes.stream.makeAsyncIterator()
        #expect(await result.next() == true)
        #expect(!cleanupFinished)
        blocker.continuation.finish()
        var completed = finished.stream.makeAsyncIterator()
        _ = await completed.next()
        #expect(cleanupFinished)
        #expect(replies == 1)
    }

    @Test("A completed cleanup replies without waiting for the deadline")
    func completedCleanup() async {
        let quit = HarborProxyApplicationQuit()
        let outcomes = AsyncStream<Bool>.makeStream()
        quit.begin(timeout: .seconds(1)) {} reply: { outcomes.continuation.yield($0) }
        var result = outcomes.stream.makeAsyncIterator()
        #expect(await result.next() == false)
    }

    @Test("The deadline fires in AppKit's modal run loop while main-actor tasks are blocked")
    func deadlineInModalRunLoop() {
        let quit = HarborProxyApplicationQuit()
        var timedOut: Bool?
        quit.begin(timeout: .milliseconds(40)) {} reply: { timedOut = $0 }
        let end = Date().addingTimeInterval(0.5)
        while timedOut == nil && Date() < end {
            guard RunLoop.main.run(mode: .init("NSModalPanelRunLoopMode"), before: end) else { break }
        }
        #expect(timedOut == true)
    }
}
