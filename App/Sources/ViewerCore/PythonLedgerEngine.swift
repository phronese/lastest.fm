import Foundation

/// Shows the data of the Python scrobbler and passes a person's decisions on to it. It never writes in the data
/// folder itself: every change goes through the scrobbler's own command, which checks for doubles again.
public struct PythonLedgerEngine: Engine {
    public typealias Runner = @Sendable (_ program: String, _ arguments: [String]) throws -> (code: Int32, output: String)

    static let listenerSilent = 600.0  // its heartbeat comes every 30 s
    static let runLate = 1800.0        // a check is due every 10 minutes
    static let recentCount = 8

    let folder: URL
    let run: Runner

    public init(folder: URL, run: @escaping Runner = PythonLedgerEngine.launch) {
        self.folder = folder
        self.run = run
    }

    private var state: URL { folder.appendingPathComponent("state") }

    // Reading

    public func status() throws -> Status { try status(now: Date().timeIntervalSince1970) }

    func status(now: Double) throws -> Status {
        var status = Status(generatedAt: now)
        try readLedger(into: &status, now: now)
        let line = lastLogLine()
        status.lastRun = line.flatMap(Self.logTime)
        status.listenerAlive = modified("listener.alive")
        status.nowPlaying = MacEvents.nowPlaying(MacEvents.parse(tail("mac-events.jsonl", bytes: 64 * 1024)), now: now)
        status.problems = Self.problems(stopped: text("STOPPED"), alive: status.listenerAlive, lastRun: status.lastRun,
                                        logLine: line, unknown: status.counts["unknown"] ?? 0, now: now)
        return status
    }

    private func readLedger(into status: inout Status, now: Double) throws {
        let db = try Ledger(path: state.appendingPathComponent("lastest.db").path)
        guard try db.hasTable("scrobbles") else { throw EngineError.noLedger }
        let counts = try db.rows("SELECT status,count(*) FROM scrobbles GROUP BY status") { ($0.text(0), Int($0.int(1))) }
        status.counts = Dictionary(counts, uniquingKeysWith: +)
        let today = Date(timeIntervalSince1970: now), midnight = Calendar.current.startOfDay(for: today)
        let week = Calendar.current.dateInterval(of: .weekOfYear, for: today)?.start ?? midnight
        func sent(since start: Date) throws -> Int {
            try db.rows("SELECT count(*) FROM scrobbles WHERE status='sent' AND sent_at>=?", [start.timeIntervalSince1970]) {
                Int($0.int(0))
            }.first ?? 0
        }
        status.sentToday = try sent(since: midnight)
        status.sentThisWeek = try sent(since: week)
        // The same rows and the same numbers as run.py --held: the rowid is what --approve and --dismiss take.
        status.held = try db.rows("SELECT rowid,source,ts,exact,title,artist,reason,album,pid FROM scrobbles "
                                  + "WHERE status='held' AND ts>? ORDER BY ts", [now - HeldPlay.lifetime]) {
            HeldPlay(id: $0.int(0), source: $0.text(1), ts: $0.double(2) ?? 0, exact: $0.int(3) != 0,
                     title: $0.text(4), artist: $0.text(5), reason: $0.text(6),
                     album: $0.optionalText(7), pid: $0.optionalText(8))
        }
        // Some extra rows, because doubles are left out below.
        let latest = try db.rows("SELECT rowid,source,ts,exact,title,artist,status,reason,dur,album,pid FROM scrobbles "
                                 + "ORDER BY ts DESC, rowid DESC LIMIT 60") {
            (play: RecentPlay(id: $0.int(0), source: $0.text(1), ts: $0.double(2) ?? 0, exact: $0.int(3) != 0,
                              title: $0.text(4), artist: $0.text(5),
                              outcome: Self.outcome(status: $0.text(6), reason: $0.text(7)),
                              album: $0.optionalText(9), pid: $0.optionalText(10)),
             duration: $0.double(8) ?? 60)
        }
        status.recent = Self.withoutDoubles(latest).prefix(Self.recentCount).map { $0 }
        if try db.hasTable("lib_snap") {
            status.lastSnapshot = try db.rows("SELECT max(at) FROM lib_snap WHERE error IS NULL") { $0.double(0) }.first ?? nil
        }
    }

    static func outcome(status: String, reason: String) -> RecentPlay.Outcome {
        switch status {
        case "sent": .sent
        case "rejected": reason == "Last.fm.app was running and scrobbles this play itself" ? .leftToLastfmApp : .skipped
        case "unknown": .unknown
        case "held": HeldReason(reason) == .onLastfm ? .onLastfm : .review
        default: .waiting  // would_send, pending, sending
        }
    }

    /// A listen can be in the ledger twice: once sent and once held because it is on Last.fm already. Show it once,
    /// otherwise it looks like a double scrobble.
    static func withoutDoubles(_ rows: [(play: RecentPlay, duration: Double)]) -> [RecentPlay] {
        let sent = rows.filter { $0.play.outcome == .sent }
        return rows.filter { row in
            row.play.outcome != .onLastfm || !sent.contains {
                abs($0.play.ts - row.play.ts) < row.duration
                    && songKey($0.play.title, $0.play.artist) == songKey(row.play.title, row.play.artist)
            }
        }.map(\.play)
    }

    /// Everything that is wrong now, most serious first. The popover shows the first one.
    static func problems(stopped: String?, alive: Double?, lastRun: Double?, logLine: String?, unknown: Int,
                         now: Double) -> [Problem] {
        var out: [Problem] = []
        if let stopped {
            out.append(Problem(kind: .stopped, text: stopped.contains("Last.fm error")
                ? "Scrobbling has stopped because Last.fm refused the sign-in."
                : "Scrobbling has stopped after an unexpected problem.",
                               detail: stopped.trimmingCharacters(in: .whitespacesAndNewlines)))
        } else if lastRun.map({ now - $0 > runLate }) ?? true {
            // A stopped scrobbler also stops writing its log, so this would only repeat the message above.
            out.append(Problem(kind: .runLate, text: lastRun.map {
                "The last check for new plays was \(ago(now - $0)) ago, later than it should be."
            } ?? "The scrobbler has not checked for new plays yet."))
        }
        if alive.map({ now - $0 > listenerSilent }) ?? true {
            out.append(Problem(kind: .listenerSilent, text: "Plays on this Mac are not being recorded right now.",
                               detail: alive.map { "The listener was last seen \(ago(now - $0)) ago." }))
        }
        let warning = logLine?.components(separatedBy: " WARN: ").dropFirst().joined(separator: " WARN: ") ?? ""
        for part in warning.components(separatedBy: "; ") {
            if part.hasPrefix("sender") {
                out.append(Problem(kind: .sender, text: "The last attempt to send scrobbles to Last.fm ran into a problem.",
                                   detail: part))
            } else if part.hasPrefix("listener or counts part failed") {
                out.append(Problem(kind: .library, text: "The last check for new plays did not finish.", detail: part))
            }
        }
        if unknown > 0 {
            out.append(Problem(kind: .unknownOutcome, text: unknown == 1
                ? "It is not certain that 1 scrobble reached Last.fm, so it will not be sent again."
                : "It is not certain that \(unknown) scrobbles reached Last.fm, so they will not be sent again."))
        }
        return out
    }

    static func ago(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60), hours = Int(seconds / 3600), days = Int(seconds / 86400)
        if minutes < 120 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        return hours < 48 ? "\(hours) hours" : "\(days) days"
    }

    private func modified(_ name: String) -> Double? {
        let path = state.appendingPathComponent(name).path
        return ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    private func text(_ name: String) -> String? {
        let url = state.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""  // unreadable still means stopped
    }

    private func tail(_ name: String, bytes: UInt64) -> Data {
        guard let file = try? FileHandle(forReadingFrom: state.appendingPathComponent(name)) else { return Data() }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return Data() }
        try? file.seek(toOffset: size > bytes ? size - bytes : 0)
        return (try? file.readToEnd()) ?? Data()
    }

    private func lastLogLine() -> String? {
        String(decoding: tail("shadow.log", bytes: 16 * 1024), as: UTF8.self)
            .split(separator: "\n").last { Self.logTime(String($0)) != nil }.map(String.init)
    }

    /// A status line starts with the local time of the run.
    static func logTime(_ line: String) -> Double? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format.date(from: String(line.prefix(19)))?.timeIntervalSince1970
    }

    // Decisions

    public func approve(_ ids: [Int64]) throws -> Int { try decide("--approve", ids) }
    public func skip(_ ids: [Int64]) throws -> Int { try decide("--dismiss", ids) }

    private func decide(_ option: String, _ ids: [Int64]) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let script = folder.appendingPathComponent("run.py").path
        let result = try run("/usr/bin/python3", [script, option] + ids.map(String.init))
        // It answers "approved: 1 of 2" or "dismissed: 2 of 2".
        guard result.code == 0, let match = result.output.firstMatch(of: /(?:approved|dismissed): (\d+) of/),
              let n = Int(match.1) else {
            throw EngineError.command("The scrobbler did not accept this. Try again in a moment.")
        }
        return n
    }

    @discardableResult
    public func checkNow() throws -> Bool {
        // Without -k: a check that is running now is never killed halfway.
        let result = try run("/bin/launchctl", ["kickstart", "gui/\(getuid())/fm.lastest.scrobbler.shadow"])
        guard result.code == 0 else { throw EngineError.command("The check could not be started.") }
        return false
    }

    /// The only way to a real program. A debug build has none: trying something out must never change a ledger that
    /// is in use, or start its scrobbler.
    public static let launch: Runner = { program, arguments in
        #if DEBUG
        throw EngineError.debugBuild
        #else
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { throw EngineError.command("\(program) could not be started.") }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
        #endif
    }
}
