import Foundation

/// No case carries keys, request bodies or URLs, so errors are safe to log.
public enum LastfmError: Error, Equatable, Sendable {
    /// The request was never built or posted (empty or oversized batch, no session key, refused by the
    /// transport).
    case invalidRequest(String)
    /// The request certainly never reached Last.fm (no network, no DNS, no connection, bad certificate).
    case notDelivered(String)
    /// The request may have been stored. For a scrobble: never send these tracks again by itself.
    /// A lost scrobble is better than a double one.
    case outcomeUnknown(String)
    /// Errors 4, 9, 10, 13, 26 and 33: refused as a whole, nothing stored. Stop sending until a human has looked.
    case authentication(code: Int)
    /// Error 29: refused as a whole, nothing stored. Try again in a later run.
    case rateLimited
    /// Another Last.fm error on a call that stores nothing (history, login). Scrobble uses `outcomeUnknown`.
    case api(code: Int, message: String)
    /// Unreadable or unexpected answer on a call that stores nothing.
    case badResponse(String)

    static let authMessages = [4: "authentication failed", 9: "invalid session", 10: "invalid API key",
                               13: "invalid signature", 26: "API key suspended",
                               33: "the owner of the API key has no active Pro subscription"]
    static let rateLimitCode = 29

    /// True only when it is certain that Last.fm stored nothing.
    public var nothingStored: Bool {
        switch self {
        case .invalidRequest, .notDelivered, .authentication, .rateLimited: true
        case .outcomeUnknown, .api, .badResponse: false
        }
    }

    /// `auth.getSession` before the user has approved the token in the browser.
    public var isTokenNotApproved: Bool {
        if case .api(14, _) = self { true } else { false }
    }
}

extension LastfmError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidRequest(let why), .notDelivered(let why), .outcomeUnknown(let why), .badResponse(let why): why
        case .authentication(let code): "Last.fm error \(code): \(Self.authMessages[code] ?? "authentication failed")"
        case .rateLimited: "Last.fm rate limit"
        case .api(let code, let message): "Last.fm error \(code): \(message)"
        }
    }
}
