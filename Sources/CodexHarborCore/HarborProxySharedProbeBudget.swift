import Darwin
import Foundation

/// One probe budget for the app and its resident agent. The OS releases a
/// slot if either process exits, including an unexpected exit.
package struct HarborProxySharedProbeBudget: Sendable {
    package static let reservedForHealth = 2
    package static let automaticParallelism = 2

    package final class Lease: Sendable {
        private let descriptor: Int32
        fileprivate init(descriptor: Int32) { self.descriptor = descriptor }
        deinit { _ = Darwin.close(descriptor) }
    }

    private let directory: URL

    package init(root: URL) {
        directory = root.appendingPathComponent("probe-slots", isDirectory: true)
    }

    package func tryAcquire(includingReserved: Bool = false) throws -> Lease? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        let owner = getuid()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == owner, (info.st_mode & 0o077) == 0 else {
            throw HarborProxyError.invalid("测速资源目录权限不安全")
        }

        let limit = HarborProxyLatencyPolicy.probeRequestLimit
        let ordinary = limit - Self.reservedForHealth
        let slots = includingReserved ? Array(ordinary..<limit) + Array(0..<ordinary) : Array(0..<ordinary)
        for slot in slots {
            let file = directory.appendingPathComponent(String(slot))
            let descriptor = Darwin.open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw HarborProxyError.invalid("无法打开测速名额记录") }
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == owner, info.st_nlink == 1, (info.st_mode & 0o077) == 0 else {
                _ = Darwin.close(descriptor)
                throw HarborProxyError.invalid("测速名额记录权限不安全")
            }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return Lease(descriptor: descriptor) }
            let result = errno
            _ = Darwin.close(descriptor)
            guard result == EWOULDBLOCK || result == EINTR else {
                throw HarborProxyError.invalid("无法取得测速名额")
            }
        }
        return nil
    }
}
