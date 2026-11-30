import CodexHarborCore
import Darwin
import Foundation

/// Migration-only cleanup for abandoned pre-3.0 WARP probe directories.
enum HarborWARPTunnel {
    /// Recover only our recorded, orphaned probe cores. Normal live probes
    /// belong to this process and are left alone.
    static func cleanupOrphans(root: URL, protectedPaths: Set<String> = []) async {
        let fm = FileManager.default
        guard let directories = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for directory in directories where directory.lastPathComponent.hasPrefix("warp-probe-") {
            guard !protectedPaths.contains(directory.path) else { continue }
            let pidFile = directory.appendingPathComponent("pid")
            guard let data = try? Data(contentsOf: pidFile), data.count <= 16_384 else { continue }
            let recorded = try? JSONDecoder().decode(HarborProcessIdentity.self, from: data)
            guard let pid = recorded?.pid ?? Int32(String(decoding: data, as: UTF8.self)), pid > 1 else { continue }
            if Darwin.kill(pid, 0) == 0 {
                guard let identity = HarborProcessIdentity.capture(pid: pid),
                      recorded == nil || recorded == identity else { continue }
                do {
                    let output = try await HarborProxyCommand.run(URL(fileURLWithPath: "/bin/ps"),
                        arguments: ["-ww", "-p", String(pid), "-o", "ppid=", "-o", "command="], timeout: 1)
                    let line = String(decoding: output.data, as: UTF8.self)
                    let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                    let expected = "\(root.appendingPathComponent("mihomo").path) -d \(directory.path) -f \(directory.appendingPathComponent("config.json").path)"
                    guard fields.count == 2, fields[0] == "1",
                          fields[1].trimmingCharacters(in: .whitespacesAndNewlines) == expected,
                          identity.isCurrent else { continue }
                    _ = Darwin.kill(pid, SIGTERM)
                    try? await Task.sleep(for: .milliseconds(250))
                } catch { continue }
                if Darwin.kill(pid, 0) == 0 { continue }
            }
            try? fm.removeItem(at: directory)
        }
    }
}
