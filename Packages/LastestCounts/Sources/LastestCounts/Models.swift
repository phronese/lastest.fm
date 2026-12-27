import Foundation

// All times are Unix seconds.

/// One track whose play count rose between two library snapshots.
public struct CountChange: Hashable, Codable, Sendable {
    public var pid: String
    public var snapAt: Double
    public var prevSnapAt: Double
    public var name: String?
    public var artist: String?
    public var album: String?
    /// Seconds.
    public var dur: Double?
    public var cloud: String?
    /// nil for a track that was not in the library before.
    public var countBefore: Int?
    public var countAfter: Int
    /// The library's last-played date: the end of the last play.
    public var played: Double?
    /// Whether the last-played date moved forward in this snapshot. nil if not known: then only a date after the
    /// previous snapshot counts as new.
    public var moved: Bool?

    public init(pid: String, snapAt: Double, prevSnapAt: Double, name: String?, artist: String?, album: String?,
                dur: Double?, cloud: String? = nil, countBefore: Int?, countAfter: Int, played: Double?,
                moved: Bool? = nil) {
        self.pid = pid
        self.snapAt = snapAt
        self.prevSnapAt = prevSnapAt
        self.name = name
        self.artist = artist
        self.album = album
        self.dur = dur
        self.cloud = cloud
        self.countBefore = countBefore
        self.countAfter = countAfter
        self.played = played
        self.moved = moved
    }
}

/// What deriving needs to know about a play on this Mac.
public struct MacPlayInput: Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var pid: String?
    public var key: SongKey
    /// Passes the Last.fm rule, so the Mac scrobbles it.
    public var ok: Bool
    /// Reached its natural end: Music will have raised the play count.
    public var finished: Bool
    /// Why a human must look first, if so.
    public var hold: String?
    /// Start of the first piece of the same run-through. Pieces with one run are one listen.
    public var run: Double

    public init(start: Double, end: Double, title: String?, artist: String?, pid: String?, ok: Bool, finished: Bool,
                hold: String? = nil, run: Double? = nil) {
        self.start = start
        self.end = end
        self.pid = pid
        self.key = SongKey(title: title, artist: artist)
        self.ok = ok
        self.finished = finished
        self.hold = hold
        self.run = run ?? start
    }
}

/// An iPhone or iPad play derived from a count that rose.
public struct CountPlay: Hashable, Sendable {
    public enum Status: String, Sendable {
        case wouldSend = "would_send"
        case held
    }

    /// Start of the play.
    public var ts: Int
    public var title: String?
    public var artist: String?
    public var album: String?
    public var dur: Double
    public var pid: String
    /// The start follows from the library's date; otherwise it is an estimate.
    public var exact: Bool
    public var status: Status
    public var reason: String?
    public var snapAt: Double
}
