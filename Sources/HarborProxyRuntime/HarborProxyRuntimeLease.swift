import Darwin
import Foundation

/// The login agent and app-owned helper share one journal and one fixed port pair.
enum HarborProxyRuntimeLease {
    static func acquire(root: URL) throws -> FileHandle? {
        let file = root.appendingPathComponent("proxy-runtime.lock")
        let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return handle }
        if errno == EWOULDBLOCK { return nil }
        throw CocoaError(.fileWriteUnknown)
    }
}
