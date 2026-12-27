import Foundation
import LastestCounts
import LastestEngine
import LastfmClient

/// One scheduled run of the Python engine, with the moments at which it looked at each thing.
struct RecordedRun {
    var end: Double
    var fetch: Double?         // asked Last.fm for the history
    var fetchFailed = false
    var snapshot: Double?      // read the library
    var snapshotFailed = false
    var listened: Double       // read the event file; also first_seen of what it added
    var sent: Double?          // posted scrobbles
    var alive: Double?         // the recorder's last heartbeat then
    /// Snapshots Python could not judge yet in this run, from its log line.
    var waiting = 0
    var sentCount = 0
}

/// What a person did to held plays, from hand.json.
struct HandDecision: Decodable {
    var before: Double         // applied before the first run that ends at or after this time
    var source: String
    var ts: Int
    var title: String
    var artist: String
    var approve: Bool
}

/// When sending was on, from schedule.json. The last entry that began counts.
struct ScheduleEntry: Decodable {
    var from: Double
    var sending: Bool
    var promoteLimit: Int?
}

/// Everything the Python engine saw, rebuilt from a copy of its state folder and config.json.
struct Recording {
    struct Event { var at: Double, line: String }
    struct HistoryRow { var ts: Int, title: String, artist: String, firstSeen: Double, own: Bool }

    private struct Change {
        var at: Double, before: Int?, after: Int, played: Double?, moved: Bool
    }

    let folder: URL
    let runs: [RecordedRun]
    let events: [Event]
    let history: [HistoryRow]
    let config: OldConfig
    let schedule: [ScheduleEntry]
    let hand: [HandDecision]
    /// Library snapshots from before this one hold no count changes.
    let countingBegan: Double
    private let library: [LibraryTrack]
    private let changes: [String: [Change]]

    var database: URL { folder.appendingPathComponent("lastest.db") }

    init(folder: URL) throws {
        self.folder = folder
        let db = try ReadOnlyDatabase(folder.appendingPathComponent("lastest.db"))
        config = try OldConfig(contentsOf: folder.appendingPathComponent("config.json"))

        // A damaged line has no time of its own, so it travels with the line before it
        var at = 0.0
        events = try String(contentsOf: folder.appendingPathComponent("mac-events.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { line in
                let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
                at = (json?["at"] as? NSNumber)?.doubleValue ?? at
                return Event(at: at, line: String(line))
            }

        guard let began = try db.numbers("SELECT snap_at FROM snap_done WHERE basis='begin'").first else {
            throw ReadError(description: "this ledger never began counting")
        }
        countingBegan = began
        runs = try Self.runs(folder, db)

        // Last.fm can answer with other capitals than were sent
        func listen(_ ts: Value, _ title: Value) -> [Value] { [ts, .text((title.string ?? "").lowercased())] }
        let own = Set(try db.rows("SELECT ts,title FROM scrobbles WHERE status='sent'").map { listen($0[0], $0[1]) })
        history = try db.rows("SELECT ts,title,artist,first_seen FROM lf ORDER BY ts DESC").map {
            HistoryRow(ts: Int($0[0].double ?? 0), title: $0[1].string ?? "", artist: $0[2].string ?? "",
                       firstSeen: $0[3].double ?? 0, own: own.contains(listen($0[0], $0[1])))
        }

        var changes: [String: [Change]] = [:]
        for r in try db.rows("SELECT c.pid,c.snap_at,c.count_before,c.count_after,c.played,k.pid FROM count_change c "
                             + "LEFT JOIN lib_change k ON k.pid=c.pid AND k.seen_at=c.snap_at ORDER BY c.snap_at") {
            changes[r[0].string!, default: []].append(Change(
                at: r[1].double!, before: r[2].double.map { Int($0) }, after: Int(r[3].double!), played: r[4].double,
                moved: r[5] != .null))
        }
        self.changes = changes
        library = try db.rows("SELECT pid,name,artist,album,dur,count,played,cloud FROM lib").map {
            LibraryTrack(pid: $0[0].string!, name: $0[1].string, artist: $0[2].string, album: $0[3].string,
                         dur: $0[4].double, count: Int($0[5].double ?? 0), played: $0[6].double, cloud: $0[7].string)
        }

        schedule = try Self.optional(folder, "schedule.json")
            ?? (db.numbers("SELECT min(sent_at) FROM scrobbles").map { ScheduleEntry(from: $0.rounded(.down), sending: true) })
        hand = try Self.optional(folder, "hand.json") ?? []
    }

    private static func optional<T: Decodable>(_ folder: URL, _ name: String) throws -> T? {
        let url = folder.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// The log has one line per run, written at its end. Every time in the database belongs to the first run that ended
    /// at or after it.
    private static func runs(_ folder: URL, _ db: ReadOnlyDatabase) throws -> [RecordedRun] {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let lines = try String(contentsOf: folder.appendingPathComponent("shadow.log"), encoding: .utf8).split(separator: "\n")
        var runs: [RecordedRun] = []
        var silent: [Double?] = []
        for line in lines {
            guard let end = format.date(from: String(line.prefix(19)))?.timeIntervalSince1970 else { continue }
            var run = RecordedRun(end: end, listened: end)
            if let m = line.firstMatch(of: /snapshots_waiting=(\d+)/) { run.waiting = Int(m.1)! }
            if let m = line.firstMatch(of: /\bsent=(\d+)/) { run.sentCount = Int(m.1)! }
            silent.append(line.firstMatch(of: /Mac listener silent for (\d+) (min|h)/).map { Double($0.1)! * ($0.2 == "h" ? 3600 : 60) })
            runs.append(run)
        }

        func assign(_ sql: String, _ body: (inout RecordedRun, Double, Bool) -> Void) throws {
            for r in try db.rows(sql) {
                guard let t = r[0].double, let i = runs.firstIndex(where: { $0.end >= t.rounded(.down) }) else { continue }
                body(&runs[i], t, r.count > 1 && r[1] != .null)
            }
        }
        var known = Set<Double>()
        try assign("SELECT at,error FROM lf_fetch") { $0.fetch = $1; $0.fetchFailed = $2 }
        try assign("SELECT at,error FROM lib_snap") { $0.snapshot = $1; $0.snapshotFailed = $2 }
        try assign("SELECT done_at FROM snap_done UNION SELECT first_seen FROM scrobbles") { run, t, _ in
            run.listened = t
            known.insert(run.end)
        }
        try assign("SELECT DISTINCT sent_at FROM scrobbles") { run, t, _ in run.sent = t }

        let starts = try String(contentsOf: folder.appendingPathComponent("mac-events.jsonl"), encoding: .utf8)
            .split(separator: "\n").compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .filter { $0["event"] as? String == "start" }
            .map { (at: ($0["at"] as? NSNumber)?.doubleValue ?? 0, last: ($0["last_alive"] as? NSNumber)?.doubleValue) }
        for i in runs.indices {
            let run = runs[i]
            if !known.contains(run.end) {
                runs[i].listened = max(run.end, (run.snapshot ?? 0) + 0.01, (run.fetch ?? 0) + 0.01)
            }
            let now = runs[i].listened
            guard let first = starts.first, first.at <= now else { continue }
            // It beats every 30 seconds, except while it was down or asleep
            var alive = now - 15
            if let silent = silent[i] { alive = now - silent }
            if let next = starts.first(where: { $0.at > now }), let last = next.last { alive = min(alive, last) }
            runs[i].alive = max(alive, first.at)
        }
        return runs
    }

    /// The library as it was at this moment. The table holds the values of now; the recorded changes lead back.
    /// How old a date was before its first change is not recorded, only that it was older.
    func library(at snapshot: Double) -> [LibraryTrack] {
        library.compactMap { track in
            guard let changes = changes[track.pid], let first = changes.first else { return track }
            var track = track
            if let last = changes.last(where: { $0.at <= snapshot }) {
                (track.count, track.played) = (last.after, last.played)
            } else {
                guard let before = first.before else { return nil }  // not in the library yet
                track.count = before
                track.played = first.moved ? (before > 0 ? first.played.map { $0 - 365 * 86400 } : nil) : first.played
            }
            return track
        }
    }

    func sending(at time: Double) -> ScheduleEntry {
        schedule.last { $0.from <= time } ?? ScheduleEntry(from: 0, sending: false)
    }
}
