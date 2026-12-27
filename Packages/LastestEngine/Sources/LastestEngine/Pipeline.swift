import Foundation
import LastestCounts
import LastestPlays

/// The recorder's event file as plays, plus the periods in which the recorder was alive.
struct Listener {
    let now: Double
    let periods: [ListenerPeriods.Span]
    let gaps: [ListenerPeriods.Span]
    let damaged: [Double]
    let plays: [MacPlay]

    /// `now` must be taken before the file is read, so that the file is complete up to that moment.
    init(events: [MusicEvent], alive: Double?, now: Double) {
        self.now = now
        periods = ListenerPeriods.periods(events, alive: alive)
        gaps = ListenerPeriods.gaps(events)
        damaged = events.filter { $0.kind == "damaged" }.map(\.at)
        plays = MacPlays.build(events, now: now)
    }

    /// The periods in which a Mac play may have been missed, for a snapshot and the plays it brings in late.
    func blind(until snap: Double) -> [ListenerPeriods.Span] {
        guard let first = periods.first, let last = periods.last else { return [.init(from: -.infinity, to: .infinity)] }
        return [.init(from: -.infinity, to: first.from)] + gaps
            + (last.to < snap ? [.init(from: last.to, to: .infinity)] : [])
    }
}

/// Joins Mac plays and library counts into the ledger. Sends nothing.
struct Pipeline {
    static let slack = Counts.slack
    static let warmup = 900.0      // a track that already played when the recorder first started is not in its file
    static let maxWait = 86400.0   // after this long, missing proof about the Mac counts as "the recorder was not running"
    static let tooMany = 2000      // more new plays than this in one snapshot: a merged library, not worth a row each

    static let noListener = "listener was not running, cannot subtract Mac plays"
    static let notCovered = "listener was not running during this whole period, cannot subtract Mac plays"
    static let onMac = "same track was playing on the Mac at the same time"
    static let maybeMac = "may be a Mac play of this track whose end was not seen"
    static let late = "reached this library late through iCloud"
    static let estimated = "the time of this play is an estimate"
    static let otherCopy = "a Mac play with another title ended at the same moment"

    enum Basis: String { case empty, listener, noLog = "no log" }

    struct Result: Equatable {
        var added = 0
        /// Snapshots that cannot be judged yet.
        var waiting = 0
        var warnings: [String] = []
    }

    let db: Database
    let listener: Listener
    /// See `EngineSettings.holdEstimatedPlays`.
    let holdsEstimates: Bool
    private var ledger: Ledger { Ledger(db: db) }

    init(db: Database, listener: Listener, holdsEstimates: Bool) {
        self.db = db
        self.listener = listener
        self.holdsEstimates = holdsEstimates
    }

    /// Every closed play that passes the Last.fm rule. A play that is there already stays as it is.
    func addMac() throws -> Int {
        try db.transaction {
            try listener.plays.filter { $0.ok && !$0.isOpen }.filter { p in
                try ledger.add(.mac, NewPlay(ts: p.start, title: p.title, artist: p.artist, album: p.album, dur: p.dur,
                                             pid: p.pid), p.hold == nil ? .wouldSend : .held, p.hold, now: listener.now)
            }.count
        }
    }

    /// Mac plays during a pause are closed for good. Call it before anything is promoted.
    func closePaused(_ pauses: [PausePeriod]) throws {
        guard !pauses.isEmpty else { return }
        try db.transaction {
            for p in listener.plays where p.ok && !p.isOpen && pauses.contains(where: { $0.overlaps(p.start, p.end) }) {
                try db.run("UPDATE scrobbles SET status='rejected', reason=? WHERE source='mac' AND ts=? AND title=? AND artist=? "
                           + "AND status IN ('would_send','held')", [Reason.paused, Int(p.start), p.title, p.artist])
            }
        }
    }

    /// Remembers where counting starts. Call before a new snapshot is taken: older ones hold no count changes.
    static func begin(_ db: Database, now: Double) throws {
        try db.transaction {
            guard try db.rows("SELECT 1 FROM snap_done LIMIT 1", [], { _ in }).isEmpty else { return }
            let first = try db.rows("SELECT min(prev_snap_at) FROM count_change") { $0.double(0) }.first ?? nil
            guard let at = try first ?? LibraryStore(db: db).lastGoodSnapshot() else { return }
            try db.run("INSERT INTO snap_done VALUES(?,NULL,?,'begin',0,NULL)", [at, now])
        }
    }

    /// Processes each good snapshot once, oldest first.
    ///
    /// The rows of a snapshot, the Mac plays it used up and its marker are committed together, so a crash cannot make
    /// it count twice.
    func addCounts() throws -> Result {
        var result = Result()
        try Self.begin(db, now: listener.now)  // after a first ever snapshot
        guard let start = try db.rows("SELECT min(snap_at) FROM snap_done", [], { $0.double(0) }).first ?? nil else { return result }
        let snaps = try db.rows("SELECT at FROM lib_snap WHERE error IS NULL AND at>=? ORDER BY at", [start]) { $0.double(0) ?? 0 }
        for (prev, snap) in zip(snaps, snaps.dropFirst()) {
            let goOn = try db.transaction {
                guard try db.rows("SELECT 1 FROM snap_done WHERE snap_at=?", [snap], { _ in }).isEmpty else { return true }
                return try process(prev: prev, snap: snap, &result)
            }
            if goOn { continue }
            let done = Set(try db.rows("SELECT snap_at FROM snap_done") { $0.double(0) ?? 0 })
            result.waiting = snaps.filter { $0 >= snap && !done.contains($0) }.count
            break  // keep the order, so everything before the last marker has been compared
        }
        return result
    }

    /// False when it is too early to judge this snapshot.
    private func process(prev: Double, snap: Double, _ result: inout Result) throws -> Bool {
        let changes = try changes(at: snap)
        var basis = Basis.empty, note: String?, derived: [CountPlay] = []
        if !changes.isEmpty {
            guard let known = self.basis(prev: prev, snap: snap) else { return false }
            basis = known
            let total = changes.reduce(0) { $0 + $1.countAfter - ($1.countBefore ?? 0) }
            if total > Self.tooMany {
                note = "\(total) new plays on \(changes.count) tracks in one library snapshot, none added"
            } else {
                derived = try derive(changes, prev: prev, snap: snap, basis: basis)
                note = Counts.totalGuard(derived)
                if let note { for i in derived.indices { derived[i].hold(note) } }
                // After the guards, which count what would be sent
                if holdsEstimates {
                    for i in derived.indices where !derived[i].exact && derived[i].status == .wouldSend { derived[i].hold(Self.estimated) }
                }
            }
            if let note { result.warnings.append(note) }
        }
        let added = try derived.filter { p in
            try ledger.add(.counts, NewPlay(ts: Double(p.ts), title: p.title, artist: p.artist, album: p.album, dur: p.dur,
                                            pid: p.pid, exact: p.exact),
                           p.status == .held ? .held : .wouldSend, p.reason, now: listener.now)
        }.count
        try db.run("INSERT INTO snap_done VALUES(?,?,?,?,?,?)", [snap, prev, listener.now, basis.rawValue, added, note])
        result.added += added
        return true
    }

    private func changes(at snap: Double) throws -> [CountChange] {
        let moved = Set(try db.rows("SELECT pid FROM lib_change WHERE seen_at=?", [snap]) { $0.text(0) ?? "" })
        return try db.rows("SELECT pid,snap_at,prev_snap_at,name,artist,album,dur,cloud,count_before,count_after,played "
                           + "FROM count_change WHERE snap_at=? ORDER BY pid", [snap]) {
            let pid = $0.text(0) ?? ""
            return CountChange(pid: pid, snapAt: $0.double(1) ?? 0, prevSnapAt: $0.double(2) ?? 0, name: $0.text(3),
                               artist: $0.text(4), album: $0.text(5), dur: $0.double(6), cloud: $0.text(7),
                               countBefore: $0.int(8), countAfter: $0.int(9) ?? 0, played: $0.double(10),
                               moved: moved.contains(pid))
        }
    }

    /// Whether the recorder can vouch for the Mac plays of one snapshot. nil when that is not known yet. With
    /// `.listener` there can still be gaps, see `Listener.blind`.
    private func basis(prev: Double, snap: Double) -> Basis? {
        // A Mac play that ended around the snapshot may not be written down yet
        guard listener.now >= snap + Self.slack else { return nil }
        guard let first = listener.periods.first, let last = listener.periods.last, prev >= first.from + Self.warmup else {
            return .noLog
        }
        // Without a heartbeat after the snapshot the last events may still be missing
        return listener.now - snap < Self.maxWait && last.to < snap ? nil : .listener
    }

    private func derive(_ changes: [CountChange], prev: Double, snap: Double, basis: Basis) throws -> [CountPlay] {
        guard basis == .listener else {
            var spent: [Double: String] = [:]
            var derived = Counts.derive(changes: changes, macPlays: [], now: listener.now, spent: &spent)
            for i in derived.indices { derived[i].hold(Self.notCovered) }
            return derived
        }

        let mac = listener.plays
        let inputs = mac.map {
            MacPlayInput(start: $0.start, end: $0.end, title: $0.title, artist: $0.artist, pid: $0.pid, ok: $0.ok,
                         finished: $0.finished, hold: $0.hold, run: $0.run)
        }
        let played = Dictionary(changes.map { ($0.pid, $0.played ?? 0) }) { $1 }
        // Mac plays from before the recorder took over were counted in an earlier snapshot
        let since = (try db.rows("SELECT max(snap_at) FROM snap_done WHERE basis IN ('begin','log','no log')") {
            $0.double(0)
        }.first.flatMap { $0 } ?? 0) - Self.slack
        let before = Dictionary(try db.rows("SELECT start,pid FROM mac_spent") { ($0.double(0) ?? 0, $0.text(1) ?? "") }) { $1 }
        var spent = before
        var derived = Counts.derive(changes: changes, macPlays: inputs, now: listener.now, spent: &spent, since: since)
        holdDoubtful(&derived, runs: Counts.scrobbledRuns(inputs), played: played, prev: prev, snap: snap, since: since,
                     spent: &spent)

        // On a held Mac play the library has the last word
        let known = try Known(db, rows: "NOT (source='mac' AND status='held')")
        let blind = listener.blind(until: snap)
        for i in derived.indices where derived[i].status == .wouldSend {
            let p = derived[i], date = played[p.pid] ?? 0
            let (from, to) = p.exact ? (Double(p.ts), date) : (prev, snap)
            if let double = known.find(Double(p.ts), p.title, p.artist, dur: p.dur) {
                derived[i].hold(double)
            } else if blind.contains(where: { $0.from < to && $0.to > from }) {
                derived[i].hold(Self.noListener)
            } else if date <= prev - Self.slack {
                derived[i].reason = Self.late
            }
        }
        let late = Set(played.filter { $0.value <= prev - Self.slack }.keys)
        if let note = Counts.lateGuard(derived, late: late) {
            for i in derived.indices where late.contains(derived[i].pid) { derived[i].hold(note) }
        }
        for (start, pid) in spent where before[start] == nil {
            try db.run("INSERT OR IGNORE INTO mac_spent VALUES(?,?,?)", [start, pid, snap])
        }
        return derived
    }

    /// Holds what may be a Mac play that was not subtracted. The Mac scrobbles a play from the halfway point, but its
    /// end can be unclear: skipped, asleep, or cut in pieces by a long pause. Pieces of one run-through go together.
    private func holdDoubtful(_ derived: inout [CountPlay], runs: Set<Double>, played: [String: Double], prev: Double,
                              snap: Double, since: Double, spent: inout [Double: String]) {
        let scrobbled = listener.plays.filter { runs.contains($0.run) }
        let used = Set(scrobbled.filter { spent[$0.start] != nil }.map(\.run))
        var heard: [Double: Double] = [:]  // run to seconds listened over all its pieces
        for m in scrobbled { heard[m.run, default: 0] += m.listened }

        // Runs that ended early in this period, or played (almost) whole before it and were never counted
        var doubtful: [(run: Double, pieces: [MacPlay])] = []
        for m in scrobbled where !used.contains(m.run) && m.end > since {
            let whole = m.finished || m.dur.map { heard[m.run]! >= $0 - Counts.moment } ?? false
            guard whole && m.end <= prev - Self.slack
                    || !m.finished && m.until > prev - Self.slack && m.end <= snap + Self.slack else { continue }
            if let i = doubtful.firstIndex(where: { $0.run == m.run }) {
                doubtful[i].pieces.append(m)
            } else {
                doubtful.append((m.run, [m]))
            }
        }

        // The exact ones first: they know best which run is theirs
        for i in derived.indices.filter({ derived[$0].exact }) + derived.indices.filter({ !derived[$0].exact })
        where derived[i].status == .wouldSend {
            let p = derived[i], key = NameKey(title: p.title, artist: p.artist)
            func same(_ m: MacPlay) -> Bool { (m.pid.map { !$0.isEmpty && $0 == p.pid } ?? false) || m.key == key }

            var reason: String?, run: Double?
            if p.exact {  // the library itself says that a play ended at this moment
                let date = played[p.pid] ?? 0
                for m in scrobbled {
                    if same(m) {
                        if Double(p.ts) + Counts.moment < m.end && date - Counts.moment > m.start {
                            (reason, run) = (Self.onMac, m.run)
                            break
                        }
                        if m.end - Self.slack <= date && date <= m.until + Self.slack {
                            (reason, run) = (Self.maybeMac, m.run)  // no break: a later piece may overlap for sure
                        }
                    } else if reason == nil && abs(m.end - date) <= Counts.moment && spent[m.start] == nil {
                        reason = Self.otherCopy
                    }
                }
            } else if let match = doubtful.first(where: { $0.pieces.contains(where: same) }) {
                (reason, run) = (Self.maybeMac, match.run)
            }
            guard let reason else { continue }
            derived[i].hold(reason)
            if let run, let at = doubtful.firstIndex(where: { $0.run == run }) {
                for m in doubtful.remove(at: at).pieces { spent[m.start] = p.pid }
            }
        }
    }
}

extension CountPlay {
    mutating func hold(_ why: String) {
        if status == .held, let own = reason, !own.isEmpty { reason = "\(own); \(why)" } else { reason = why }
        status = .held
    }
}
