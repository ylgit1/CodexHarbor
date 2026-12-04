import Foundation

/// Replies once even if an asynchronous cleanup never returns.
@MainActor
package final class HarborProxyApplicationQuit {
    private var started = false
    private var reply: ((Bool) -> Void)?
    private var deadlineTimer: Timer?

    package init() {}

    package func begin(timeout: Duration = .seconds(3),
                       cleanup: @escaping @MainActor () async -> Void,
                       reply: @escaping @MainActor (_ timedOut: Bool) -> Void) {
        guard !started else { return }
        started = true
        self.reply = reply
        let parts = timeout.components
        let interval = max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(timedOut: true) }
        }
        deadlineTimer = timer
        // AppKit waits in its modal run loop after .terminateLater, where
        // a deadline resumed through the main dispatch queue can be blocked.
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .init("NSModalPanelRunLoopMode"))
        Task {
            await cleanup()
            finish(timedOut: false)
        }
    }

    private func finish(timedOut: Bool) {
        guard let reply else { return }
        self.reply = nil
        deadlineTimer?.invalidate()
        deadlineTimer = nil
        reply(timedOut)
    }
}
