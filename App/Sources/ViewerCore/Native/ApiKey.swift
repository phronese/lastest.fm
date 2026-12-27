import Foundation

/// A Last.fm API key with its shared secret.
public struct ApiKey: Equatable, Sendable, CustomStringConvertible {
    public let key: String
    public let secret: String

    /// nil when one of the two is empty.
    public init?(key: String, secret: String) {
        self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.key.isEmpty || self.secret.isEmpty { return nil }
    }

    public var description: String { "ApiKey(hidden)" }

    /// The key that build.sh compiled in for everybody, if any. Anybody with the app can dig it out, so it is not a secret.
    public static var shared: ApiKey? {
        #if LASTEST_SHARED_KEY
        ApiKey(key: GeneratedKey.key, secret: GeneratedKey.secret)
        #else
        nil
        #endif
    }
}
