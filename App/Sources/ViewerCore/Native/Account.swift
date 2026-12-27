import Foundation
import LastestEngine
import LastfmClient

/// The user's own API key and the sign-in, in the Keychain. A sign-in belongs to the API key it was made with, so the
/// two change together, and nobody can read a mix of old and new.
final class Account: @unchecked Sendable {
    struct Saved: Equatable {
        var ownKey: ApiKey?
        var session: Session?
    }

    let sharedKey: ApiKey?
    private let keychain: KeychainStore
    private let lock = NSLock()
    /// Read once: after an update macOS can ask for permission each time the Keychain is read.
    private var cache: Saved?

    init(sharedKey: ApiKey?, keychain: KeychainStore) {
        self.sharedKey = sharedKey
        self.keychain = keychain
    }

    func saved() throws -> Saved { try lock.withLock { try load() } }

    /// The user's own key wins.
    func key() throws -> ApiKey? { try saved().ownKey ?? sharedKey }

    /// Empty values when something is missing. The engine then sends nothing.
    func credentials() throws -> Credentials {
        let saved = try saved(), key = saved.ownKey ?? sharedKey
        return Credentials(username: saved.session?.name ?? "", apiKey: key?.key ?? "", sharedSecret: key?.secret ?? "",
                           sessionKey: saved.session?.key ?? "")
    }

    /// The old session goes first and the new one comes last, so a failure halfway leaves nobody signed in instead of a
    /// session with the wrong key.
    func save(ownKey: ApiKey?, session: Session?) throws {
        try lock.withLock {
            cache = nil
            try keychain.setSession(nil)
            try keychain.set(ownKey?.key, for: .apiKey)
            try keychain.set(ownKey?.secret, for: .sharedSecret)
            if let session { try keychain.setSession(session) }
            cache = Saved(ownKey: ownKey, session: session)
        }
    }

    func signOut() throws {
        try lock.withLock {
            cache = nil
            try keychain.setSession(nil)
        }
    }

    private func load() throws -> Saved {
        if let cache { return cache }
        var saved = Saved()
        if let key = try keychain.value(.apiKey), let secret = try keychain.value(.sharedSecret) {
            saved.ownKey = ApiKey(key: key, secret: secret)
        }
        if let name = try keychain.value(.sessionName), let key = try keychain.value(.sessionKey) {
            saved.session = Session(name: name, key: key)
        }
        cache = saved
        return saved
    }
}

/// Keeps everything in memory, for trying the app out and for tests.
public final class MemoryKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func read(service: String, account: String) -> Data? { lock.withLock { items[service + "/" + account] } }
    public func write(_ data: Data, service: String, account: String) { lock.withLock { items[service + "/" + account] = data } }
    public func delete(service: String, account: String) { lock.withLock { items[service + "/" + account] = nil } }
}
