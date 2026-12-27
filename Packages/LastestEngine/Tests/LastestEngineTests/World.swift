import Foundation
import LastestCounts
import LastfmClient
import Testing
@testable import LastestEngine

typealias JSON = [String: Any]

/// A value that tests change while the engine reads it from its own queue.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func change<R>(_ body: (inout T) throws -> R) rethrows -> R { try lock.withLock { try body(&stored) } }
}

/// Stands in for Last.fm. Nothing in these tests can reach the network.
final class FakeLastfm: Transport, @unchecked Sendable {
    typealias Answer = @Sendable ([String: String]) async throws -> HTTPResponse
    struct Post { var request: HTTPRequest, form: [String: String] }

    /// Used in turn, then every scrobble is accepted.
    let answers = Box<[Answer]>([])
    let posts = Box<[Post]>([])
    let history = Box<[(ts: Int, title: String, artist: String)]>([])
    let historyFails = Box(false)
    let historyRequests = Box(0)
    let historyUsers = Box<[String]>([])
    let historyFrom = Box<[Double]>([])
    /// Runs while a history request is under way.
    let duringHistory = Box<(@Sendable () async -> Void)?>(nil)
    /// Accepted scrobbles show up in the history, like on the real site.
    let remembers = Box(false)

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if request.method == "GET" {
            historyRequests.change { $0 += 1 }
            historyUsers.change { $0.append(decodeForm(request.url.query() ?? "")["user"] ?? "") }
            await duringHistory.value?()
            if historyFails.value { throw URLError(.notConnectedToInternet) }
            let from = Int(decodeForm(request.url.query() ?? "")["from"]!)!
            historyFrom.change { $0.append(Double(from)) }
            let tracks: [JSON] = history.value.filter { $0.ts >= from }
                .map { ["name": $0.title, "artist": ["#text": $0.artist], "date": ["uts": "\($0.ts)"]] }
            return try json(["recenttracks": ["track": tracks, "@attr": ["totalPages": "1"]]])
        }
        let form = decodeForm(String(decoding: request.body!, as: UTF8.self))
        posts.change { $0.append(Post(request: request, form: form)) }
        let answer = answers.change { $0.isEmpty ? nil : $0.removeFirst() }
        if let answer { return try await answer(form) }
        let count = Self.count(form)
        if remembers.value {
            history.change { h in
                for i in 0..<count { h.append((Int(form["timestamp[\(i)]"]!)!, form["track[\(i)]"]!, form["artist[\(i)]"]!)) }
            }
        }
        let item: JSON = ["ignoredMessage": ["code": "0", "#text": ""]]
        return try json(["scrobbles": ["scrobble": Array(repeating: item, count: count),
                                       "@attr": ["accepted": count, "ignored": 0]]])
    }

    static func count(_ form: [String: String]) -> Int { form.keys.filter { $0.hasPrefix("track[") }.count }
}

func json(_ object: JSON, status: Int = 200) throws -> HTTPResponse {
    HTTPResponse(status: status, body: try JSONSerialization.data(withJSONObject: object))
}

func decodeForm(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding! }
        out[parts[0]] = parts[1]
    }
    return out
}

final class FakeLibrary: LibraryReading, @unchecked Sendable {
    let tracks = Box<[LibraryTrack]?>(nil)
    let error = Box<LibraryReadError?>(nil)
    let during = Box<(@Sendable () async -> Void)?>(nil)

    func read() async throws -> [LibraryTrack] {
        await during.value?()
        if let error = error.value { throw error }
        guard let tracks = tracks.value else { throw LibraryReadError.musicNotOpen }
        return tracks
    }
}

/// An engine with everything around it faked, on its own temporary data folder.
final class World: @unchecked Sendable {
    static let start = 1_800_000_000.0

    let folder: URL
    let lastfm = FakeLastfm()
    let library = FakeLibrary()
    let clock: Box<Double>
    let appRunning = Box(false)
    /// Whether the launchd job of the Python version is loaded. The real launchd is never asked.
    let pythonJob = Box<Bool?>(false)
    let notices = Box<[Problem]>([])
    let keys = Box<Credentials?>(Credentials(username: "somebody", apiKey: "fake-api-key", sharedSecret: "fake-secret", sessionKey: "fake-session"))
    /// A second connection, to prepare and to look. The engine has its own.
    let db: Database

    init(now: Double = World.start, folder: URL? = nil) throws {
        self.folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("lastest-engine-\(UUID().uuidString)")
        clock = Box(now)
        try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        db = try Database(path: self.folder.appendingPathComponent("lastest.db").path)
        try Schema.create(in: db)
        // As after an earlier fetch, so that prepared history counts
        if try db.rows("SELECT 1 FROM lf_account", [], { _ in }).isEmpty { try db.run("INSERT INTO lf_account VALUES('somebody')") }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var settings: EngineSettings {
        var s = EngineSettings(dataFolder: folder)
        s.sendingEnabled = true
        s.allowSendingFromDebugBuild = true
        s.sendFrom = [.mac: 1, .counts: 1]
        return s
    }

    struct NoKeys: Error {}
    struct NoAnswer: Error {}

    func engine(_ settings: EngineSettings? = nil) -> ScrobbleEngine {
        ScrobbleEngine(settings: settings ?? self.settings,
                       credentials: { [keys] in if let k = keys.value { return k } else { throw NoKeys() } },
                       transport: lastfm, library: library, lastfmAppRunning: { [appRunning] in appRunning.value },
                       pythonJobLoaded: { [pythonJob] in if let on = pythonJob.value { return on } else { throw NoAnswer() } },
                       clock: { [clock] in clock.value }, notify: { [notices] p in notices.change { $0.append(p) } })
    }

    func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    var ledger: Ledger { Ledger(db: db) }

    func add(_ ago: Double, _ title: String, _ status: PlayStatus = .wouldSend, reason: String? = nil) throws {
        try add(.mac, ago, title, status, reason: reason)
    }

    func add(_ source: PlaySource, _ ago: Double, _ title: String, _ status: PlayStatus = .wouldSend,
             dur: Double? = 200, reason: String? = nil) throws {
        #expect(try ledger.add(source, NewPlay(ts: clock.value - ago, title: title, artist: "Band", album: "Record", dur: dur),
                               status, reason, now: clock.value - ago))
    }

    /// title to status
    func statuses() throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try db.rows("SELECT title,status FROM scrobbles") { ($0.text(0)!, $0.text(1)!) })
    }

    func id(_ title: String) throws -> Int64 { try db.rows("SELECT rowid FROM scrobbles WHERE title=?", [title]) { $0.int64(0) }[0] }

    func writeEvents(_ events: [JSON], alive: Double?) throws {
        var data = Data()
        for e in events { data += try JSONSerialization.data(withJSONObject: e) + Data([0x0A]) }
        try data.write(to: url("mac-events.jsonl"))
        try setAlive(alive)
    }

    func setAlive(_ at: Double?) throws {
        guard let at else { return }
        FileManager.default.createFile(atPath: url("listener.alive").path, contents: nil)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: at)], ofItemAtPath: url("listener.alive").path)
    }

    /// The whole database as text, to prove that nothing changed.
    func dump() throws -> [String] {
        try db.rows("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name") { $0.text(0)! }.flatMap { table in
            let columns = try db.rows("PRAGMA table_info(\(table))") { "quote(\($0.text(1)!))" }.joined(separator: "||'|'||")
            return try db.rows("SELECT '\(table) '||\(columns) FROM \(table) ORDER BY rowid") { $0.text(0) ?? "" }
        }
    }
}

struct Fixture {
    let name: String
    let input: JSON
    let expected: JSON

    static func load(_ folder: String, _ kind: String) throws -> [Fixture] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        var places = [root.appendingPathComponent("Fixtures/\(folder)")]
        if let extra = ProcessInfo.processInfo.environment["LASTEST_EXTRA_FIXTURES"] { places.append(URL(fileURLWithPath: extra)) }
        return try places.flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
            .compactMap { file in
                let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? JSON)
                let input = try #require(json["input"] as? JSON)
                guard input["kind"] as? String == kind else { return nil }
                return Fixture(name: try #require(json["name"] as? String), input: input, expected: try #require(json["expected"] as? JSON))
            }
    }
}

func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

/// Compares two JSON values; numbers with a tolerance of 0.001.
func same(_ a: Any?, _ b: Any?) -> Bool {
    let a = a is NSNull ? nil : a, b = b is NSNull ? nil : b
    switch (a, b) {
    case (nil, nil): return true
    case let (x as String, y as String): return x == y
    case let (x as NSNumber, y as NSNumber): return abs(x.doubleValue - y.doubleValue) < 0.001
    case let (x as [Any], y as [Any]): return x.count == y.count && zip(x, y).allSatisfy(same)
    case let (x as JSON, y as JSON): return x.count == y.count && x.allSatisfy { k, v in y[k] != nil && same(v, y[k]) }
    default: return false
    }
}

extension Database {
    /// Rows as JSON objects with the given columns.
    func json(_ columns: [String], _ rest: String) throws -> [JSON] {
        try rows("SELECT \(columns.map { $0 == "id" ? "rowid" : $0 }.joined(separator: ",")) FROM \(rest)") { row in
            var out: JSON = [:]
            for (i, c) in columns.enumerated() {
                let i = Int32(i)
                let isText = ["source", "title", "artist", "album", "pid", "status", "reason", "basis", "note", "name"].contains(c)
                out[c] = (isText ? row.text(i) as Any? : row.double(i) as Any?) ?? NSNull()
            }
            return out
        }
    }
}
