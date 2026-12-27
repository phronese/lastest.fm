import Foundation

/// iPhone and iPad plays, derived from play counts that rose in the Music library, minus what this Mac played.
///
/// The library syncs counts from every device through iCloud. It does not say which device played, and it gives a
/// time for the last play only. The danger: iCloud merges or restores counts, the counts jump without anybody
/// listening, and Last.fm fills with doubles. A wrong scrobble is worse than a lost one, so anything that does not
/// look like plain listening is held for a human:
///
/// - New track with an existing count: a track that is added or matched again brings its old count along. Only a
///   last-played date after the previous snapshot is real listening.
/// - More than 5 plays of one track in one snapshot: that is what a merge looks like.
/// - Count rose without a new play date: real listening moves both, a merge often moves only the count. "New" means
///   that the date moved, not that it is recent: iPhone plays can arrive more than ten hours late.
/// - Older than 13 days: Last.fm refuses scrobbles older than about two weeks.
/// - `totalGuard`, over 150 plays in one snapshot: many small rises pass every check per track, but point to a merge.
/// - `lateGuard`, over 50 tracks in one snapshot with a date from before the previous one: a merge can restore old
///   dates along with old counts.
///
/// A Mac play is subtracted once. The caller keeps which ones have been (`spent`), because the count of a Mac play
/// can also reach the library after the next snapshot.
///
/// Tracks of 30 seconds or less, or without a duration, are skipped because Last.fm does not accept them.
public enum Counts {
    /// Seconds between the library's clock and the Mac play's own times.
    public static let slack = 120.0
    /// The same, when it must be the same moment.
    public static let moment = 10.0
    public static let maxPerTrack = 5
    public static let maxLateTracks = 50
    public static let maxPerSnapshot = 150
    public static let maxAge = 13.0 * 86400

    static let newTrack = "new track with an existing count"
    static let noNewDate = "count rose without a new play date"
    static let tooOld = "too old for Last.fm"
    static let sameMoment = "same song counted twice at the same moment"

    /// Run-throughs of which the Mac scrobbles a piece. Without one, the library count is the only trace.
    public static func scrobbledRuns(_ macPlays: [MacPlayInput]) -> Set<Double> {
        Set(macPlays.filter { $0.ok && ($0.hold ?? "").isEmpty }.map(\.run))
    }

    /// The plays behind `changes`, oldest first.
    ///
    /// - spent: start of a Mac play to the pid it was subtracted from, from earlier snapshots. Extended here. Save it
    ///   together with the result, or the same Mac play is subtracted twice or never.
    /// - since: Mac plays that ended at or before this were already counted when counting began.
    ///
    /// The caller still has to apply `totalGuard` and `lateGuard`, and should refuse absurd rises (thousands of
    /// plays) before calling, because this makes one play per count.
    public static func derive(changes: [CountChange], macPlays: [MacPlayInput], now: Double,
                              spent: inout [Double: String], since: Double = 0) -> [CountPlay] {
        let runs = scrobbledRuns(macPlays)
        let raised = Set(changes.map(\.pid))
        var used: [SongKey: Set<Int>] = [:]  // start times already given out
        var out: [CountPlay] = []
        let ordered = stableSorted(changes) {
            $0.snapAt != $1.snapAt ? $0.snapAt < $1.snapAt : codePointsPrecede($0.pid, $1.pid)
        }
        for change in ordered {
            let mac = sameTrack(change, macPlays, raised)
            // Unfinished plays only count if the Mac scrobbles that run-through itself
            let free = mac.filter {
                spent[$0.start] == nil && $0.end > since && ($0.finished || runs.contains($0.run))
            }
            out += plays(of: change, mac: mac, free: free, spent: &spent, used: &used, now: now)
        }
        return stableSorted(out) {
            $0.ts != $1.ts ? $0.ts < $1.ts : codePointsPrecede($0.title ?? "", $1.title ?? "")
        }
    }

    /// A reason to hold the whole batch when one snapshot yields too many plays, else nil.
    public static func totalGuard(_ derived: [CountPlay]) -> String? {
        var perSnapshot: [Double: Int] = [:]
        for play in derived where play.status == .wouldSend { perSnapshot[play.snapAt, default: 0] += 1 }
        let most = perSnapshot.values.max() ?? 0
        guard most > maxPerSnapshot else { return nil }
        return "\(most) plays from one library snapshot, more than \(maxPerSnapshot): probably a library or iCloud merge"
    }

    /// A reason to hold the plays of `late` (pids whose date is from before the previous snapshot), else nil.
    public static func lateGuard(_ derived: [CountPlay], late: Set<String>) -> String? {
        let count = Set(derived.filter { $0.status == .wouldSend && late.contains($0.pid) }.map(\.pid)).count
        guard count > maxLateTracks else { return nil }
        return "\(count) tracks with an old play date in one library snapshot, more than \(maxLateTracks): probably a merge"
    }

    /// Mac plays of this track: same pid, else same title and artist. A play whose own pid also rose belongs to that
    /// other copy of the song. A play with a pid nobody knows (a stream) still counts by name, so that it cannot come
    /// back as an iPhone play.
    private static func sameTrack(_ change: CountChange, _ macPlays: [MacPlayInput],
                                  _ raised: Set<String>) -> [MacPlayInput] {
        let key = SongKey(title: change.name, artist: change.artist)
        return macPlays.filter { play in
            if let pid = play.pid, !pid.isEmpty, pid == change.pid { return true }
            return play.key == key && !(play.pid.map(raised.contains) ?? false)
        }
    }

    /// The Mac plays, out of those not used before, that explain this rise. The one the play date points at, if any,
    /// comes first. The library's date is within a second of the moment Music left the track, so an unfinished play
    /// that ended at that date is certainly the one counted. Otherwise only plays with a natural end since the
    /// previous snapshot count. A play that ended just after the snapshot is left for the next one, unless the date
    /// proves that this one already has it.
    private static func subtract(_ change: CountChange, free: [MacPlayInput],
                                 rise: Int) -> (dated: MacPlayInput?, explained: [MacPlayInput]) {
        func off(_ play: MacPlayInput) -> Double { abs(play.end - (change.played ?? 0)) }

        let dated = free.indices.filter { off(free[$0]) <= (free[$0].finished ? slack : moment) }
            .min { off(free[$0]) < off(free[$1]) }
        let rest = stableSorted(free.indices.filter {
            $0 != dated && free[$0].finished
                && change.prevSnapAt - slack < free[$0].end && free[$0].end <= change.snapAt
        }.map { free[$0] }) { $0.end < $1.end }
        guard let dated else { return (nil, Array(rest.prefix(max(0, rise)))) }
        return (free[dated], [free[dated]] + rest.prefix(max(0, rise - 1)))
    }

    private static func plays(of change: CountChange, mac: [MacPlayInput], free: [MacPlayInput],
                              spent: inout [Double: String], used: inout [SongKey: Set<Int>],
                              now: Double) -> [CountPlay] {
        guard let dur = change.dur, dur > 30 else { return [] }
        let rise = change.countAfter - (change.countBefore ?? 0)
        guard rise > 0 else { return [] }
        let (lastMac, explained) = subtract(change, free: free, rise: rise)
        for play in explained { spent[play.start] = change.pid }
        let elsewhere = rise - explained.count
        guard elsewhere > 0 else { return [] }

        let isNew = change.countBefore == nil
        let played = change.played == 0 ? nil : change.played
        let stale: Bool
        if let played { stale = change.moved.map { !$0 } ?? (played <= change.prevSnapAt - slack) } else { stale = true }
        var hold: String?
        if elsewhere > maxPerTrack {
            hold = "\(elsewhere) plays of one track in one snapshot"
        } else if stale && !isNew {
            hold = noNewDate
        }

        let key = SongKey(title: change.name, artist: change.artist)
        var taken = used[key] ?? []
        var times: [(ts: Int, exact: Bool, reason: String?)] = []  // newest first
        let anchor: Double
        if let lastMac {
            anchor = lastMac.start
        } else if let played, !stale || isNew {
            var ts = Int(played - dur)
            let twin = taken.contains(ts)  // another copy of this song already has this moment
            while taken.contains(ts) { ts -= 1 }
            taken.insert(ts)
            times.append((ts, !twin, twin ? sameMoment : nil))
            anchor = Double(ts)
        } else {
            anchor = change.snapAt  // the play date says nothing about these plays
        }
        times += earlier(than: anchor, count: elsewhere - times.count, dur: dur, prev: change.prevSnapAt, mac: mac,
                         taken: &taken).map { ($0, false, nil) }
        used[key] = taken

        return times.map { ts, exact, ownReason in
            var reason = hold ?? ownReason
            if reason == nil, isNew, !(exact && (played ?? 0) > change.prevSnapAt) { reason = newTrack }
            if reason == nil, Double(ts) < now - maxAge { reason = tooOld }
            return CountPlay(ts: ts, title: change.name, artist: change.artist, album: change.album, dur: dur,
                             pid: change.pid, exact: exact, status: reason == nil ? .wouldSend : .held, reason: reason,
                             snapAt: change.snapAt)
        }
    }

    /// Estimated start times before `anchor`, each one duration before the one after it, clear of Mac plays. What
    /// does not fit after the previous snapshot that way is packed closer together, from that snapshot on. Only when
    /// that is full too does a play land before the snapshot.
    private static func earlier(than anchor: Double, count: Int, dur: Double, prev: Double, mac: [MacPlayInput],
                                taken: inout Set<Int>) -> [Int] {
        func clash(_ ts: Int) -> MacPlayInput? {
            mac.first { Double(ts) < $0.end && Double(ts) + dur > $0.start }
        }

        var out: [Int] = []
        var at = anchor
        var low = Int(prev.rounded(.up))
        for _ in 0..<max(0, count) {
            var ts = Int((at - dur - 1).rounded(.down))
            while true {
                if let play = clash(ts) {
                    ts = Int((play.start - dur - 1).rounded(.down))
                } else if taken.contains(ts) {
                    ts -= 1
                } else {
                    break
                }
            }
            if Double(ts) < prev {
                while Double(low) < anchor {
                    if let play = clash(low) {
                        low = max(low + 1, Int(play.end.rounded(.up)))
                    } else if taken.contains(low) {
                        low += 1
                    } else {
                        break
                    }
                }
                if Double(low) < anchor {
                    taken.insert(low)
                    out.append(low)
                    continue
                }
            }
            taken.insert(ts)
            out.append(ts)
            at = Double(ts)
        }
        return out
    }
}

/// Swift does not promise that sort keeps equal elements in order, and the order decides which play gets which time.
func stableSorted<T>(_ items: [T], by precedes: (T, T) -> Bool) -> [T] {
    items.enumerated().sorted { a, b in
        if precedes(a.element, b.element) { return true }
        if precedes(b.element, a.element) { return false }
        return a.offset < b.offset
    }.map(\.element)
}

/// Plain code point order. Swift's own `<` on strings compares normalised text.
func codePointsPrecede(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
}
