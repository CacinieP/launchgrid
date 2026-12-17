// SPDX-License-Identifier: AGPL-3.0-only
import Darwin
import Foundation

/// One owner for the user's shared LaunchGrid data, even across copies of the app.
/// Keep the inode in place. Closing the descriptor (including on a crash) releases
/// the lock, so an abandoned file is harmless and never needs PID-based cleanup.
final class SingleInstanceLock {
    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    /// Only contention means another process owns the lock. Report I/O errors separately.
    static func acquire(in directory: URL) throws -> SingleInstanceLock? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("instance.lock")
        let fd = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let owner = SingleInstanceLock(fd)
        return try withExtendedLifetime(owner) {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid() else { throw POSIXError(.EINVAL) }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EWOULDBLOCK { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return owner
        }
    }
}
