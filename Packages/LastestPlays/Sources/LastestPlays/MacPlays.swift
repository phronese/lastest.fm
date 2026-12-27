/// One play on this Mac.
public struct MacPlay: Equatable, Sendable {
    public var start: Double       // first "Playing"; the scrobble timestamp
    public var end: Double
    public var until: Double       // latest moment the track may have ended; later than end when the end was not seen
    public var title: String
    public var artist: String
    public var album: String
    public var dur: Double?        // seconds
    public var listened: Double    // seconds
    public var pid: String?
    public var ok: Bool            // passes the Last.fm rule, and no earlier piece of the same listen already did
    public var hold: String?       // why it must not be scrobbled without a human look
    public var finished: Bool      // natural end: Music will have raised the play count
    public var isOpen: Bool        // still playing
    public var key: NameKey
    public var run: Double         // start of the run-through; plays with the same run are one listen, counted once
}

/// Turns the listener's events into plays. Pure logic.
public enum MacPlays {
    static let duplicate = 1.0     // the same notification again within this many seconds is noise
    static let lateStop = 2.0      // the previous track's stop can land this long after the new track's start
    static let replay = 0.9        // "Playing" again after this share of the track is a new play
    static let endSlack = 3.0      // seconds short of the full duration that still count as the natural end
    static let stuck = 60.0        // "playing" this long past the end of the track: a notification was missed
    static let longPause = 1800.0  // a longer pause starts a new piece

    public static let ranPast = "passes only through an interval that ran far past the end of the track"

    /// The Last.fm rule: longer than 30 seconds, and half of it or 4 minutes listened.
    static func passes(_ dur: Double?, _ listened: Double) -> Bool {
        guard let dur else { return false }
        return dur > 30 && listened >= min(dur / 2, 240)
    }

    /// Mac plays, oldest first. A paused play is not open but can still grow when more events arrive.
    public static func build(_ events: [MusicEvent], now: Double) -> [MacPlay] {
        var plays: [Play] = []
        var cur: Play?          // the play of the track that Music has loaded now
        var last: MusicEvent?   // previous track event, for spotting duplicates
        var prevAt = 0.0        // time of the previous event of any kind

        for e in events {
            defer { prevAt = e.at }
            let at = e.at

            if let kind = given(e.kind) {
                if let cur, cur.since != nil {
                    if kind == "sleep" {
                        cur.asleep = !cur.ranPast(at)
                        cur.close(at)
                    } else if kind == "start" || kind == "damaged" {
                        // Nobody watched after the last sign of life, so nothing after it counts as listened.
                        var stop = prevAt
                        if let alive = e.lastAlive, alive >= prevAt { stop = min(alive, at) }
                        cur.close(stop)
                        cur.blindFrom = cur.end
                    }
                }
                last = nil  // a "Playing" after this is news, not a duplicate
                continue
            }

            switch e.state {
            case "Playing":
                let previous = last
                last = e
                guard let old = cur, old.same(e) else {
                    cur?.halt(at)
                    cur = Play(e, title: e.name)
                    if let cur { plays.append(cur) }
                    continue
                }
                old.learn(e)
                if let previous, previous.state == e.state, at - previous.at >= 0, at - previous.at <= duplicate {
                    continue
                }
                old.seeAgain(at)
                let again = old.finished || old.dur.map { old.covered(at) >= replay * $0 } ?? false
                if again || (old.since == nil && at - old.end > longPause) {
                    if old.since != nil { old.halt(at) }
                    guard let new = Play(e, title: given(e.name) ?? old.title) else { continue }
                    new.follow(old)
                    plays.append(new)
                    cur = new
                } else if old.since == nil {
                    old.since = at
                    old.until = nil
                }

            case "Paused", "Stopped":
                last = e
                guard let play = cur else { continue }
                let other = (given(e.name) != nil || given(e.pid) != nil) && !play.same(e)
                if other, let since = play.since, at - since < lateStop {
                    continue  // the previous track's stop, arriving late: it ends nothing
                }
                play.halt(at)
                if other { cur = nil }  // Music moved to another track without playing it

            default:
                break
            }
        }
        return plays.map { $0.row(now) }
    }
}

/// Empty text counts as missing.
private func given(_ text: String?) -> String? {
    text?.isEmpty == false ? text : nil
}

private final class Play {
    var pid: String?
    let title: String, artist: String, album: String
    let key: NameKey
    var dur: Double?
    let start: Double
    var end: Double
    var since: Double?          // start of the running interval, nil when not playing
    var total = 0.0             // listened time in closed intervals
    var sure = 0.0              // the same without intervals that ran far past the end of the track
    var finished = false
    var until: Double?          // latest moment the track may have ended, when that is not the same as end
    var asleep = false          // the Mac went to sleep here while the track was playing
    var blindFrom: Double?      // the listener died here while the track was playing
    var blind = 0.0             // time that passed while the listener was dead, never counted as listened
    var before = 0.0            // track time already covered by earlier plays of the same run-through
    var beforeKnown = 0.0       // the same without time in which the listener was dead
    var beforeOK = false        // one of those earlier plays passes the Last.fm rule
    var run: Double             // start of the first play of the run-through

    init?(_ e: MusicEvent, title: String?) {
        guard let title = given(title) else { return nil }
        self.title = title
        artist = e.artist ?? ""
        album = e.album ?? ""
        key = NameKey(title: title, artist: artist)
        start = e.at
        end = e.at
        since = e.at
        run = e.at
        learn(e)
    }

    /// Duration and id can arrive in a later notification than the first one.
    func learn(_ e: MusicEvent) {
        if dur == nil, let ms = e.totalMs, ms != 0 { dur = ms / 1000 }
        pid = pid ?? given(e.pid)
    }

    /// This play may be the rest of the same run-through as the one before it, see halt().
    func follow(_ old: Play) {
        dur = dur ?? old.dur
        let earlier = old.continues()
        run = earlier ? old.run : old.start
        if !old.finished {
            before = old.listened() + old.blind + (earlier ? old.before : 0)
            beforeKnown = old.known() + (earlier ? old.beforeKnown : 0)
            beforeOK = old.ok() || (earlier && old.beforeOK)
        }
    }

    func same(_ e: MusicEvent) -> Bool {
        if let pid, let other = given(e.pid) { return pid == other }
        guard let name = given(e.name) else { return false }
        return key == NameKey(title: name, artist: e.artist)
    }

    func listened(_ at: Double? = nil) -> Double {
        var t = total
        if let at, let since { t += max(0, at - since) }
        return dur.map { min(t, $0 + 1) } ?? t
    }

    /// Is this the rest of an earlier play's run-through? Not when it is a whole play by itself, or when the pieces
    /// together are clearly longer than the track. Only time that is certain can prove that.
    func continues(_ at: Double? = nil) -> Bool {
        guard let dur else { return false }
        let t = known(at)
        return before > 0 && t < dur - MacPlays.endSlack && beforeKnown + t <= dur + MacPlays.stuck
    }

    /// One run-through is one scrobble: when an earlier piece passed, this one does not count again.
    func ok(_ at: Double? = nil) -> Bool {
        MacPlays.passes(dur, listened(at)) && !(beforeOK && continues(at))
    }

    /// Listened time without intervals that ran far past the end of the track.
    func known(_ at: Double? = nil) -> Double {
        guard let at, let since, !ranPast(at) else { return sure }
        return sure + max(0, at - since)
    }

    /// How far into the track the run-through is, as far as known.
    func covered(_ at: Double) -> Double {
        listened(at) + (continues(at) ? before + blind : 0)
    }

    /// Seconds until the track must have ended, counted from the start of the running interval.
    func left(_ dur: Double) -> Double {
        max(0, dur - total)
    }

    func ranPast(_ at: Double) -> Bool {
        guard let since, let dur else { return false }
        return at - since > left(dur) + MacPlays.stuck
    }

    /// Why a human must look at this play, or nil. The end of the track was missed, and without the time after that
    /// the play does not pass.
    func hold(_ at: Double? = nil) -> String? {
        ok(at) && !MacPlays.passes(dur, known(at)) ? MacPlays.ranPast : nil
    }

    func close(_ time: Double) {
        guard let since else { return }
        let at = max(time, since)
        if ranPast(at) {
            until = at
        } else {
            sure += at - since
        }
        end = dur.map { min(at, since + left($0) + 1) } ?? at
        total = listened(at)
        self.since = nil
    }

    /// First track event after the listener came back or the Mac slept.
    func seeAgain(_ at: Double) {
        if let blindFrom { blind += max(0, at - blindFrom) }
        if blindFrom != nil || asleep { until = at }
        blindFrom = nil
        asleep = false
    }

    /// Music itself stopped, paused or left the track. Decide whether that was the natural end.
    ///
    /// A false "finished" loses an iPhone scrobble, a missed one creates a double. So it is set when:
    /// 1. the play was running until now and listened to all but the last 3 s of the track; or
    /// 2. the track was cut into several plays (long pause, pause in the last 10%) or the listener was dead for part
    ///    of it, and all the pieces together match the duration within 3 s on both sides. A skip hits that window
    ///    only by chance. This also needs a piece that passes the Last.fm rule: without one the Mac scrobbles
    ///    nothing, and the library count is then the only trace of the play.
    /// Sleep and a listener restart never finish a play: Music did not end the track there. A play on hold is never
    /// finished either: whether the track was played to its end is exactly what is not known.
    func halt(_ at: Double) {
        let wasBlind = blindFrom != nil
        let active = since != nil || wasBlind
        seeAgain(at)
        close(at)
        guard active, let dur, hold() == nil else { return }
        let whole = before + listened() + blind
        if listened() >= dur - MacPlays.endSlack {
            finished = true
        } else if abs(whole - dur) <= MacPlays.endSlack && (ok() || beforeOK) {
            finished = true
        }
        if finished && wasBlind {  // the end is when Music left the track, not when the listener died
            end = min(at, end + max(0, dur - listened()) + MacPlays.endSlack)
            until = nil
        }
    }

    func row(_ now: Double) -> MacPlay {
        var end = self.end, finished = self.finished
        if let since {
            end = max(now, since)
            if let dur { end = min(end, since + left(dur) + 1) }
            finished = finished || (ranPast(now) && ok(now) && hold(now) == nil)
        }
        let unseen = asleep || blindFrom != nil || ranPast(now)
        return MacPlay(start: start, end: end, until: max(end, unseen ? now : until ?? end),
                       title: title, artist: artist, album: album, dur: dur, listened: listened(now), pid: pid,
                       ok: ok(now), hold: hold(now), finished: finished, isOpen: since != nil, key: key,
                       // A pause in the last seconds already finished the play; what follows is its tail.
                       run: continues(now) || known(now) <= MacPlays.endSlack ? run : start)
    }
}
