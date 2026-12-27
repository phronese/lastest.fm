import Foundation

public struct Scrobble: Equatable, Sendable {
    public var artist: String
    public var track: String
    /// Start of the play, Unix seconds.
    public var timestamp: Int
    public var album: String?
    /// Seconds. Sent as a whole number (truncated), left out when nil or zero.
    public var duration: Double?

    public init(artist: String, track: String, timestamp: Int, album: String? = nil, duration: Double? = nil) {
        self.artist = artist
        self.track = track
        self.timestamp = timestamp
        self.album = album
        self.duration = duration
    }
}

public struct ScrobbleResult: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public var scrobble: Scrobble
        /// Last.fm's ignoredMessage code, 0 when accepted.
        public var code: Int
        public var message: String

        public var accepted: Bool { code == 0 }

        /// Text for a rejected row, nil when accepted.
        public var rejectionReason: String? {
            guard !accepted else { return nil }
            var text = "Last.fm ignored it, code \(code): \(message)"
            while let last = text.last, last == ":" || last == " " { text.removeLast() }
            return text
        }
    }

    /// One per scrobble, in the order sent.
    public var items: [Item]
    public var accepted: Int { items.filter(\.accepted).count }
    public var ignored: Int { items.count - accepted }
    /// Code 5: stop posting for this run.
    public var dailyLimitReached: Bool { items.contains { $0.code == 5 } }
}

public struct HistoryTrack: Equatable, Sendable {
    public var timestamp: Int
    public var title: String
    public var artist: String

    public init(timestamp: Int, title: String, artist: String) {
        self.timestamp = timestamp
        self.title = title
        self.artist = artist
    }
}

public struct Session: Equatable, Sendable, CustomStringConvertible {
    public var name: String
    public var key: String

    public init(name: String, key: String) {
        self.name = name
        self.key = key
    }

    public var description: String { "Session(name: \(name), key: hidden)" }
}
