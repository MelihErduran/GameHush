import Darwin
import Foundation

/// Held for the life of the process so that a second copy cannot undo the first one's changes.
public final class InstanceLock: Sendable {
    // Internal so that tests can check it is close-on-exec.
    let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close(fd)
    }

    /// Returns nil if another running process holds the lock. The kernel releases it on any exit.
    public static func acquire(at fileURL: URL) throws -> InstanceLock? {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Close-on-exec, so that hook scripts and the guard cannot keep the lock alive after we exit.
        let fd = open(fileURL.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(errno, "open the instance lock") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(code, "lock the instance lock")
        }
        return InstanceLock(fd: fd)
    }
}
