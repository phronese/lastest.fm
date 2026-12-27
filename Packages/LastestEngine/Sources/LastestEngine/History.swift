import Foundation
import LastfmClient

public struct HistoryResult: Equatable, Sendable {
    public var rows = 0
    public var new = 0
    /// Arrived with an old time and not from us: the sign of a second scrobbler, such as the scan of the iOS app.
    public var late = 0
    /// The first fetch only records.
    public var baseline = false
    /// Set when only the history from this moment on was fetched.
    public var partialFrom: Double?
}

enum HistoryOutcome: Equatable {
    /// The last good fetch is recent enough, or this month's requests are used up. The run reports the latter itself.
    case notYet
    case failed(String)
    case updated(HistoryResult)
}

extension ScrobbleEngine {
    static let historyDays = 14
    static let historyGap = 3000.0
    /// How often all 14 days are fetched. In between a fetch goes back only as far as needed, which saves requests: a page
    /// holds 200 scrobbles. Only scrobbles that others add late with an old time are seen later because of this.
    static let fullHistoryGap = 6 * 3600.0
    /// How much further back a partial fetch goes than the oldest moment it is about.
    static let historyMargin = 3600.0
    /// The row in `notified` with the time of the last full fetch.
    static let fullHistory = "history-full"
    /// Dated this much before the previous fetch, yet absent then.
    static let lateMargin = 600.0

    /// Fetches the Last.fm history unless the last good fetch is less than `minGap` ago. Read-only on Last.fm.
    func updateHistory(minGap: Double) async throws -> HistoryOutcome {
        let db = try database()
        let now = clock()
        let keys = try? credentials()
        if let user = keys?.username, !user.isEmpty { try forgetHistory(exceptOf: user, db) }
        let last = try lastHistoryFetch(db, now)
        if let last, now - last < minGap { return .notYet }
        if try requestUsage(db).isUsedUp { return .notYet }

        let start = now - Double(Self.historyDays) * 86400
        let since = try last.flatMap { try partialStart(db, last: $0, now) }.flatMap { $0 > start ? $0 : nil }
        let tracks: [HistoryTrack]
        do {
            tracks = try await fetchHistory(keys, since: Int(since ?? start))
        } catch {
            // Network down, or the key may not read the history: report, never stop the run
            let why = String("\(error)".prefix(200))
            try db.run("INSERT OR REPLACE INTO lf_fetch VALUES(?,0,0,0,?)", [now, why])
            return .failed(why)
        }

        return .updated(try db.transaction {
            var result = HistoryResult(rows: tracks.count, baseline: last == nil, partialFrom: since)
            for t in tracks {
                // Our own scrobbles also arrive with an old time: they are not a second writer
                let late = try last.map { Double(t.timestamp) < $0 - Self.lateMargin } ?? false
                    && db.rows("SELECT 1 FROM scrobbles WHERE ts=? AND title=? AND status IN ('sending','sent','unknown')",
                               [t.timestamp, t.title], { _ in }).isEmpty
                guard try db.run("INSERT OR IGNORE INTO lf VALUES(?,?,?,?,?,?)",
                                 [t.timestamp, t.title, t.artist, now, last == nil ? 1 : 0, late ? 1 : 0]) == 1 else { continue }
                result.new += 1
                if late { result.late += 1 }
            }
            // Made while the clock was ahead. Such a row would pass for a fresh fetch once the clock gets there.
            try db.run("DELETE FROM lf_fetch WHERE at>?", [now])
            try db.run("INSERT OR REPLACE INTO lf_fetch VALUES(?,?,?,?,NULL)", [now, result.rows, result.new, result.late])
            if since == nil { try db.run("INSERT OR REPLACE INTO notified VALUES(?,?)", [Self.fullHistory, now]) }
            if let days = settings.historyKeepDays {
                try db.run("DELETE FROM lf WHERE ts<?", [now - Double(max(days, Self.historyDays + 1)) * 86400])
            }
            return result
        })
    }

    /// From where a partial fetch must start, or nil when it is time for all 14 days. It joins up with the previous fetch, so
    /// no gap can appear, and covers every play that waits to be sent and every play whose outcome is still new.
    private func partialStart(_ db: Database, last: Double, _ now: Double) throws -> Double? {
        // Without a fetch right before sending, as in Python, the hourly one must cover everything
        guard settings.refreshHistoryBeforeSending,
              let full = try db.rows("SELECT at FROM notified WHERE kind=? AND at<=?", [Self.fullHistory, now], { $0.double(0) }).first ?? nil,
              now - full < Self.fullHistoryGap else { return nil }
        let oldest = try db.rows("SELECT min(ts - coalesce(dur,0)) FROM scrobbles WHERE status='pending' OR status='unknown' AND sent_at>?",
                                 [last - Self.historyMargin]) { $0.double(0) }.first ?? nil
        return min(last, oldest ?? last) - Self.historyMargin
    }

    /// The last good fetch. One dated in the future says nothing about how old the history is, so it does not count.
    func lastHistoryFetch(_ db: Database, _ now: Double) throws -> Double? {
        try db.rows("SELECT max(at) FROM lf_fetch WHERE error IS NULL AND at<=?", [now]) { $0.double(0) }.first ?? nil
    }

    /// Whose history is stored. nil when unknown, as in a ledger that comes from Python.
    func historyAccount(_ db: Database) throws -> String? {
        try db.rows("SELECT name FROM lf_account") { $0.text(0) }.first ?? nil
    }

    /// Another account's history cannot show what is on this one. Without a stored fetch nothing is sent until this
    /// user's history has been fetched.
    private func forgetHistory(exceptOf user: String, _ db: Database) throws {
        let name = Self.account(user)
        guard try historyAccount(db) != name else { return }
        try db.transaction {
            for table in ["lf", "lf_fetch", "lf_account"] { try db.run("DELETE FROM \(table)") }
            try db.run("DELETE FROM notified WHERE kind=?", [Self.fullHistory])
            try db.run("INSERT INTO lf_account VALUES(?)", [name])
        }
    }

    /// Last.fm does not distinguish capitals in user names.
    static func account(_ user: String) -> String { user.lowercased() }

    private struct Missing: Error, CustomStringConvertible { var description: String }

    private func fetchHistory(_ keys: Credentials?, since: Int) async throws -> [HistoryTrack] {
        guard let keys else { throw Missing(description: "could not read the Last.fm keys") }
        guard !keys.apiKey.isEmpty else { throw Missing(description: "no Last.fm API key") }
        guard !keys.username.isEmpty else { throw Missing(description: "no Last.fm user name") }
        return try await LastfmClient(apiKey: keys.apiKey, secret: keys.sharedSecret, transport: transport)
            .recentTracks(user: keys.username, from: since)
    }
}
