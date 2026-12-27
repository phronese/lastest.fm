import Foundation
import LastestCounts
import LastestEngine
import LastfmClient
import SQLite3

/// Takes the ledger over from the Python version. Its files are only read here. The one thing touched
/// in its folder is state/send.lock, which the engine's guard locks for a moment to see whether it is free.
///
/// `check` works on a copy in a folder of its own and can be repeated. `finish` only works after a check that found
/// nothing against it, copies again, and leaves the app's own data folder ready for native mode.
public struct PythonMove: Sendable {
    public struct Check: Equatable, Sendable {
        /// Plays that the first check after the move would send, oldest first per source.
        public var plays: [RecentPlay] = []
        /// Plays that were already on their way out. They are sent first.
        public var pending = 0
        /// Whether the Python version was sending. The app goes on the same way.
        public var sends = false
        /// Why the move cannot be finished now. Empty when it can.
        public var obstacles: [String] = []
        fileprivate var stamp: Stamp?

        public init(plays: [RecentPlay] = [], pending: Int = 0, sends: Bool = false, obstacles: [String] = []) {
            self.plays = plays
            self.pending = pending
            self.sends = sends
            self.obstacles = obstacles
        }
    }

    fileprivate struct Stamp: Equatable, Sendable {
        var size: Int
        var modified: Date
    }

    public let old: URL
    public let target: URL
    private let lastfmAppRunning: @Sendable () throws -> Bool
    private let now: @Sendable () -> Double

    public init(from old: URL, to target: URL) {
        self.init(from: old, to: target, lastfmAppRunning: LastfmApp.isRunning)
    }

    init(from old: URL, to target: URL, lastfmAppRunning: @escaping @Sendable () throws -> Bool,
         now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.old = old
        self.target = target
        self.lastfmAppRunning = lastfmAppRunning
        self.now = now
    }

    private var state: URL { old.appendingPathComponent("state") }
    private static let ledger = "lastest.db"
    private static let events = "mac-events.jsonl"
    private static let heartbeat = "listener.alive"

    /// The commands that stop the Python version, for in Terminal. The app does not run them.
    public var stopCommands: String {
        let folder = old.path.replacingOccurrences(of: "'", with: "'\\''")
        // The stop file first, so that no new send begins
        return (["touch '\(folder)/state/STOPPED'"] + ["shadow", "listener"].flatMap { job in
            ["disable", "bootout"].map { "launchctl \($0) gui/$(id -u)/fm.lastest.scrobbler.\(job)" }
        }).joined(separator: "\n")
    }

    public func check() async throws -> Check {
        guard !NativeSettings.load(from: target).setupDone else {
            throw EngineError.command("This app already scrobbles by itself. There is nothing to move.")
        }
        guard old.resolvingSymlinksInPath().path != target.resolvingSymlinksInPath().path else {
            throw EngineError.command("The two versions cannot use the same folder.")
        }
        let config = try readConfig()
        var check = Check(sends: config.sendingEnabled)
        check.obstacles += config.refusals.map { "The settings of the Python version are not complete: \($0)." }
        check.stamp = try stamp()

        let copy = target.appendingPathComponent("move-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        try copyData(to: copy)

        var settings = config.apply(to: EngineSettings(dataFolder: copy))
        settings.sendingEnabled = false  // looking only; `run` is never called either
        settings.importedFrom = old
        let engine = ScrobbleEngine(settings: settings, credentials: { throw EngineError.notAvailable }, transport: NoTransport(),
                                    library: NoLibrary(), lastfmAppRunning: lastfmAppRunning, clock: now)
        do {
            check.plays = try await engine.whatWouldBePromoted().map {
                RecentPlay(id: $0.id, source: $0.source.rawValue, ts: $0.ts, exact: $0.exact, title: $0.title, artist: $0.artist,
                           outcome: .waiting, album: $0.album, pid: $0.pid)
            }
            check.pending = try await engine.status().counts["pending"] ?? 0
            if let problem = try await engine.takeoverProblem() { check.obstacles.append(Self.explain(problem)) }
        } catch {
            await engine.close()
            throw EngineError.command("The ledger of the Python version could not be read.")
        }
        await engine.close()
        return check
    }

    /// - approved: the check the user has seen. When something changed since, this refuses.
    public func finish(_ approved: Check) async throws {
        let fresh = try await check()
        if let obstacle = fresh.obstacles.first { throw EngineError.command(obstacle) }
        guard fresh == approved else {
            throw EngineError.command("The ledger of the Python version has changed. Check again first.")
        }
        let config = try readConfig()
        try setAside()
        try copyData(to: target)
        guard try stamp() == approved.stamp else {
            throw EngineError.command("The ledger of the Python version has changed. Check again first.")
        }

        var settings = NativeSettings.load(from: target)
        settings.sendMacFrom = config.sendFrom[.mac]
        settings.sendCountsFrom = config.sendFrom[.counts]
        settings.promoteLimit = config.promoteLimit
        settings.importedFrom = old.path
        settings.sendingEnabled = config.sendingEnabled
        settings.setupDone = true
        try settings.save(in: target)
    }

    private func readConfig() throws -> OldConfig {
        do { return try OldConfig(contentsOf: old.appendingPathComponent("config.json")) } catch {
            throw EngineError.command("The settings of the Python version (config.json) could not be read.")
        }
    }

    private static func explain(_ problem: String) -> String {
        if problem.contains("STOPPED") { return "The Python version is not stopped yet." }
        if problem.contains("still sending") { return "The Python version is still sending. Wait a minute and check again." }
        return "The engine does not accept this ledger: \(problem)."
    }

    // MARK: Files

    private func stamp() throws -> Stamp {
        let path = state.appendingPathComponent(Self.ledger).path
        guard let info = try? FileManager.default.attributesOfItem(atPath: path), let size = info[.size] as? Int,
              let modified = info[.modificationDate] as? Date else { throw EngineError.noLedger }
        return Stamp(size: size, modified: modified)
    }

    /// A ledger in the app's folder can only be left over from an unfinished first run or move. It is kept.
    private func setAside() throws {
        let files = FileManager.default
        for name in [Self.ledger, Self.events] {
            let url = target.appendingPathComponent(name)
            guard files.fileExists(atPath: url.path) else { continue }
            try files.moveItem(at: url, to: target.appendingPathComponent("\(name).before-move-\(Int(now()))-\(UUID().uuidString.prefix(4))"))
        }
    }

    /// The three files with their own modification times. That of the heartbeat says until when Mac plays were watched.
    private func copyData(to folder: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The heartbeat first and the events last: a heartbeat newer than the events would vouch for a missing line
        for name in [Self.heartbeat, Self.ledger, Self.events] {
            let from = state.appendingPathComponent(name), to = folder.appendingPathComponent(name)
            guard files.fileExists(atPath: from.path) else {
                if name == Self.ledger { throw EngineError.noLedger }
                continue
            }
            let modified = try files.attributesOfItem(atPath: from.path)[.modificationDate] as? Date
            if name == Self.ledger {
                try Self.copyDatabase(from, to)
            } else {
                try Data(contentsOf: from).write(to: to)
            }
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            if let modified { attributes[.modificationDate] = modified }
            try files.setAttributes(attributes, ofItemAtPath: to.path)
        }
    }

    /// SQLite's own backup, because a plain copy made during a write can be damaged. The source is opened for reading.
    private static func copyDatabase(_ from: URL, _ to: URL) throws {
        var source: OpaquePointer?, copy: OpaquePointer?
        defer { sqlite3_close(source); sqlite3_close(copy) }
        guard sqlite3_open_v2(from.path, &source, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              sqlite3_open_v2(to.path, &copy, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let backup = { sqlite3_busy_timeout(source, 5000); return sqlite3_backup_init(copy, "main", source, "main") }()
        else { throw EngineError.database("the ledger could not be opened") }
        let step = sqlite3_backup_step(backup, -1)
        sqlite3_backup_finish(backup)
        if step == SQLITE_BUSY || step == SQLITE_LOCKED { throw EngineError.busy }
        guard step == SQLITE_DONE else { throw EngineError.database("the ledger could not be copied") }
    }
}

private struct NoTransport: Transport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse { throw RequestRefused("a dry run makes no requests") }
}

private struct NoLibrary: LibraryReading {
    func read() async throws -> [LibraryTrack] { throw LibraryReadError.musicNotOpen }
}
