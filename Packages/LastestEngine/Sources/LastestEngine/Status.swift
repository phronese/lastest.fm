import Foundation
import LastestPlays

public struct Problem: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// Sending stopped after Last.fm refused the login or the keys. Needs a person, see `clearStop`.
        case stopped
        case listener, damagedEvents, library, history, sender
        /// Something else also scrobbles to this account.
        case secondWriter
        case lastfmAppRunning
        case unknownOutcome
        case heldPlays
        /// Much or all of this month's Last.fm requests are used, see `RequestUsage`.
        case requestAllowance
        /// A part of the last check failed.
        case failure
    }
    public var kind: Kind
    public var text: String

    public init(_ kind: Kind, _ text: String) {
        self.kind = kind
        self.text = text
    }
}

public struct NowPlaying: Equatable, Sendable {
    public enum Verdict: String, Sendable { case willScrobble, counted, tooShort, noLength }
    public var title: String
    public var artist: String
    public var listened: Double
    public var duration: Double?
    public var verdict: Verdict
    public var album: String?
    public var pid: String?
}

public struct LedgerPlay: Equatable, Identifiable, Sendable {
    public enum Outcome: String, Sendable {
        case sent, waiting, skipped, review, onLastfm, unknown
        /// The Last.fm app ran, and it scrobbles Mac plays itself.
        case leftToLastfmApp
    }
    /// What `approve` and `skip` take.
    public var id: Int64
    public var source: PlaySource
    public var ts: Double
    /// False when the start time is an estimate.
    public var exact: Bool
    public var title: String
    public var artist: String
    public var duration: Double?
    public var outcome: Outcome
    /// The engine's own words.
    public var reason: String?
    public var album: String?
    public var pid: String?
}

/// One moment in the life of the engine, for the menu bar. Times are Unix seconds.
public struct EngineStatus: Equatable, Sendable {
    public var generatedAt: Double
    /// False also in a debug build without the explicit permission.
    public var maySend: Bool
    public var isRunning: Bool
    public var nowPlaying: NowPlaying?
    /// Sent since local midnight.
    public var sentToday: Int
    /// Sent since the start of this calendar week.
    public var sentThisWeek: Int
    /// Last good reading of the Music library, which is where iPhone and iPad plays come from.
    public var lastLibraryCheck: Double?
    public var lastRun: Double?
    public var listenerAlive: Double?
    /// Rows in the ledger per status, as stored.
    public var counts: [String: Int]
    /// Requests to Last.fm this month.
    public var requests: RequestUsage
    /// Most serious first.
    public var problems: [Problem]
    /// Held plays a person can decide on, oldest first. Plays that are on Last.fm already are left out: they cannot be
    /// approved.
    public var held: [LedgerPlay]
    public var recent: [LedgerPlay]
}

extension ScrobbleEngine {
    static let listenerSilent = 600.0  // its heartbeat comes every 30 s
    static let recentCount = 8

    public func status() throws -> EngineStatus {
        let db = try database()
        let now = clock()
        let alive = listenerAlive()
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: now)).timeIntervalSince1970
        let week = Calendar.current.dateInterval(of: .weekOfYear, for: Date(timeIntervalSince1970: now))?.start
            .timeIntervalSince1970 ?? midnight
        func sent(since start: Double) throws -> Int {
            try db.rows("SELECT count(*) FROM scrobbles WHERE status='sent' AND sent_at>=?", [start]) { $0.int(0) ?? 0 }.first ?? 0
        }
        let held = try plays(db, "status='held' AND ts>?", [now - Ledger.maxAge], "ts")
        return EngineStatus(
            generatedAt: now, maySend: settings.maySend, isRunning: current != nil,
            nowPlaying: nowPlaying(now, alive: alive),
            sentToday: try sent(since: midnight), sentThisWeek: try sent(since: week),
            lastLibraryCheck: try LibraryStore(db: db).lastGoodSnapshot(), lastRun: lastReport?.finishedAt,
            listenerAlive: alive, counts: try Ledger(db: db).counts(), requests: try requestUsage(db),
            problems: try problems(db, now, alive: alive),
            held: held.filter { $0.outcome != .onLastfm },
            // Some extra rows, because doubles are left out
            recent: Array(Self.withoutDoubles(try plays(db, "1", [], "ts DESC, rowid DESC LIMIT 60")).prefix(Self.recentCount)))
    }

    func plays(_ db: Database, _ condition: String, _ values: [(any Bindable)?], _ order: String) throws -> [LedgerPlay] {
        try db.rows("SELECT rowid,source,ts,exact,title,artist,dur,status,reason,album,pid FROM scrobbles WHERE \(condition) ORDER BY \(order)",
                    values) { row in
            let reason = row.text(8)
            let outcome: LedgerPlay.Outcome = switch PlayStatus(rawValue: row.text(7) ?? "") {
            case .sent: .sent
            case .rejected: reason == Reason.appRuns ? .leftToLastfmApp : .skipped
            case .unknown: .unknown
            case .held: reason?.contains(Reason.onLastfm) == true ? .onLastfm : .review
            default: .waiting
            }
            return LedgerPlay(id: row.int64(0), source: row.text(1) == "mac" ? .mac : .counts, ts: row.double(2) ?? 0,
                              exact: row.int(3) != 0, title: row.text(4) ?? "", artist: row.text(5) ?? "",
                              duration: row.double(6), outcome: outcome, reason: reason, album: row.text(9),
                              pid: row.text(10))
        }
    }

    /// A listen can be in the ledger twice: once sent and once held because it is on Last.fm already. Shown once,
    /// otherwise it looks like a double scrobble.
    static func withoutDoubles(_ plays: [LedgerPlay]) -> [LedgerPlay] {
        let sent = plays.filter { $0.outcome == .sent }
        return plays.filter { p in
            p.outcome != .onLastfm || !sent.contains {
                abs($0.ts - p.ts) < p.duration ?? 60
                    && NameKey(title: $0.title, artist: $0.artist) == NameKey(title: p.title, artist: p.artist)
            }
        }
    }

    private func problems(_ db: Database, _ now: Double, alive: Double?) throws -> [Problem] {
        var out: [Problem] = []
        if let stopReason { out.append(Problem(.stopped, stopReason)) }
        if alive.map({ now - $0 > Self.listenerSilent }) ?? true {
            out.append(Problem(.listener, "plays on this Mac are not being recorded"))
        }
        // The rest comes from the last run. Held plays have their own list.
        out += lastReport?.problems.filter { ![.stopped, .listener, .heldPlays].contains($0.kind) } ?? []
        // Older ones can no longer be found in the history that is fetched, so nothing can be done about them
        let unknown = try db.rows("SELECT count(*) FROM scrobbles WHERE status='unknown' AND ts>? AND coalesce(sent_at, ts)>"
                                  + "coalesce((SELECT at FROM notified WHERE kind=?), 0)",
                                  [now - Double(Self.historyDays) * 86400, Self.unknownSeen]) { $0.int(0) ?? 0 }.first ?? 0
        if unknown > 0 {
            out.append(Problem(.unknownOutcome, "\(unknown) play(s) may or may not have reached Last.fm, not sent again"))
        }
        return out
    }

    /// Only the end of the event file: what plays now does not depend on last week.
    private func nowPlaying(_ now: Double, alive: Double?) -> NowPlaying? {
        guard let alive, now - alive <= Self.listenerSilent,
              let handle = try? FileHandle(forReadingFrom: settings.eventFile) else { return nil }
        defer { try? handle.close() }
        let limit: UInt64 = 64 * 1024
        guard let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        guard var data = try? handle.readToEnd() else { return nil }
        if size > limit, let cut = data.firstIndex(of: 0x0A) { data = Data(data[data.index(after: cut)...]) }

        let plays = MacPlays.build(MusicEvent.parse(data), now: now)
        // Playing far past the end of the track: a notification was missed and nobody knows what plays now
        guard let play = plays.last, play.isOpen, play.dur == nil || now <= play.end + 60 else { return nil }
        let verdict: NowPlaying.Verdict = if let dur = play.dur {
            dur <= 30 ? .tooShort : plays.contains { $0.run == play.run && $0.ok } ? .counted : .willScrobble
        } else { .noLength }
        return NowPlaying(title: play.title, artist: play.artist, listened: play.listened, duration: play.dur, verdict: verdict,
                          album: play.album.isEmpty ? nil : play.album, pid: play.pid)
    }
}
