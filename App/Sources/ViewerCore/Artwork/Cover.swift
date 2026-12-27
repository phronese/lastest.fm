import CryptoKit
import Foundation

/// What is needed to find the cover of a play.
public struct Cover: Hashable, Sendable {
    public let title: String
    public let artist: String
    public let album: String
    /// Persistent ID of the track in the Music library: 16 hexadecimal digits.
    public let pid: String?

    public init?(title: String, artist: String, album: String?, pid: String?) {
        guard !(title.isEmpty && (album ?? "").isEmpty) else { return nil }
        self.title = title
        self.artist = artist
        self.album = album ?? ""
        self.pid = pid.flatMap { $0.wholeMatch(of: /[0-9A-Fa-f]{16}/) == nil ? nil : $0.uppercased() }
    }

    /// One key for all tracks of an album. A track without an album has a key of its own. Punctuation counts, because
    /// some albums are called nothing but "+" or "=".
    public var key: String {
        let parts = album.isEmpty ? ["track", artist, title] : ["album", artist, album]
        let text = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension NowPlaying {
    public var cover: Cover? { Cover(title: title, artist: artist, album: album, pid: pid) }
}

extension RecentPlay {
    public var cover: Cover? { Cover(title: title, artist: artist, album: album, pid: pid) }
}

extension HeldPlay {
    public var cover: Cover? { Cover(title: title, artist: artist, album: album, pid: pid) }
}
