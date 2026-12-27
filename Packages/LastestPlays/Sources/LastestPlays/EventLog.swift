import Foundation

/// The two files of the recorder. Not thread safe: the recorder uses it from one queue at a time.
final class EventLog: @unchecked Sendable {
    private let events: String
    private let alive: String
    private let complain: @Sendable (String) -> Void
    private var brokenLine: Bool  // the last write stopped halfway, so start the next one on a new line
    private var lockFd: Int32 = -1

    init(events: String, alive: String, complain: @escaping @Sendable (String) -> Void) {
        self.events = events
        self.alive = alive
        self.complain = complain
        brokenLine = Self.endsHalfway(events)
    }

    deinit { unlock() }

    // MARK: Lines

    static func track(at: Double, _ info: [AnyHashable: Any]?) -> Data? {
        let info = info ?? [:]
        // Music sends the id as a signed number; its scripting interface shows the same bits as hex.
        let pid = integer(info["PersistentID"]).map { String(format: "%016llX", UInt64(bitPattern: $0)) }
        return encode([
            "at": at,
            "state": text(info["Player State"]),
            "name": text(info["Name"]),
            "artist": text(info["Artist"]),
            "album": text(info["Album"]),
            "total_ms": orNull(integer(info["Total Time"])),
            "pid": orNull(pid),
        ])
    }

    static func start(at: Double, lastAlive: Double?, boot: Double?) -> Data? {
        encode(["at": at, "event": "start", "last_alive": orNull(lastAlive), "boot": orNull(boot)])
    }

    static func system(at: Double, _ event: String) -> Data? {
        encode(["at": at, "event": event])
    }

    // Any value of an unexpected type becomes null.

    private static func text(_ value: Any?) -> Any {
        guard let s = value as? String else { return NSNull() }
        return String(decoding: Array(s.utf8), as: UTF8.self)
    }

    private static func integer(_ value: Any?) -> Int64? { (value as? NSNumber)?.int64Value }

    private static func orNull(_ value: Any?) -> Any { value ?? NSNull() }

    private static func encode(_ record: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(record) else { return nil }
        return try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: Files

    func write(_ line: Data?) {
        if let line { append(line) } else { complain("Cannot encode an event") }
        touchAlive()
    }

    private func append(_ record: Data) {
        var line = record
        line.append(0x0A)
        if brokenLine { line.insert(0x0A, at: line.startIndex) }

        // Opened for every line, so it keeps working when the file or folder is moved or removed.
        let flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC
        var fd = open(events, flags, 0o600)
        if fd < 0 && errno == ENOENT {
            makeFolder(of: events)
            fd = open(events, flags, 0o600)
        }
        guard fd >= 0 else { complain("Cannot open \(events): \(String(cString: strerror(errno)))"); return }
        defer { close(fd) }

        let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written == line.count {
            brokenLine = false
            fsync(fd)
        } else {
            if written > 0 { brokenLine = true }
            complain("Could not write an event completely (\(written) of \(line.count) bytes)")
        }
    }

    func lastAlive() -> Double? {
        var info = stat()
        guard stat(alive, &info) == 0 else { return nil }
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    func touchAlive() {
        if utimes(alive, nil) == 0 { return }
        makeFolder(of: alive)
        let fd = open(alive, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        if fd < 0 { complain("Cannot write \(alive): \(String(cString: strerror(errno)))"); return }
        close(fd)
    }

    /// False when another recorder holds the lock. The Python project's listener uses the same lock.
    func lock() -> Bool {
        makeFolder(of: alive)
        lockFd = open(alive, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        if lockFd < 0 {
            complain("Cannot open \(alive): \(String(cString: strerror(errno)))")
            return true
        }
        if flock(lockFd, LOCK_EX | LOCK_NB) == 0 { return true }
        unlock()
        return false
    }

    func unlock() {
        if lockFd >= 0 { close(lockFd) }
        lockFd = -1
    }

    private func makeFolder(of path: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    /// Does the file end in the middle of a line? A crash or a power cut can leave that behind.
    private static func endsHalfway(_ path: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), size > 0, (try? file.seek(toOffset: size - 1)) != nil,
              let last = try? file.read(upToCount: 1) else { return false }
        return last != Data([0x0A])
    }
}
