import Foundation

/// Only the holder of send.lock may send. An engine takes it before its first send and keeps it until it closes, so a
/// second engine on the same data folder never sends. The Python version uses the same file. macOS releases the lock
/// when the process ends, also after a crash.
final class SenderLock {
    private let path: String
    private let fd: Int32

    /// nil when somebody else has it, or when the file cannot be opened.
    init?(_ url: URL) {
        path = url.path
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        // Do not close here: deinit also runs after a failed init. A second close would hit whatever file another thread
        // opened in between, which can be the ledger or a lock.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, isInPlace else { return nil }
    }

    deinit { if fd >= 0 { close(fd) } }

    /// False when the file was removed or replaced: then another engine could lock the new one.
    var isInPlace: Bool {
        var mine = stat(), there = stat()
        return fstat(fd, &mine) == 0 && stat(path, &there) == 0 && mine.st_ino == there.st_ino && mine.st_dev == there.st_dev
    }
}
