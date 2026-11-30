import CodexHarborCore
import ChatGPTBridgeCore
import AppKit
import Foundation
import SwiftUI

@MainActor
final class HarborApplicationDelegate: NSObject, NSApplicationDelegate {
    static weak var mainWindow: NSWindow?
    private var terminationInProgress = false

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, let window = Self.mainWindow else { return true }
        window.makeKeyAndOrderFront(nil)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationInProgress { return .terminateLater }
        terminationInProgress = true
        Task { @MainActor in
            let proxy = HarborProxyManager.shared
            guard await proxy.prepareForApplicationQuit() else {
                terminationInProgress = false
                sender.reply(toApplicationShouldTerminate: false)
                let alert = NSAlert()
                alert.messageText = "代理尚未断开"
                alert.informativeText = proxy.detail
                alert.addButton(withTitle: "好")
                if let window = sender.keyWindow { alert.beginSheetModal(for: window, completionHandler: nil) }
                else { _ = alert.runModal() }
                return
            }
            await proxy.flushConfigurationBeforeQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Another idempotent trigger when the app has no initial window.
        HarborProxyManager.shared.refreshLoginServiceStatus()
        Task { await HarborProxyManager.shared.bootstrap() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            await HarborProxyManager.shared.bootstrap()
            HarborRuntimeEnvironment.shared.refresh()
        }
        // Authorization is an app-level service, not owned by a window or
        // SwiftUI view. A closed window must not disable approval prompts.
        HarborApprovalPanelController.shared.start()
        // Screenshot requests are executed in this foreground, user-authorized
        // GUI process. The headless Agent only forwards exact-window requests.
        HarborUICaptureSocket.Server.shared.start()
    }
}

private struct HarborMainWindowBehavior: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }
    func updateNSView(_ nsView: WindowAttachment, context: Context) {}

    final class WindowAttachment: NSView, NSWindowDelegate {
        // NSObject enters forwarding hooks outside actor checking. AppKit
        // installs and uses this weak delegate on the main thread.
        nonisolated(unsafe) private weak var sceneDelegate: (any NSWindowDelegate)?

        override func viewWillMove(toWindow next: NSWindow?) {
            if let window, window !== next, window.delegate === self {
                window.delegate = sceneDelegate
            }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            HarborApplicationDelegate.mainWindow = window
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window, window.delegate !== self else { return }
                self.sceneDelegate = window.delegate
                window.delegate = self
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            sender.orderOut(nil)
            return false
        }

        // SwiftUI's delegate continues to receive events for the scene.
        nonisolated override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || sceneDelegate?.responds(to: selector) == true
        }

        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            if sceneDelegate?.responds(to: selector) == true { return sceneDelegate }
            return super.forwardingTarget(for: selector)
        }
    }
}

@main
struct CodexHarborApp: App {
    @NSApplicationDelegateAdaptor(HarborApplicationDelegate.self) private var appDelegate
    @StateObject private var model: AppModel
    @StateObject private var proxy = HarborProxyManager.shared

    init() {
        if CommandLine.arguments.dropFirst().first == "print-build-info" {
            guard Bundle.main.bundleIdentifier == "com.codexharbor.app",
                  let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let commit = Bundle.main.object(forInfoDictionaryKey: "HarborGitCommit") as? String else {
                exit(EXIT_FAILURE)
            }
            FileHandle.standardOutput.write(Data("v\(version)|\(commit)\n".utf8))
            exit(EXIT_SUCCESS)
        }
        if CommandLine.arguments.dropFirst().first == "serve-relay" {
            do {
                let server = HarborRelayServer()
                try server.start()
                withExtendedLifetime(server) { RunLoop.current.run() }
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
        if CommandLine.arguments.dropFirst().first == "print-token" {
            do {
                let paths = CodexPaths.live()
                if HarborRelayProcess.shouldRun(paths: paths) {
                    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
                    try? HarborRelayProcess.ensureRunning(executable: executable, paths: paths)
                }
                let store = LocalSecretStore.liveMigratingLegacyKeychain()
                guard let token = try store.string(for: .apiToken), !token.isEmpty else {
                    throw HarborError.missingToken
                }
                FileHandle.standardOutput.write(Data(token.utf8))
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(EXIT_FAILURE)
            }
        }
        _model = StateObject(wrappedValue: AppModel())
        // App-scoped startup survives closed/reopened SwiftUI windows and
        // does not depend solely on NSApplicationDelegate callbacks.
        Task { @MainActor in await HarborProxyManager.shared.bootstrap() }
    }

    var body: some Scene {
        Window("Codex Harbor", id: "main") {
            RootView(model: model)
                // Match the adaptive shell's minimum without forcing a tall
                // window that crowds the trend and health sections.
                .frame(minWidth: 1024, minHeight: 640)
                .background(HarborMainWindowBehavior())
                .task { await model.bootstrap() }
        }
        .defaultSize(width: 1280, height: 800)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarView(model: model, proxy: proxy)
                .task { await proxy.bootstrap() }
        } label: {
            Label(
                "Codex Harbor",
                systemImage: model.requiresCodexReload || model.errorMessage != nil || proxy.requiresRecovery
                    ? "exclamationmark.circle"
                    : (model.environment.activeMode == nil
                        ? "circle.dashed"
                        : "point.3.connected.trianglepath.dotted")
            )
            .onAppear {
                // The menu bar remains alive if every main window is closed.
                HarborApprovalPanelController.shared.start()
            }
        }
        .menuBarExtraStyle(.menu)
    }
}
