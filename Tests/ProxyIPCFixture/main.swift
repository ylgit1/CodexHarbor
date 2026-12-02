import Darwin
import Foundation
#if DEBUG
import CodexHarborCore
@testable import HarborProxyRuntime

@main
struct FixtureMain {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        guard getuid() != 0, args.count >= 4,
              args[2].hasPrefix("com.codexharbor.proxy-ipc-test."),
              UUID(uuidString: String(args[2].dropFirst("com.codexharbor.proxy-ipc-test.".count))) != nil else { exit(64) }
        let root = URL(fileURLWithPath: args[3]).standardizedFileURL
        guard root.lastPathComponent.hasPrefix("harbor-ipc-test-"),
              root.path.hasPrefix("/private/var/folders/") || root.path.hasPrefix("/var/folders/") else { exit(64) }
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else { exit(64) }
        let label = args[2]
        if args[1] == "server", args.count == 4 {
            let runtime = HarborProxyAgentRuntime(isolatedRoot: root, verification: { _ in false })
            await runtime.start()
            let listener = NSXPCListener(machServiceName: label)
            let delegate = AgentListenerDelegate(runtime: runtime)
            listener.delegate = delegate
            listener.resume()
            while true {
                try? await Task.sleep(for: .seconds(3600))
                withExtendedLifetime(listener) {}
                withExtendedLifetime(delegate) {}
            }
        }
        if args[1] == "refresh", args.count == 5,
           ["gui/\(getuid())", "user/\(getuid())"].contains(args[4]) {
            do {
                let refreshed = try await HarborProxyLoginPolicy.refreshStaleHelper(
                    target: args[4] + "/" + label, legacyPlist: root.appendingPathComponent("fixture.plist"),
                    helper: root.appendingPathComponent("server"), root: root, mayReload: { true })
                print(refreshed.rawValue)
                exit(0)
            } catch {
                print(error.localizedDescription)
                exit(2)
            }
        }
        guard args[1] == "client", args.count == 6, let port = Int(args[5]),
              (28000...28998).contains(port), port % 2 == 0 else { exit(64) }
        let command: HarborProxyAgentCommand
        switch args[4] {
        case "inspect": command = .inspect
        case "quit": command = .quitWhenIdle
        case "open": command = .openGateway(port: port)
        case "stop": command = .stopGateway(port: port)
        case "resident-start":
            let nodes = [fixtureNode("a"), fixtureNode("b")]
            command = .startMihomoResident(nodes: nodes, selectedID: "a", httpPort: port,
                controllerPort: port + 2, ruleMode: false, forcedDomains: [], localHostAddresses: [:])
        case "resident-select-b": command = .selectMihomoResident(id: "b", closeOld: true)
        case "resident-select-c": command = .selectMihomoResident(id: "c", closeOld: false)
        case "resident-update": command = .updateMihomoResident(nodes: [fixtureNode("a"), fixtureNode("c")])
        case "resident-stop": command = .stopMihomoResident
        default: exit(64)
        }
        let connection = NSXPCConnection(machServiceName: label, options: [])
        do { try HarborAgentSigningRequirement.authenticate(connection, identifier: HarborProxyAgentConstants.label) }
        catch { print("LOCAL_SIGNATURE_REJECTED"); exit(3) }
        connection.remoteObjectInterface = NSXPCInterface(with: HarborProxyAgentRPC.self)
        connection.resume()
        let request = try! JSONEncoder().encode(HarborProxyAgentRequest(command))
        let data = try? await HarborProxyAgentTransport.send(request, over: connection, timeout: .seconds(8))
        connection.invalidate()
        guard let data, let reply = try? JSONDecoder().decode(HarborProxyAgentReply.self, from: data) else {
            print("RPC_REJECTED"); exit(2)
        }
        if let error = reply.errorCode { print(error); exit(2) }
        if case .quitWhenIdle = command { print("{}"); return }
        guard let snapshot = reply.snapshot else { print("RPC_REJECTED"); exit(2) }
        let encoder = JSONEncoder()
        print(String(decoding: try! encoder.encode(snapshot), as: UTF8.self))
    }

    private static func fixtureNode(_ id: String) -> HarborProxyNode {
        .init(id: id, name: id, protocolName: "vless", host: "127.0.0.1", port: 9,
              credential: "11111111-2222-4333-8444-555555555555")
    }
}
#else
@main struct FixtureMain { static func main() { exit(64) } }
#endif
