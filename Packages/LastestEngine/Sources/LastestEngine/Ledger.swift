import Foundation
import LastestPlays

enum PlayStatus: String, CaseIterable {
    case wouldSend = "would_send", held, pending, sending, sent, rejected, unknown
}

/// Texts that other code recognises, also in rows the Python version wrote.
enum Reason {
    static let onLastfm = "already on Last.fm"
    static let inLedger = "already in the ledger"
    static let appRuns = "Last.fm.app was running and scrobbles this play itself"
    static let paused = "scrobbling was paused"
}

/// A play on its way into the ledger.
struct NewPlay {
    var ts: Double
    var title: String?
    var artist: String?
    var album: String?
    var dur: Double?
    var pid: String?
    var exact = true
}

struct NotATime: Error {}

/// Start times per song that are on Last.fm or in the ledger already, to spot the same listen coming twice.
struct Known {
    private var starts: [NameKey: [(ts: Double, what: String)]] = [:]

    /// - rows: which ledger rows count, as an SQL condition.
    init(_ db: Database, rows condition: String) throws {
        for (table, what) in [("lf", Reason.onLastfm), ("scrobbles WHERE \(condition)", Reason.inLedger)] {
            for row in try db.rows("SELECT ts,title,artist FROM \(table)", [], { ($0.double(0), $0.text(1), $0.text(2)) }) {
                if let ts = row.0 { add(ts, row.1, row.2, what) }
            }
        }
    }

    mutating func add(_ ts: Double, _ title: String?, _ artist: String?, _ what: String = Reason.inLedger) {
        starts[NameKey(title: title, artist: artist), default: []].append((ts, what))
    }

    /// What this play is a double of, or nil. Two real plays of a song start about one duration apart; a margin of a
    /// tenth covers tracks that end early. Without a duration only the same minute counts.
    func find(_ ts: Double, _ title: String?, _ artist: String?, dur: Double?) -> String? {
        let key = NameKey(title: title, artist: artist)
        guard !key.title.isEmpty else { return nil }
        let near = dur.map { $0 == 0 ? 60 : 0.9 * $0 } ?? 60
        return starts[key]?.first { abs($0.ts - ts) < near }?.what
    }
}

/// The one table for everything that will ever be sent to Last.fm.
struct Ledger {
    static let maxAge = 13.0 * 86400
    let db: Database

    /// Inserts one play. A row that is already there is left exactly as it is. True when a row was added.
    func add(_ source: PlaySource, _ play: NewPlay, _ status: PlayStatus, _ reason: String?, now: Double) throws -> Bool {
        guard let ts = Int(exactly: play.ts.rounded(.towardZero)) else { throw NotATime() }
        var dur: Int?
        if let d = play.dur, d != 0 { dur = Int(exactly: d.rounded(.toNearestOrEven)) }
        // Empty strings, not NULL: NULLs never collide in a primary key, so they would allow duplicates
        return try db.run("INSERT OR IGNORE INTO scrobbles VALUES(?,?,?,?,?,?,?,?,?,?,?,NULL)",
                          [source.rawValue, ts, play.title ?? "", play.artist ?? "", play.album ?? "", dur, play.pid,
                           play.exact ? 1 : 0, status.rawValue, reason, now]) == 1
    }

    /// A human's verdict on held rows. Approved rows wait for sending when that is on, and otherwise join the rows that
    /// would be sent; a row whose listen is on Last.fm or approved already stays held. Dismissed rows become rejected
    /// and stay, so the same play cannot come back. Returns how many rows changed.
    func decide(_ ids: [Int64], approve: Bool, sending: Bool) throws -> Int {
        let status: PlayStatus = approve ? (sending ? .pending : .wouldSend) : .rejected
        let reason = approve ? "approved by hand" : "dismissed by hand"
        return try db.transaction {
            var known = try Known(db, rows: "status NOT IN ('held','rejected')")
            var changed = 0
            for id in ids {
                let row = try db.rows("SELECT ts,title,artist,dur FROM scrobbles WHERE rowid=? AND status='held'", [id]) {
                    (ts: $0.double(0) ?? 0, title: $0.text(1), artist: $0.text(2), dur: $0.double(3))
                }.first
                guard let row else { continue }
                if approve {
                    guard known.find(row.ts, row.title, row.artist, dur: row.dur) == nil else { continue }
                    known.add(row.ts, row.title, row.artist)
                }
                try db.run("UPDATE scrobbles SET status=?, reason=? WHERE rowid=?", [status.rawValue, reason, id])
                changed += 1
            }
            return changed
        }
    }

    /// The rows that may be sent now, Mac first, oldest first per source. Changes nothing.
    func promotable(_ settings: EngineSettings, appRunning: Bool) throws -> [Int64] {
        var out: [Int64] = []
        for source in PlaySource.allCases {
            guard let from = settings.sendFrom[source], !(source == .mac && appRunning) else { continue }
            out += try db.rows("SELECT rowid FROM scrobbles WHERE source=? AND status='would_send' AND ts>=? ORDER BY ts",
                               [source.rawValue, from]) { $0.int64(0) }
        }
        return settings.promoteLimit.map { Array(out.prefix(max($0, 0))) } ?? out
    }

    /// Plays that would be sent become pending, only while sending is on and only from the start time per source. While
    /// Last.fm.app runs it scrobbles Mac plays itself, so those are closed for good and never sent.
    func promote(_ settings: EngineSettings, appRunning: Bool) throws -> (promoted: Int, warning: String?) {
        guard settings.maySend else { return (0, nil) }
        return try db.transaction {
            var warning: String?
            if appRunning, let from = settings.sendFrom[.mac],
               try db.run("UPDATE scrobbles SET status='rejected', reason=? WHERE source='mac' AND status='would_send' "
                          + "AND ts>=?", [Reason.appRuns, from]) > 0 {
                warning = "Last.fm.app is still running, Mac plays are left to it"
            }
            let ids = try promotable(settings, appRunning: appRunning)
            for id in ids { try db.run("UPDATE scrobbles SET status='pending' WHERE rowid=?", [id]) }
            return (ids.count, warning)
        }
    }

    /// Unknown rows that turn out to be on Last.fm become sent. The time must be the same to the second.
    func resolveUnknown() throws -> Int {
        struct Seen: Hashable { var ts: Int?, title: String }
        return try db.transaction {
            let seen = Set(try db.rows("SELECT ts,title FROM lf") { Seen(ts: $0.int(0), title: NameKey.normalise($0.text(1))) })
            let unknown = try db.rows("SELECT rowid,ts,title FROM scrobbles WHERE status='unknown'") {
                (id: $0.int64(0), key: Seen(ts: $0.int(1), title: NameKey.normalise($0.text(2))))
            }
            // A title of only punctuation normalises to nothing and could match anything
            let found = unknown.filter { !$0.key.title.isEmpty && seen.contains($0.key) }
            for row in found {
                try db.run("UPDATE scrobbles SET status='sent', reason='found in the Last.fm history', "
                           + "sent_at=coalesce(sent_at, ts) WHERE rowid=?", [row.id])
            }
            return found.count
        }
    }

    func counts() throws -> [String: Int] {
        Dictionary(try db.rows("SELECT status,count(*) FROM scrobbles GROUP BY status") { ($0.text(0) ?? "", $0.int(1) ?? 0) },
                   uniquingKeysWith: +)
    }
}
