import Foundation

/// The track Music plays at this moment, and whether it counts for Last.fm yet.
public struct NowPlaying: Codable, Equatable, Sendable {
    public enum Verdict: String, Codable, Sendable {
        case willScrobble, counted, tooShort, noLength
        /// Recorded, but not sent: somebody paused, or sending is off.
        case paused, notSent
        /// The Last.fm app runs, and it scrobbles Mac plays itself.
        case leftToLastfmApp
    }

    public var title: String
    public var artist: String
    public var listened: Double
    public var duration: Double?
    public var verdict: Verdict
    public var album: String?
    public var pid: String?

    public init(title: String, artist: String, listened: Double, duration: Double?, verdict: Verdict, album: String? = nil,
                pid: String? = nil) {
        self.title = title
        self.artist = artist
        self.listened = listened
        self.duration = duration
        self.verdict = verdict
        self.album = album
        self.pid = pid
    }
}

/// The Last.fm rule: longer than 30 seconds, and heard for half its length or 4 minutes, whichever comes first.
public func passesRule(duration: Double?, listened: Double) -> Bool {
    guard let duration, duration > 30 else { return false }
    return listened >= min(duration / 2, 240)
}

/// A line of mac-events.jsonl: a track event has a state, a system event has a name.
struct MacEvent: Decodable {
    var at: Double
    var event: String?
    var state: String?
    var name: String?
    var artist: String?
    var album: String?
    var total_ms: Double?
    var pid: String?
    var last_alive: Double?
}

/// A small version of the engine's play detection, only for the line in the popover. What gets scrobbled is decided
/// by the engine; nothing here has any influence on that.
enum MacEvents {
    static let duplicate = 1.0, lateStop = 2.0, longPause = 1800.0, endSlack = 3.0, stuck = 60.0

    /// Lines that cannot be read are skipped: a write in progress, or the first line of a tail that is cut in half.
    static func parse(_ data: Data) -> [MacEvent] {
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(MacEvent.self, from: Data($0)) }
    }

    private struct Play {
        var name: String, artist: String, album: String?, pid: String?, duration: Double?
        var since: Double?       // start of the running interval, nil when not playing
        var end: Double
        var total = 0.0          // listened in closed intervals
        var before = 0.0         // listened in an earlier part of the same run-through
        var beforeCounted = false

        init(_ e: MacEvent) {
            name = e.name ?? ""
            artist = e.artist ?? ""
            album = e.album
            pid = e.pid
            since = e.at
            end = e.at
            learn(e)
        }

        mutating func learn(_ e: MacEvent) {
            if duration == nil, let ms = e.total_ms, ms > 0 { duration = ms / 1000 }
            album = album ?? e.album
            pid = pid ?? e.pid
        }

        func same(_ e: MacEvent) -> Bool {
            if let pid, let other = e.pid { return pid == other }
            return e.name.map { songKey($0, e.artist ?? "") == songKey(name, artist) } ?? false
        }

        func listened(_ at: Double) -> Double {
            let t = total + (since.map { max(0, at - $0) } ?? 0)
            return duration.map { min(t, $0 + 1) } ?? t
        }

        /// "Playing" long past the end of the track: a notification was missed and nobody knows what plays now.
        func ranPast(_ at: Double) -> Bool {
            guard let since, let duration else { return false }
            return at - since > max(0, duration - total) + MacEvents.stuck
        }

        mutating func close(_ at: Double) {
            guard let from = since else { return }
            total = listened(max(at, from))
            end = max(at, from)
            since = nil
        }

        /// The rest of a listen that has counted already does not count again.
        func continuesCounted(_ at: Double) -> Bool {
            guard beforeCounted, let duration else { return false }
            let t = listened(at)
            return t < duration - MacEvents.endSlack && before + t <= duration + MacEvents.stuck
        }

        func verdict(_ at: Double) -> NowPlaying.Verdict {
            guard let duration else { return .noLength }
            if duration <= 30 { return .tooShort }
            return passesRule(duration: duration, listened: listened(at)) || continuesCounted(at) ? .counted : .willScrobble
        }
    }

    /// nil when Music is paused, stopped, or when it is not certain that it still plays.
    static func nowPlaying(_ events: [MacEvent], now: Double) -> NowPlaying? {
        var current: Play?
        var lastTrack: MacEvent?
        var previousAt = 0.0
        for e in events {
            if let event = e.event {
                // The Mac slept or the listener was restarted: what Music does now is unknown until its next event.
                if event == "sleep" { current?.close(e.at) }
                if event == "start" { current?.close(min(max(previousAt, e.last_alive ?? 0), e.at)) }
                lastTrack = nil
            } else if e.state == "Playing" {
                let same = current?.same(e) ?? false
                let repeated = same && lastTrack?.state == "Playing" && e.at - (lastTrack?.at ?? 0) <= duplicate
                lastTrack = e
                if same, var play = current {
                    play.learn(e)
                    let heard = play.listened(e.at), length = play.duration ?? .infinity
                    let gap = play.since == nil ? e.at - play.end : 0
                    if repeated {
                        current = play
                    } else if heard + (play.continuesCounted(e.at) ? play.before : 0) >= 0.9 * length || gap > longPause {
                        var next = Play(e)
                        next.name = play.name
                        next.artist = play.artist
                        next.duration = next.duration ?? play.duration
                        if heard < length - endSlack {
                            next.before = heard + (play.continuesCounted(e.at) ? play.before : 0)
                            next.beforeCounted = play.verdict(e.at) == .counted
                        }
                        current = next
                    } else {
                        if play.since == nil { play.since = e.at }
                        current = play
                    }
                } else {
                    current = e.name == nil ? nil : Play(e)
                }
            } else if e.state == "Paused" || e.state == "Stopped" {
                lastTrack = e
                if let play = current {
                    let other = (e.name != nil || e.pid != nil) && !play.same(e)
                    // The stop of the previous track can arrive just after the start of this one. It ends nothing.
                    if !(other && play.since != nil && e.at - play.since! < lateStop) {
                        current?.close(e.at)
                        if other { current = nil }
                    }
                }
            }
            previousAt = e.at
        }
        guard let play = current, play.since != nil, !play.ranPast(now) else { return nil }
        return NowPlaying(title: play.name, artist: play.artist, listened: play.listened(now), duration: play.duration,
                          verdict: play.verdict(now), album: play.album, pid: play.pid)
    }
}

/// Title and artist without case, accents, spaces and punctuation, to recognise the same song.
func songKey(_ title: String, _ artist: String) -> String {
    [title, artist].map { text in
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }.joined(separator: "\u{1F}")
}
