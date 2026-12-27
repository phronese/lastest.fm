import Foundation
import LastfmClient

/// The only code that writes to Last.fm.
///
/// A row is marked "sending" and saved before the request leaves. Whenever the outcome is not certain the row becomes
/// "unknown", and unknown rows are never sent again by themselves: a lost scrobble is better than a double one. For the
/// same reason a row is held when its song is on Last.fm or in the ledger already at about the same time.
///
/// sent_at is the time a row was posted. It is also kept on rejected and unknown rows, so they count toward the daily
/// cap. Keys never end up in a reason, a warning or a file.
public struct SendResult: Equatable, Sendable {
    public var sent = 0
    public var rejected = 0
    public var unknown = 0
    public var held = 0
    public var warning: String?
    public var stopped: String?
}

private struct Outgoing {
    var id: Int64
    var ts: Int
    var title: String
    var artist: String
    var album: String?
    var dur: Double?
}

extension ScrobbleEngine {
    static let batchSize = 50
    static let maxBatches = 4
    static let runCap = 200
    static let dayCap = 600
    static let historyMaxAge = 2 * 3600.0

    func sendPending() async throws -> SendResult {
        var result = SendResult()
        guard settings.maySend, stopReason == nil else {
            if !settings.maySend { senderLock = nil }
            return result
        }
        guard holdsSenderLock() else {
            result.warning = "another send run is busy"
            return result
        }
        let db = try database()
        let now = clock()

        result.unknown += try db.run("UPDATE scrobbles SET status='unknown', reason='an earlier run stopped while sending' "
                                     + "WHERE status='sending'")
        try holdUnsendable(db, now, &result)
        guard try hasPending(db) else { return result }

        if let refusal = try takeoverRefusal(db) {
            result.warning = refusal
            return result
        }
        // The run reports this itself, once a month instead of on every run
        if try requestUsage(db).isUsedUp { return result }
        var coveredFrom = -Double.infinity
        if settings.refreshHistoryBeforeSending {
            switch try await updateHistory(minGap: 0) {
            case .updated(let history): coveredFrom = history.partialFrom ?? coveredFrom
            case .notYet: return result  // no gap was asked for, so another process used the last request just now
            case .failed(let why):
                result.warning = "the Last.fm history could not be refreshed, nothing sent (\(why))"
                return result
            }
        }
        let checked = clock()  // not `now`: the fetch came after that
        guard let fetched = try lastHistoryFetch(db, checked), checked - fetched <= Self.historyMaxAge else {
            result.warning = "the Last.fm history is not up to date, nothing sent"
            return result
        }
        // Again, because a held play can have been approved during the fetch
        try holdUnsendable(db, now, &result)
        var queue = try holdDoubles(db, &result)
        // Approved during a fetch that does not go back that far: the next run fetches from there
        queue.removeAll { Double($0.ts) - ($0.dur ?? 0) < coveredFrom }
        if queue.isEmpty { return result }

        let keys: Credentials
        do {
            keys = try credentials()
        } catch {
            result.warning = "could not load the Last.fm keys (\(type(of: error))), nothing sent"
            return result
        }
        guard keys.isComplete else {
            result.warning = "could not load the Last.fm keys (empty value), nothing sent"
            return result
        }
        // Somebody can have signed in to another account since the fetch
        guard try historyAccount(db) == Self.account(keys.username) else {
            result.warning = "the stored Last.fm history belongs to another account, nothing sent"
            return result
        }
        let client = LastfmClient(apiKey: keys.apiKey, secret: keys.sharedSecret, sessionKey: keys.sessionKey,
                                  transport: transport)

        // Only rows that passed the checks above are in the queue. A play approved from here on waits for the next run.
        var posted = 0
        for _ in 0..<Self.maxBatches where !queue.isEmpty {
            // Sending can have been switched off, or the lock file removed, while the previous batch was under way
            guard settings.maySend, stopReason == nil, holdsSenderLock(), try takeoverRefusal(db) == nil else { return result }
            // Before the rows are marked: what is not sent this month must stay pending
            if try requestUsage(db).isUsedUp { return result }
            let day = try db.rows("SELECT count(*) FROM scrobbles WHERE sent_at>?", [now - 86400]) { $0.int(0) ?? 0 }.first ?? 0
            let room = min(Self.batchSize, Self.runCap - posted, Self.dayCap - day)
            if room <= 0 { break }
            let candidates = Array(queue.prefix(room))
            queue.removeFirst(candidates.count)
            let batch = try db.transaction {  // before the request: after a crash these rows must not look unsent
                try candidates.filter {
                    try db.run("UPDATE scrobbles SET status='sending', reason=NULL, sent_at=? WHERE rowid=? AND status='pending'",
                               [now, $0.id]) == 1
                }
            }
            if batch.isEmpty { continue }
            posted += batch.count
            guard try await post(batch, client, db, &result) else { return result }
        }
        if !queue.isEmpty {
            result.warning = "send cap reached (\(Self.runCap) per run, \(Self.dayCap) per 24 h), the rest stays pending"
        }
        return result
    }

    /// Takes the lock when this engine does not have it yet.
    private func holdsSenderLock() -> Bool {
        if let lock = senderLock, lock.isInPlace { return true }
        senderLock = nil
        senderLock = SenderLock(file("send.lock"))
        return senderLock != nil
    }

    /// Why the Python version on this Mac could still send, or nil. It has its own copy of the ledger and its own lock file,
    /// so neither would stop it from sending the same plays.
    func takeoverRefusal(_ db: Database) throws -> String? {
        guard let old = settings.importedFrom else {
            // Only Python makes this table, so the ledger was copied and the setting was lost
            let isPythons = try !db.rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='events'", [], { _ in }).isEmpty
            if isPythons { return "this ledger comes from the Python version, but its folder is not set, nothing sent" }
            do {
                return try pythonJobLoaded() ? "the Python version still runs on this Mac (its launchd job is loaded), nothing sent" : nil
            } catch {
                return "could not check whether the Python version still runs on this Mac, nothing sent"
            }
        }
        let state = old.appendingPathComponent("state")
        // In Python's own folder both use one ledger and one lock
        if state.resolvingSymlinksInPath().path == settings.dataFolder.resolvingSymlinksInPath().path { return nil }
        guard FileManager.default.fileExists(atPath: state.appendingPathComponent("STOPPED").path) else {
            return "the Python version is not stopped (no STOPPED file in its state folder), nothing sent"
        }
        // A run that began before STOPPED was written can still be sending
        guard SenderLock(state.appendingPathComponent("send.lock")) != nil else {
            return "the Python version is still sending, nothing sent"
        }
        return nil
    }

    private func hasPending(_ db: Database) throws -> Bool {
        try !db.rows("SELECT 1 FROM scrobbles WHERE status='pending' LIMIT 1", [], { _ in }).isEmpty
    }

    private func holdUnsendable(_ db: Database, _ now: Double, _ result: inout SendResult) throws {
        let rules: [(String, [(any Bindable)?], String)] = [
            ("ts<?", [now - Ledger.maxAge], "older than 13 days"),
            ("ts>?", [now], "timestamp is in the future"),
            ("ts IS NULL OR coalesce(title,'')='' OR coalesce(artist,'')=''", [], "no time, title or artist"),
        ]
        for (condition, values, reason) in rules {
            result.held += try db.run("UPDATE scrobbles SET status='held', reason=? WHERE status='pending' AND (\(condition))",
                                      [reason] + values)
        }
    }

    /// The last check before sending. Of two pending rows for one listen the Mac's goes first: it saw the play.
    /// Returns what may be sent, oldest first.
    private func holdDoubles(_ db: Database, _ result: inout SendResult) throws -> [Outgoing] {
        try db.transaction {
            var known = try Known(db, rows: "status IN ('sending','sent','unknown')")
            let pending = try db.rows("SELECT rowid,ts,title,artist,album,dur FROM scrobbles WHERE status='pending' "
                                      + "ORDER BY source='mac' DESC, ts") {
                Outgoing(id: $0.int64(0), ts: $0.int(1) ?? 0, title: $0.text(2) ?? "", artist: $0.text(3) ?? "",
                         album: $0.text(4), dur: $0.double(5))
            }
            var free: [Outgoing] = []
            for row in pending {
                if let double = known.find(Double(row.ts), row.title, row.artist, dur: row.dur) {
                    try db.run("UPDATE scrobbles SET status='held', reason=? WHERE rowid=?", [double, row.id])
                    result.held += 1
                } else {
                    known.add(Double(row.ts), row.title, row.artist)
                    free.append(row)
                }
            }
            return free.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
        }
    }

    /// Posts one batch and records the outcome. False when the run must stop.
    private func post(_ batch: [Outgoing], _ client: LastfmClient, _ db: Database, _ result: inout SendResult) async throws -> Bool {
        func backToPending() throws {
            try db.transaction {
                for row in batch { try db.run("UPDATE scrobbles SET status='pending', sent_at=NULL WHERE rowid=?", [row.id]) }
            }
        }

        let answer: ScrobbleResult
        do throws(LastfmError) {
            answer = try await client.scrobble(batch.map {
                Scrobble(artist: $0.artist, track: $0.title, timestamp: $0.ts, album: $0.album, duration: $0.dur)
            })
        } catch {
            switch error {
            case .authentication:
                try backToPending()
                stop(error.description)
                result.stopped = error.description
            case .rateLimited:
                try backToPending()
                result.warning = "Last.fm rate limit, will try again next run"
            case .invalidRequest(let why):  // never posted
                try backToPending()
                result.warning = "nothing sent: \(why)"
            // As in Python, "not delivered" is treated as unknown too: never send again on a guess
            case .notDelivered(let why), .outcomeUnknown(let why), .badResponse(let why), .api(_, let why):
                try db.transaction {
                    for row in batch { try db.run("UPDATE scrobbles SET status='unknown', reason=? WHERE rowid=?", [why, row.id]) }
                }
                result.unknown += batch.count
                result.warning = "\(batch.count) scrobbles have an unknown outcome: \(why)"
            }
            return false
        }

        try db.transaction {
            for (row, item) in zip(batch, answer.items) {
                try db.run("UPDATE scrobbles SET status=?, reason=? WHERE rowid=?",
                           [item.accepted ? "sent" : "rejected", item.rejectionReason, row.id])
            }
        }
        result.sent += answer.accepted
        result.rejected += answer.ignored
        if answer.dailyLimitReached {
            result.warning = "Last.fm daily scrobble limit reached"
            return false
        }
        return true
    }
}
