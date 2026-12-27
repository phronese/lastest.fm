import Foundation
import Security

/// Raw access to generic password items, so tests can use a fake instead of the real Keychain.
public protocol KeychainBackend: Sendable {
    /// nil when there is no such item.
    func read(service: String, account: String) throws -> Data?
    /// Adds or replaces.
    func write(_ data: Data, service: String, account: String) throws
    /// Deleting a missing item is not an error.
    func delete(service: String, account: String) throws
}

public struct KeychainError: Error, Equatable, Sendable {
    public var status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }
}

public struct KeychainStore: Sendable {
    public enum Item: String, CaseIterable, Sendable {
        case apiKey = "api-key"
        case sharedSecret = "shared-secret"
        case sessionKey = "session-key"
        /// The user the session key belongs to. Store both with `setSession`.
        case sessionName = "session-name"
    }

    public let service: String
    private let backend: any KeychainBackend

    public init(service: String, backend: any KeychainBackend = SystemKeychain()) {
        self.service = service
        self.backend = backend
    }

    /// nil when not stored, empty or not text. Throws when the Keychain cannot be read (locked, access denied).
    public func value(_ item: Item) throws -> String? {
        guard let data = try backend.read(service: service, account: item.rawValue),
              let text = String(data: data, encoding: .utf8), !text.isEmpty
        else { return nil }
        return text
    }

    /// Stores the key together with its user name. The key goes first and comes last, so after a failure halfway there is
    /// no key instead of one with somebody else's name.
    public func setSession(_ session: Session?) throws {
        try set(nil, for: .sessionKey)
        try set(session?.name, for: .sessionName)
        try set(session?.key, for: .sessionKey)
    }

    /// nil or an empty string removes the item.
    public func set(_ value: String?, for item: Item) throws {
        if let value, !value.isEmpty {
            try backend.write(Data(value.utf8), service: service, account: item.rawValue)
        } else {
            try backend.delete(service: service, account: item.rawValue)
        }
    }
}

public struct SystemKeychain: KeychainBackend {
    public init() {}

    private func query(_ service: String, _ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func read(service: String, account: String) throws -> Data? {
        var q = query(service, account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return out as? Data
    }

    public func write(_ data: Data, service: String, account: String) throws {
        let q = query(service, account)
        let value = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(q.merging(value) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(service: String, account: String) throws {
        let status = SecItemDelete(query(service, account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
