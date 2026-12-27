import Foundation

/// Gets a page from the internet. Tests put a fake in its place.
public protocol CoverTransport: Sendable {
    func data(from url: URL) async throws -> Data
}

/// No cookies and nothing kept on disk.
public struct WebTransport: CoverTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    public func data(from url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

/// Apple's public iTunes Search API. No account and no key; Apple does see the artist and the album or title.
struct AppleSearch {
    let transport: any CoverTransport

    /// nil when Apple has no matching cover. Throws when there was no usable answer, so that it can be asked again.
    func artwork(for cover: Cover) async throws -> Data? {
        guard let url = Self.query(cover) else { return nil }
        let answer = try JSONDecoder().decode(Answer.self, from: try await transport.data(from: url))
        guard let artwork = Self.bestMatch(answer.results, cover)?.artwork else { return nil }
        return try await transport.data(from: artwork)
    }

    static func query(_ cover: Cover) -> URL? {
        guard !cover.artist.isEmpty, var parts = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        parts.queryItems = [URLQueryItem(name: "term", value: "\(cover.artist) \(cover.album.isEmpty ? cover.title : cover.album)"),
                            URLQueryItem(name: "entity", value: "song"), URLQueryItem(name: "limit", value: "10")]
        // URLComponents leaves a plus sign as it is, and a server reads that as a space.
        let query = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts.percentEncodedQuery = query
        return parts.url
    }

    struct Answer: Decodable { var results: [Song] }

    struct Song: Decodable {
        var artistName: String?
        var collectionName: String?
        var trackName: String?
        var artworkUrl100: String?

        /// Apple makes any size on request; 100 pixels is too few for the large tile on a Retina screen.
        var artwork: URL? {
            artworkUrl100.flatMap { URL(string: $0.replacingOccurrences(of: "100x100bb", with: "200x200bb")) }
                .flatMap { $0.scheme == "https" ? $0 : nil }
        }
    }

    /// The artist must match, and the album too, or the title when no album is known. A wrong cover is worse than none.
    /// The exact name of the album goes before the same album in another edition.
    static func bestMatch(_ songs: [Song], _ cover: Cover) -> Song? {
        let candidates = songs.filter { $0.artwork != nil && artist($0.artistName ?? "") == artist(cover.artist) }
        if cover.album.isEmpty { return candidates.first { plain($0.trackName ?? "") == plain(cover.title) } }
        return candidates.first { plain($0.collectionName ?? "") == plain(cover.album) }
            ?? candidates.first { plain(edition($0.collectionName ?? "")) == plain(edition(cover.album)) }
    }

    /// Letters and digits only, without case and accents. A name without any stays as it is.
    static func plain(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let letters = folded.filter { $0.isLetter || $0.isNumber }
        return letters.isEmpty ? folded.trimmingCharacters(in: .whitespaces) : letters
    }

    /// "A & B" and "A and B" are the same, and a guest does not change the artist.
    static func artist(_ name: String) -> String {
        plain(name.replacing(/(?i)\s*[\(\[]?\b(feat|ft|featuring)\b\.?\s.*$/, with: "").replacing(/(?i)\sand\s/, with: " & "))
    }

    /// The name of an album without "(Deluxe Edition)", "- Single" and the like.
    static func edition(_ album: String) -> String {
        album.replacing(/(?i)\s*[\(\[][^\)\]]*\b(deluxe|edition|remaster|remastered|expanded|anniversary|bonus)\b[^\)\]]*[\)\]]/, with: "")
            .replacing(/(?i)\s+-\s+(single|ep)\s*$/, with: "")
    }
}
