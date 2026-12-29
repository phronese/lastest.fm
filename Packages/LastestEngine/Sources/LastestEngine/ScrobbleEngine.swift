import Foundation
import LastestCounts
import LastestPlays
import LastfmClient

public struct Credentials: Sendable {
    /// The Last.fm user the session key belongs to. The history that is compared is always this user's.
    public var username: String
    public var apiKey: String
    public var sharedSecret: String
    public var sessionKey: String

    public init(username: String, apiKey: String, sharedSecret: String, sessionKey: String) {
        self.username = username
        self.apiKey = apiKey
        self.sharedSecret = sharedSecret
        self.sessionKey = sessionKey
    }

    public init(from keychain: KeychainStore) throws {
        self.init(username: try keychain.value(.sessionName) ?? "", apiKey: try keychain.value(.apiKey) ?? "",
                  sharedSecret: try keychain.value(.sharedSecret) ?? "",
                  sessionKey: try keychain.value(.sessionKey) ?? "")
    }

    var isComplete: Bool { !username.isEmpty && !apiKey.isEmpty && !sharedSecret.isEmpty && !sessionKey.isEmpty }
}

/// What one run did.
public struct RunReport: Equatable, Sendable {
    public var startedAt: Double
    public var finishedAt: Double
    /// True when nothing was done because sending stopped earlier.
    public var wasStopped = false
    public var macAdded = 0
    public var countsAdded = 0
    /// Library snapshots that cannot be judged yet.
    public var snapshotsWaiting = 0
    public var resolved = 0
    public var promoted = 0
    public var send = SendResult()
    public var problems: [Problem] = []
}

/// Everything between the recorder and Last.fm. Call `run()` every ten minutes.
///
/// It works on its own queue, never on the main thread: a library read can take minutes and must not delay the
/// moment at which the recorder stamps an event. Only one run is active at a time.
public actor ScrobbleEngine {
    private nonisolated let queue = DispatchSerialQueue(label: "lastest.engine", qos: .utility)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public private(set) var settings: EngineSettings
    let credentials: @Sendable () throws -> Credentials
    /// Not counted. Everything must go through `transport`.
    private let uncountedTransport: any Transport
    /// Counts every request toward the monthly allowance. Use it for the login calls too.
    public nonisolated var transport: any Transport { CountingTransport(engine: self, base: uncountedTransport) }
    let clock: @Sendable () -> Double
    private let library: any LibraryReading
    private let lastfmAppRunning: @Sendable () throws -> Bool
    let pythonJobLoaded: @Sendable () throws -> Bool
    let notify: @Sendable (Problem) -> Void

    private var openDatabase: Database?
    var senderLock: SenderLock?
    private var stopInMemory: String?
    var current: Task<RunReport, Never>?
    var lastReport: RunReport?

    /// - Parameters:
    ///   - credentials: called on the engine's queue whenever the keys are needed.
    ///   - pythonJobLoaded: whether the Python version is set to run on this Mac.
    ///   - notify: for what deserves a banner. At most once a day per lasting problem.
    public init(settings: EngineSettings, credentials: @escaping @Sendable () throws -> Credentials,
                transport: any Transport = URLSessionTransport(), library: any LibraryReading = LibraryReader(),
                lastfmAppRunning: @escaping @Sendable () throws -> Bool = LastfmApp.isRunning,
                pythonJobLoaded: @escaping @Sendable () throws -> Bool = PythonJob.isLoaded,
                clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                notify: @escaping @Sendable (Problem) -> Void = { _ in }) {
        self.settings = settings
        self.credentials = credentials
        uncountedTransport = transport
        self.library = library
        self.lastfmAppRunning = lastfmAppRunning
        self.pythonJobLoaded = pythonJobLoaded
        self.clock = clock
        self.notify = notify
    }

    public enum Failure: Error { case otherDataFolder }

    /// Takes effect at once, also halfway a run. Another data folder needs another engine.
    public func update(_ new: EngineSettings) throws {
        guard new.dataFolder == settings.dataFolder else { throw Failure.otherDataFolder }
        settings = new
        if !new.maySend && current == nil { senderLock = nil }
    }

    /// Waits for a run that is busy, then lets go of the ledger and the sender lock.
    public func close() async {
        while let task = current { _ = await task.value }
        openDatabase = nil
        senderLock = nil
    }

    // MARK: What a person can do

    /// Approves held plays. Returns how many changed: a play that is on Last.fm or approved already stays held.
    public func approve(_ ids: [Int64]) throws -> Int {
        try Ledger(db: database()).decide(ids, approve: true, sending: settings.maySend)
    }

    /// Dismisses held plays for good.
    public func skip(_ ids: [Int64]) throws -> Int {
        try Ledger(db: database()).decide(ids, approve: false, sending: settings.maySend)
    }

    /// The plays that the next run would release for sending with these settings if sending were on. Changes nothing.
    /// Plays that are pending already are not in it: those go out as soon as sending is on, see `status().counts`.
    public func whatWouldBePromoted() throws -> [LedgerPlay] {
        let db = try database()
        let ids = try Ledger(db: db).promotable(settings, appRunning: lastfmAppRunning())
        return try ids.flatMap { try plays(db, "rowid=?", [$0], "1") }
    }

    /// Why the Python version could still send, or nil. The same check that every send makes.
    public func takeoverProblem() throws -> String? { try takeoverRefusal(database()) }

    /// Plays that were released but not sent yet go back to waiting. For a sign-in to another account: with a new
    /// `sendFrom` they then stay unsent. Returns how many.
    @discardableResult
    public func withdrawPending() throws -> Int {
        try database().run("UPDATE scrobbles SET status='would_send' WHERE status='pending'")
    }

    /// A person has seen that some plays may or may not have arrived. The rows stay "unknown", because they must keep
    /// blocking doubles. Only the problem goes away, until there are newer ones.
    public func dismissUnknown() throws {
        try database().run("INSERT OR REPLACE INTO notified SELECT ?, max(coalesce(sent_at, ts)) FROM scrobbles "
                           + "WHERE status='unknown' HAVING count(*)>0", [Self.unknownSeen])
    }

    /// After a new sign-in, or after a person has looked at the reason.
    public func clearStop() throws {
        stopInMemory = nil
        if FileManager.default.fileExists(atPath: file("STOPPED").path) { try FileManager.default.removeItem(at: file("STOPPED")) }
    }

    // MARK: A run

    /// One full check. A call while a run is busy waits for that run and returns its report.
    @discardableResult
    public func run() async -> RunReport {
        if let current { return await current.value }
        let task = Task { await self.check() }
        current = task
        return await task.value
    }

    private func check() async -> RunReport {
        var report = RunReport(startedAt: clock(), finishedAt: 0)
        do {
            if let stopReason {
                report.wasStopped = true
                report.problems = [Problem(.stopped, stopReason)]
            } else {
                defer { reportRequests(&report) }  // also when a part of the check failed
                try await check(&report)
            }
        } catch {
            report.problems.append(Problem(.failure, "the check failed: \(error)"))
        }
        report.finishedAt = clock()
        lastReport = report
        current = nil
        return report
    }

    /// The order is that of the Python version: history, library, Mac plays, counts, settle unknowns, promote, send.
    private func check(_ report: inout RunReport) async throws {
        let db = try database()
        let started = report.startedAt

        let history = try await updateHistory(minGap: Self.historyGap)
        try await snapshot(db, &report)
        do {
            let listener = try readListener()
            let pipeline = Pipeline(db: db, listener: listener, holdsEstimates: settings.holdEstimatedPlays)
            report.macAdded = try pipeline.addMac()
            try pipeline.closePaused(settings.macPauses)
            try checkListener(db, listener, &report)
            let counts = try pipeline.addCounts()
            report.countsAdded = counts.added
            report.snapshotsWaiting = counts.waiting
            report.problems += counts.warnings.map { Problem(.library, $0) }
        } catch {
            report.problems.append(Problem(.failure, "listener or counts part failed: \(error)"))
        }

        var appRunning = false
        do {
            appRunning = try lastfmAppRunning()
            report.resolved = try Ledger(db: db).resolveUnknown()
            let (promoted, warning) = try Ledger(db: db).promote(settings, appRunning: appRunning)
            report.promoted = promoted
            if let warning { report.problems.append(Problem(.lastfmAppRunning, warning)) }
            report.send = try await sendPending()
            for text in [report.send.warning, report.send.stopped].compactMap({ $0 }) {
                let problem = Problem(report.send.stopped == nil ? .sender : .stopped, text)
                report.problems.append(problem)
                notify(problem)
            }
        } catch {
            report.problems.append(Problem(.sender, "sender failed: \(error)"))
        }
        try reportHistory(db, history, since: started, appRunning: appRunning, &report)
        try checkHeld(db, since: started, &report)
    }

    private func reportHistory(_ db: Database, _ outcome: HistoryOutcome, since started: Double, appRunning: Bool,
                               _ report: inout RunReport) throws {
        if case .failed(let why) = outcome { report.problems.append(Problem(.history, "history check failed: \(why)")) }
        // Python knew from Last.fm.app's log which plays were that app's. Without the log they all look late, so there is
        // nothing to say while it runs.
        guard !appRunning else { return }
        // Counted in the table, because the fetch right before sending can have found them too
        let late = try db.rows("SELECT count(*) FROM lf WHERE late=1 AND first_seen>=?", [started]) { $0.int(0) ?? 0 }.first ?? 0
        guard late > 0 else { return }
        let problem = Problem(.secondWriter, "\(late) scrobbles arrived on Last.fm late with an old timestamp, "
                              + "something else may be scrobbling too")
        report.problems.append(problem)
        notify(problem)
    }

    /// Reads the library at most once an hour. It is never opened for this.
    private func snapshot(_ db: Database, _ report: inout RunReport) async throws {
        var why: String?
        do {
            try Pipeline.begin(db, now: clock())
            let store = LibraryStore(db: db)
            let state = try store.load()
            let now = clock()
            let (outcome, next) = await state.snapshot(now: now, reader: library)
            switch outcome {
            case .tooSoon: break
            case .musicNotOpen: why = "Music is not open"
            case .taken(let diff): try store.save(diff, at: now, from: state, to: next)
            case .failed(let text):
                why = text
                report.problems.append(Problem(.library, "library snapshot failed: \(text)"))
                try store.saveFailure(text, at: now)
            }
        } catch {
            why = "\(error)"
            report.problems.append(Problem(.library, "library snapshot failed: \(error)"))
        }

        // Counting stops silently when Music stays closed or its library cannot be read
        let because = why.map { " (\($0))" } ?? "", now = report.startedAt
        guard let last = try LibraryStore(db: db).lastGoodSnapshot() else {
            report.problems.append(Problem(.library, "no library snapshot yet\(because)"))
            return
        }
        if now - last > 3 * 3600 {
            let problem = Problem(.library, "no library snapshot for \(Int(((now - last) / 3600).rounded())) h\(because)")
            report.problems.append(problem)
            if now - last > 86400 { try onceADay(db, "snapshot", problem) }
        }
    }

    private func readListener() throws -> Listener {
        let now = clock()  // before reading, so the file is complete up to here
        let data: Data
        do {
            data = try Data(contentsOf: settings.eventFile)
        } catch CocoaError.fileReadNoSuchFile {
            data = Data()
        }
        return Listener(events: MusicEvent.parse(data), alive: listenerAlive(), now: now)
    }

    private func checkListener(_ db: Database, _ listener: Listener, _ report: inout RunReport) throws {
        let silent: Double, text: String
        if let last = listener.periods.last {
            silent = listener.now - last.to
            text = "Mac listener silent for " + (silent < 86400 ? "\(Int(silent / 60)) min" : "\(Int(silent / 3600)) h")
        } else {
            let begun = try db.rows("SELECT min(snap_at) FROM snap_done") { $0.double(0) }.first ?? nil
            silent = max(listener.now - (begun ?? listener.now), Self.listenerSilent + 1)
            text = "the Mac listener has never written anything"
        }
        if silent > Self.listenerSilent {
            report.problems.append(Problem(.listener, text))
            if silent > 86400 { try onceADay(db, "listener", Problem(.listener, text)) }
        }
        let damaged = listener.damaged.filter { $0 > listener.now - 2 * 86400 }.count
        if damaged > 0 {
            let problem = Problem(.damagedEvents, "\(damaged) damaged line(s) in the listener's event file, plays around them are held")
            report.problems.append(problem)
            try onceADay(db, "damaged", problem)
        }
    }

    /// Held plays need a human and are lost after 13 days. A double of a play on Last.fm cannot be approved, so it is
    /// not announced.
    private func checkHeld(_ db: Database, since started: Double, _ report: inout RunReport) throws {
        let now = clock()
        let sql = "SELECT count(*) FROM scrobbles WHERE status='held' AND reason IS NOT ? AND ts>?"
        let fresh = try db.rows(sql + " AND first_seen>=?", [Reason.onLastfm, now - Ledger.maxAge, started]) { $0.int(0) ?? 0 }.first ?? 0
        let old = try db.rows(sql + " AND ts<?", [Reason.onLastfm, now - Ledger.maxAge, now - 11 * 86400]) { $0.int(0) ?? 0 }.first ?? 0
        let texts = (fresh > 0 ? ["\(fresh) new held play(s)"] : []) + (old > 0 ? ["\(old) held play(s) expire within 2 days"] : [])
        guard !texts.isEmpty else { return }
        let problem = Problem(.heldPlays, texts.joined(separator: ", "))
        report.problems.append(problem)
        if settings.maySend { try onceADay(db, "held", problem) }
    }

    /// For something that is still wrong on every run.
    private func onceADay(_ db: Database, _ kind: String, _ problem: Problem) throws {
        let last = try db.rows("SELECT at FROM notified WHERE kind=?", [kind]) { $0.double(0) }.first ?? nil
        if let last, clock() - last <= 86400 { return }
        notify(problem)
        try db.run("INSERT OR REPLACE INTO notified VALUES(?,?)", [kind, clock()])
    }

    /// The row in `notified` with the time of the newest unknown play that `dismissUnknown` covered.
    static let unknownSeen = "unknown-seen"

    // MARK: Files

    func file(_ name: String) -> URL { settings.dataFolder.appendingPathComponent(name) }

    /// Opened on first use, so that creating an engine on the main thread does no work there.
    func database() throws -> Database {
        if let openDatabase { return openDatabase }
        try FileManager.default.createDirectory(at: settings.dataFolder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let db = try Database(path: file("lastest.db").path)
        try Schema.create(in: db)
        openDatabase = db
        return db
    }

    /// The recorder's last heartbeat.
    func listenerAlive() -> Double? {
        var info = stat()
        guard stat(settings.heartbeatFile.path, &info) == 0 else { return nil }
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    /// Why nothing is sent until a person has looked, or nil. A stop file that cannot be read still stops.
    var stopReason: String? {
        let url = file("STOPPED")
        guard FileManager.default.fileExists(atPath: url.path) else { return stopInMemory }
        let text = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "stopped" : text
    }

    func stop(_ reason: String) {
        stopInMemory = reason  // also when the file cannot be written
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "\(format.string(from: Date(timeIntervalSince1970: clock()))) \(reason)\n"
        try? Data(line.utf8).write(to: file("STOPPED"))
    }
}

/// Last.fm.app scrobbles Mac plays itself; while it runs we must not send them too.
public enum LastfmApp {
    struct CheckFailed: Error {}

    @Sendable public static func isRunning() throws -> Bool { try isRunning("/Last.fm.app/Contents/MacOS/", user: getuid()) }

    /// Only this user's programs count: in another account on this Mac the app cannot hear the Music of this one.
    /// Looks at where each program is, not at its arguments: those of another check have the same path in them.
    static func isRunning(_ path: String, user: uid_t) throws -> Bool {
        var pids = [pid_t](repeating: 0, count: 16384)
        let used = proc_listpids(UInt32(PROC_RUID_ONLY), user, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        // Without a full list it is unclear whether the app runs, and then nothing may be sent
        let count = Int(used) / MemoryLayout<pid_t>.stride
        guard used > 0 || (used == 0 && user != getuid()), count < pids.count else { throw CheckFailed() }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(count).contains { pid in
            guard pid > 0 else { return false }
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            return length > 0 && String(decoding: buffer.prefix(Int(length)), as: UTF8.self).contains(path)
        }
    }
}

/// The launchd job that runs the Python version every ten minutes. Only asks about it, changes nothing.
public enum PythonJob {
    struct CheckFailed: Error {}

    @Sendable public static func isLoaded() throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/fm.lastest.scrobbler.shadow"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return try isLoaded(exitCode: process.terminationStatus)
    }

    /// 113 is launchd's "Could not find specified service". Anything else says nothing, and then nothing may be sent.
    static func isLoaded(exitCode: Int32) throws -> Bool {
        switch exitCode {
        case 0: true
        case 113: false
        default: throw CheckFailed()
        }
    }
}
