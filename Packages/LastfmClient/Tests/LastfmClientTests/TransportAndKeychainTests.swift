import Foundation
import Testing
@testable import LastfmClient

/// Stands in for the network underneath URLSession.
private final class Stub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if request.url!.path == "/fail" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let type = request.value(forHTTPHeaderField: "Content-Type") ?? ""
        let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("\(request.httpMethod!) \(type)".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct TransportTests {
    private var transport: URLSessionTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Stub.self]
        return URLSessionTransport(configuration: configuration)
    }

    @Test func aStatusIsAnAnswer() async throws {
        let r = try await transport.send(HTTPRequest(url: URL(string: "https://example.invalid/ok")!,
                                                     method: "POST", body: Data("a=1".utf8), timeout: 5))
        #expect(r.status == 403)
        #expect(String(decoding: r.body, as: UTF8.self) == "POST application/x-www-form-urlencoded")
    }

    @Test func networkFailureIsAURLError() async {
        await #expect(throws: URLError.self) {
            try await transport.send(HTTPRequest(url: URL(string: "https://example.invalid/fail")!,
                                                 method: "GET", timeout: 5))
        }
    }
}

private final class FakeKeychain: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    var items: [String: Data] = [:]
    var broken = false
    var refuses = ""  // this account cannot be written

    private func check() throws { if broken { throw KeychainError(status: -25308) } }
    func read(service: String, account: String) throws -> Data? {
        try check()
        return lock.withLock { items["\(service)/\(account)"] }
    }
    func write(_ data: Data, service: String, account: String) throws {
        try check()
        if account == refuses { throw KeychainError(status: -25308) }
        lock.withLock { items["\(service)/\(account)"] = data }
    }
    func delete(service: String, account: String) throws {
        try check()
        lock.withLock { items["\(service)/\(account)"] = nil }
    }
}

struct KeychainStoreTests {
    @Test func storesPerServiceAndItem() throws {
        let fake = FakeKeychain()
        let a = KeychainStore(service: "test.a", backend: fake)
        let b = KeychainStore(service: "test.b", backend: fake)
        for item in KeychainStore.Item.allCases { try a.set("value \(item.rawValue) é", for: item) }
        #expect(try a.value(.apiKey) == "value api-key é")
        #expect(try a.value(.sharedSecret) == "value shared-secret é")
        #expect(try a.value(.sessionKey) == "value session-key é")
        #expect(try b.value(.apiKey) == nil)
        try a.set("new", for: .apiKey)
        #expect(try a.value(.apiKey) == "new")
        try a.set(nil, for: .apiKey)
        try a.set("", for: .sessionKey)
        #expect(fake.items.keys.sorted() == ["test.a/session-name", "test.a/shared-secret"])
    }

    @Test func aSessionKeyNeverGetsAnotherUsersName() throws {
        let fake = FakeKeychain()
        let store = KeychainStore(service: "test", backend: fake)
        try store.setSession(Session(name: "one", key: "key-one"))
        #expect(try store.value(.sessionName) == "one" && store.value(.sessionKey) == "key-one")
        for item in ["session-name", "session-key"] {
            fake.refuses = item
            #expect(throws: KeychainError.self) { try store.setSession(Session(name: "two", key: "key-two")) }
            #expect(try store.value(.sessionKey) == nil)
        }
        fake.refuses = ""
        try store.setSession(nil)
        #expect(fake.items.isEmpty)
    }

    @Test func aLockedKeychainThrowsInsteadOfLookingEmpty() {
        let fake = FakeKeychain()
        fake.broken = true
        #expect(throws: KeychainError(status: -25308)) {
            try KeychainStore(service: "test", backend: fake).value(.apiKey)
        }
    }
}
