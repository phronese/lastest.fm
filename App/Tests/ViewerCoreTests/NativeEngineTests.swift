import Foundation
import LastestCounts
import LastfmClient
import Testing
@testable import LastestEngine
@testable import ViewerCore

private let T = 1_800_000_000.0

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func add<E>(_ one: E) where T == [E] { lock.withLock { stored.append(one) } }
}

/// Stands in for Last.fm. Nothing in these tests can reach the network.
final class FakeLastfm: Transport, @unchecked Sendable {
    struct Call { var method: String, form: [String: String] }
    let calls = Box<[Call]>([])
    let approved = Box(true)
    let user = Box("somebody")
    let subscriber = Box<String?>("0")
    let badKeys = Box<Set<String>>([])
    /// Answers every history request with this error code.
    let historyError = Box<Int?>(nil)
    let isOffline = Box(false)
    /// Answers every scrobble with this error code.
    let scrobbleError = Box<Int?>(nil)

    var scrobbled: [String] { calls.value.filter { $0.method == "track.scrobble" }.flatMap { call in
        (0..<50).compactMap { call.form["track[\($0)]"] }
    } }
    func count(_ method: String) -> Int { calls.value.filter { $0.method == method }.count }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if isOffline.value { throw URLError(.notConnectedToInternet) }
        let text = request.body.map { String(decoding: $0, as: UTF8.self) } ?? request.url.query() ?? ""
        var form: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding! }
            form[parts[0]] = parts[1]
        }
        let method = form["method"] ?? ""
        calls.add(Call(method: method, form: form))
        if badKeys.value.contains(form["api_key"] ?? "") { return try json(["error": 10, "message": "Invalid API key"]) }
        switch method {
        case "auth.getToken": return try json(["token": "token-\(count(method))"])
        case "auth.getSession":
            guard approved.value else { return try json(["error": 14, "message": "not authorized"]) }
            return try json(["session": ["name": user.value, "key": "session-for-\(form["api_key"]!)"]])
        case "user.getinfo":
            var user: [String: Any] = ["name": self.user.value]
            user["subscriber"] = subscriber.value
            return try json(["user": user])
        case "user.getrecenttracks":
            if let code = historyError.value { return try json(["error": code, "message": "no"]) }
            return try json(["recenttracks": ["track": [], "@attr": ["totalPages": "1"]]])
        case "track.scrobble":
            if let code = scrobbleError.value { return try json(["error": code, "message": "no"]) }
            let n = form.keys.filter { $0.hasPrefix("track[") }.count
            return try json(["scrobbles": ["scrobble": Array(repeating: ["ignoredMessage": ["code": "0", "#text": ""]], count: n),
                                           "@attr": ["accepted": n, "ignored": 0]]])
        default: throw URLError(.badURL)
        }
    }

    private func json(_ object: [String: Any]) throws -> HTTPResponse {
        HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: object))
    }
}

final class FakeLibrary: LibraryReading, @unchecked Sendable {
    let tracks = Box<[LibraryTrack]?>([])
    let error = Box<LibraryReadError?>(nil)
    func read() async throws -> [LibraryTrack] {
        if let error = error.value { throw error }
        guard let tracks = tracks.value else { throw LibraryReadError.musicNotOpen }
        return tracks
    }
}

/// Native mode with everything around it faked, on a temporary data folder.
final class NativeWorld: @unchecked Sendable {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-native-\(UUID().uuidString)")
    let lastfm = FakeLastfm()
    let library = FakeLibrary()
    let backend = MemoryKeychain()
    let clock = Box(T)
    let appRunning = Box(false)
    /// Whether the launchd job of the Python version is loaded. The real launchd is never asked.
    let pythonJob = Box(false)
    let banners = Box<[String]>([])
    let shared: ApiKey?
    var engine: NativeEngine!

    init(shared: ApiKey? = ApiKey(key: "shared", secret: "shared-secret")) {
        self.shared = shared
        engine = open()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var keychain: KeychainStore { KeychainStore(service: "test", backend: backend) }

    /// As after a restart of the app.
    func open() -> NativeEngine {
        NativeEngine(folder: folder, sharedKey: shared, keychain: keychain, transport: lastfm, library: library,
                     lastfmAppRunning: { [appRunning] in appRunning.value }, pythonJobLoaded: { [pythonJob] in pythonJob.value }, clock: { [clock] in clock.value },
                     notify: { [banners] in banners.add($0) }, adjust: { $0.allowSendingFromDebugBuild = true })
    }

    func signIn(_ own: ApiKey? = nil) async throws {
        _ = try await engine.beginSignIn(ownKey: own)
        #expect(try await engine.finishSignIn())
    }

    private var lines: [[String: Any]] = [["at": T - 5000, "event": "start", "last_alive": NSNull(), "boot": NSNull()]]

    func playOnMac(_ n: Int, from: Double, to: Double) {
        for (at, state) in [(from, "Playing"), (to, "Stopped")] {
            lines.append(["at": at, "state": state, "name": "Song \(n)", "artist": "Band", "album": "Record", "total_ms": 200_000,
                          "pid": Self.pid(n)])
        }
    }

    /// Goes to this moment, with the recorder alive, and does a check.
    func check(at now: Double) async throws {
        clock.value = now
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try lines.reduce(into: Data()) { $0 += try JSONSerialization.data(withJSONObject: $1) + Data([0x0A]) }.write(to: engine.eventFile)
        try Data().write(to: engine.heartbeatFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: now)], ofItemAtPath: engine.heartbeatFile.path)
        await engine.check()
    }

    static func pid(_ n: Int) -> String { String(format: "%016X", n) }
    static func track(_ n: Int, _ count: Int, _ played: Double) -> LibraryTrack {
        LibraryTrack(pid: pid(n), name: "Song \(n)", artist: "Band", album: "Record", dur: 200, count: count, played: played, cloud: "matched")
    }
}

struct ModeTests {
    @Test func modeChoice() {
        #expect(EngineMode.choose(stored: nil, pythonFolder: "/data") == .python)
        #expect(EngineMode.choose(stored: nil, pythonFolder: nil) == .native)
        #expect(EngineMode.choose(stored: nil, pythonFolder: "") == .native)
        #expect(EngineMode.choose(stored: "native", pythonFolder: "/data") == .native)
        #expect(EngineMode.choose(stored: "nonsense", pythonFolder: "/data") == .python)
    }
}

struct SignInTests {
    private let own = ApiKey(key: "own", secret: "own-secret")!

    @Test func signInWaitsForApproval() async throws {
        let w = NativeWorld()
        #expect(try await w.engine.finishSignIn() == false)  // nothing was started
        w.lastfm.approved.value = false
        let page = try await w.engine.beginSignIn(ownKey: nil)
        #expect(page.absoluteString == "https://www.last.fm/api/auth/?api_key=shared&token=token-1")
        #expect(try await w.engine.finishSignIn() == false)
        #expect(try w.keychain.value(.sessionKey) == nil)
        w.lastfm.approved.value = true
        #expect(try await w.engine.finishSignIn())
        #expect(try w.keychain.value(.sessionKey) == "session-for-shared")
        #expect(try w.keychain.value(.apiKey) == nil)  // only an own key is stored
        let native = try #require(try await w.engine.status().native)
        #expect(native.username == "somebody" && !native.hasOwnKey && native.hasSharedKey)
        #expect(native.requests == 3)  // every call was counted
    }

    @Test func ownKeyWinsAndTakesOverOnlyAfterApproval() async throws {
        let w = NativeWorld()
        try await w.signIn()
        w.lastfm.approved.value = false
        _ = try await w.engine.beginSignIn(ownKey: own)
        #expect(try await w.engine.finishSignIn() == false)
        #expect(try w.keychain.value(.sessionKey) == "session-for-shared")
        w.lastfm.approved.value = true
        #expect(try await w.engine.finishSignIn())
        #expect(try w.keychain.value(.apiKey) == "own" && w.keychain.value(.sharedSecret) == "own-secret")
        #expect(try w.keychain.value(.sessionKey) == "session-for-own")
        // Also the next sign-in uses it
        let again = w.open()
        #expect(try await again.beginSignIn(ownKey: nil).absoluteString.contains("api_key=own"))
        #expect(try await again.status().native?.hasOwnKey == true)
    }

    @Test func aRefusedOwnKeyChangesNothing() async throws {
        let w = NativeWorld()
        try await w.signIn()
        w.lastfm.badKeys.value = ["own"]
        await #expect(throws: EngineError.command("Last.fm does not accept this API key and shared secret.")) {
            _ = try await w.engine.beginSignIn(ownKey: own)
        }
        #expect(try w.keychain.value(.apiKey) == nil && w.keychain.value(.sessionKey) == "session-for-shared")
    }

    @Test func withoutAnyKeyOneIsAskedFor() async throws {
        let w = NativeWorld(shared: nil)
        await #expect(throws: EngineError.self) { _ = try await w.engine.beginSignIn(ownKey: nil) }
        #expect(w.lastfm.calls.value.isEmpty)
        try await w.signIn(own)
        #expect(try await w.engine.status().native?.username == "somebody")
    }

    @Test func signingOutRemovesTheSessionAndStopsSending() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.engine.signOut()
        #expect(try w.keychain.value(.sessionKey) == nil && w.keychain.value(.sessionName) == nil)
        let status = try await w.engine.status()
        #expect(status.native?.isSending == false && status.native?.username == nil)
        #expect(status.problems.first?.kind == .signedOut)
        await #expect(throws: EngineError.self) { try await w.engine.setSending(true) }
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.scrobbled.isEmpty)
    }

    @Test func removingTheOwnKeyAlsoSignsOut() async throws {
        let w = NativeWorld()
        try await w.signIn(own)
        try await w.engine.removeOwnKey()
        #expect(try w.keychain.value(.apiKey) == nil && w.keychain.value(.sharedSecret) == nil && w.keychain.value(.sessionKey) == nil)
    }

    @Test(arguments: [false, true]) func signingInAgainResumesSending(ownKey: Bool) async throws {
        let w = NativeWorld()
        try await w.signIn(ownKey ? own : nil)
        try await w.engine.start()
        if ownKey { try await w.engine.removeOwnKey() } else { try await w.engine.signOut() }
        #expect(try await w.engine.status().native?.isSending == false)
        w.engine = w.open()  // also after a restart
        w.lastfm.user.value = "SomeBody"
        try await w.signIn()
        #expect(try await w.engine.status().native?.isSending == true)
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.scrobbled == ["Song 1"])
    }

    @Test func whoSwitchedSendingOffKeepsItOff() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.engine.setSending(false)
        try await w.engine.signOut()
        try await w.signIn()
        #expect(try await w.engine.status().native?.isSending == false)
    }

    @Test func anOwnKeyWorksWhenTheSharedOneIsUsedUp() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.check(at: T + 5)
        let db = try Database(path: w.folder.appendingPathComponent("lastest.db").path)
        try db.run("UPDATE api_usage SET requests=50000")
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.scrobbled.isEmpty)
        try await w.signIn(own)
        try await w.check(at: T + 1300)
        #expect(w.lastfm.scrobbled == ["Song 1"])
        #expect(try #require(try await w.engine.status().native).requests < 10)
    }

    /// Plays from the time of one account must not end up at another.
    @Test func anotherAccountGetsNothingFromBefore() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.check(at: T + 10)
        try await w.engine.signOut()
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        w.lastfm.user.value = "Somebody Else"
        try await w.signIn()
        try await w.engine.setSending(true)
        w.playOnMac(2, from: T + 1000, to: T + 1200)
        try await w.check(at: T + 1900)
        #expect(w.lastfm.scrobbled == ["Song 2"])
    }

    @Test func theKeyNeverShowsInText() {
        #expect("\(own)" == "ApiKey(hidden)")
        #expect(ApiKey(key: " a ", secret: "b\n") == ApiKey(key: "a", secret: "b"))
        #expect(ApiKey(key: " ", secret: "b") == nil)
    }
}

struct OwnKeyOfferTests {
    @Test func aSubscriberIsAskedOnce() async throws {
        let w = NativeWorld()
        w.lastfm.subscriber.value = "1"
        #expect(await w.engine.shouldOfferOwnKey() == false)  // not signed in
        try await w.signIn()
        #expect(await w.engine.shouldOfferOwnKey())
        await w.engine.ownKeyWasOffered()
        #expect(await w.engine.shouldOfferOwnKey() == false)
        #expect(await w.open().shouldOfferOwnKey() == false)
        #expect(w.lastfm.count("user.getinfo") == 1)
    }

    @Test(arguments: ["0", nil] as [String?]) func othersAreNotAsked(_ field: String?) async throws {
        let w = NativeWorld()
        w.lastfm.subscriber.value = field
        try await w.signIn()
        #expect(await w.engine.shouldOfferOwnKey() == false)
    }

    @Test func nobodyWithAnOwnKeyIsAsked() async throws {
        let w = NativeWorld()
        w.lastfm.subscriber.value = "1"
        try await w.signIn(ApiKey(key: "own", secret: "s"))
        #expect(await w.engine.shouldOfferOwnKey() == false)
        #expect(w.lastfm.count("user.getinfo") == 0)
    }
}

struct RunningTests {
    @Test func beforeStartNothingIsReadOrSent() async throws {
        let w = NativeWorld()
        try await w.signIn()
        let calls = w.lastfm.calls.value.count
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.calls.value.count == calls)
        let status = try await w.engine.status()
        #expect(status.native?.needsSetup == true && status.recent.isEmpty && status.icon == .needsAction)
    }

    @Test func startNeedsASignIn() async throws {
        let w = NativeWorld()
        await #expect(throws: EngineError.self) { try await w.engine.start() }
        #expect(try await w.engine.status().native?.needsSetup == true)
    }

    @Test func startIsRefusedWhilePythonRunsOnThisMac() async throws {
        let w = NativeWorld()
        w.pythonJob.value = true
        try await w.signIn()
        await #expect(throws: EngineError.command("The Python version is still active on this Mac. Stop it first, because both could send the same play.")) {
            try await w.engine.start()
        }
        #expect(try await w.engine.status().native?.needsSetup == true)
        w.pythonJob.value = false
        try await w.engine.start()
        #expect(try await w.engine.status().native?.isSending == true)
    }

    /// The song that plays now must not be promised to Last.fm when it cannot go there.
    @Test func theVerdictKnowsWhenNothingCanBeSent() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.check(at: T + 5)
        w.playOnMac(1, from: T + 100, to: T + 300)
        // Without the end, so that it still plays
        func verdict() async throws -> ViewerCore.NowPlaying.Verdict? {
            w.clock.value = T + 150
            let lines = try String(contentsOf: w.engine.eventFile, encoding: .utf8).split(separator: "\n").filter { !$0.contains("Stopped") }
            try Data(lines.joined(separator: "\n").utf8 + [0x0A]).write(to: w.engine.eventFile)
            return try await w.engine.status().nowPlaying?.verdict
        }
        try await w.check(at: T + 150)
        #expect(try await verdict() == .willScrobble)

        let stop = w.folder.appendingPathComponent("STOPPED")
        try Data("Last.fm error 9: invalid session".utf8).write(to: stop)
        #expect(try await verdict() == .notSent)
        try FileManager.default.removeItem(at: stop)

        let db = try Database(path: w.folder.appendingPathComponent("lastest.db").path)
        try db.run("UPDATE api_usage SET requests=50000")
        #expect(try await verdict() == .notSent)
        try db.run("UPDATE api_usage SET requests=1")
        #expect(try await verdict() == .willScrobble)

        try w.keychain.setSession(nil)  // the session is gone, the switch is still on
        w.engine = w.open()
        #expect(try await verdict() == .notSent)
    }

    @Test func aDebugBuildSaysThatItNeverSends() async throws {
        guard EngineSettings.isDebugBuild else { return }
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        let engine = NativeEngine(folder: w.folder, sharedKey: w.shared, keychain: w.keychain, transport: w.lastfm, library: w.library,
                                  lastfmAppRunning: { false }, pythonJobLoaded: { false }, clock: { T })
        #expect(try await engine.status().problems.contains(ProblemTexts.debugBuild))
        #expect(try await !w.engine.status().problems.contains(ProblemTexts.debugBuild))
    }

    /// Before Start: song 1 on the Mac, song 3 on a phone. After it: song 2 on the Mac, song 4 on a phone.
    @Test func nothingFromBeforeTheStartIsSent() async throws {
        let w = NativeWorld()
        w.library.tracks.value = [1, 2, 3, 4].map { NativeWorld.track($0, 50, T - 1000) }
        try await w.signIn()
        w.playOnMac(1, from: T - 400, to: T - 200)
        w.clock.value = T
        try await w.engine.start()
        try await w.check(at: T + 5)
        #expect(w.lastfm.scrobbled.isEmpty)

        w.playOnMac(2, from: T + 100, to: T + 300)
        // Song 3 was played before the start, but its count arrives late
        w.library.tracks.value = [NativeWorld.track(1, 51, T - 200), NativeWorld.track(2, 51, T + 300),
                                  NativeWorld.track(3, 51, T - 100), NativeWorld.track(4, 51, T + 2000)]
        for later in [3700.0, 4300, 4900] { try await w.check(at: T + later) }
        #expect(Set(w.lastfm.scrobbled) == ["Song 2", "Song 4"])
        #expect(w.lastfm.scrobbled.count == 2)
        let status = try await w.engine.status(), recent = status.recent
        #expect(status.held.isEmpty)
        #expect(recent.first { $0.title == "Song 1" }?.outcome == .skipped)
        #expect(recent.first { $0.title == "Song 2" }?.outcome == .sent)
        #expect(recent.first { $0.title == "Song 2" }?.album == "Record")
    }

    @Test func pauseKeepsMacPlaysOutAndLetsPhonePlaysThrough() async throws {
        let w = NativeWorld()
        w.library.tracks.value = [1, 2, 3].map { NativeWorld.track($0, 5, T - 90_000) }
        try await w.signIn()
        try await w.engine.start()
        try await w.check(at: T + 5)
        w.playOnMac(1, from: T + 100, to: T + 300)
        w.clock.value = T + 400
        try await w.engine.setPaused(true)
        #expect(try await w.engine.status().icon == .paused)
        w.playOnMac(2, from: T + 500, to: T + 700)
        w.library.tracks.value = [NativeWorld.track(1, 6, T + 300), NativeWorld.track(2, 6, T + 700), NativeWorld.track(3, 6, T + 2000)]
        for later in [3700.0, 4300] { try await w.check(at: T + later) }

        w.engine = w.open()  // the pause survives a restart
        #expect(try await w.engine.status().native?.isPaused == true)
        w.clock.value = T + 4400
        try await w.engine.setPaused(false)
        for later in [4900.0, 8000, 8600] { try await w.check(at: T + later) }
        #expect(w.lastfm.scrobbled.sorted() == ["Song 1", "Song 3"])
        #expect(try await w.engine.status().recent.first { $0.title == "Song 2" }?.outcome == .skipped)
    }

    @Test func theMasterSwitchHoldsPlaysBack() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        try await w.engine.setSending(false)
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.scrobbled.isEmpty)
        try await w.engine.setSending(true)
        try await w.check(at: T + 1300)
        #expect(w.lastfm.scrobbled == ["Song 1"])
    }

    @Test func overlappingChangesLeaveTheEngineWithTheNewestSettings() async throws {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<40 { group.addTask { try? await w.engine.setPaused(i % 2 == 0) } }
        }
        try await w.engine.setSending(false)
        #expect(NativeSettings.load(from: w.folder) == (await w.engine.settings))
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(w.lastfm.scrobbled.isEmpty)
    }

    @Test func settingsHoldNoKeysAndAnUnreadableFileSendsNothing() async throws {
        let w = NativeWorld()
        try await w.signIn(ApiKey(key: "own", secret: "own-secret"))
        try await w.engine.start()
        let file = NativeSettings.file(in: w.folder), text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("own-secret") && !text.contains("session-for"))
        try Data("{".utf8).write(to: file)
        let status = try await w.open().status()
        #expect(status.native?.needsSetup == true && status.native?.isSending == false)
    }

    @Test func tryingOutNeverSends() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-native-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = NativeEngine.tryOut(folder: folder)
        await #expect(throws: EngineError.self) { _ = try await engine.beginSignIn(ownKey: ApiKey(key: "a", secret: "b")) }
        await engine.check()
        #expect(try await engine.status().native?.needsSetup == true)
    }
}

struct ProblemTests {
    private func started() async throws -> NativeWorld {
        let w = NativeWorld()
        try await w.signIn()
        try await w.engine.start()
        return w
    }

    /// The texts come from the real engine, so a changed text there shows up here.
    @Test func allIsWell() async throws {
        let w = try await started()
        try await w.check(at: T + 5)
        #expect(try await w.engine.status().problems == [])
    }

    @Test func permissionMissing() async throws {
        let w = try await started()
        w.library.error.value = .scriptFailed("execution error: Error: Error: Not authorised to send Apple events to Music. (-1743)")
        try await w.check(at: T + 5)
        let problems = try await w.engine.status().problems
        #expect(problems.map(\.kind) == [.musicDenied] && problems.first?.action == .allowMusic)
    }

    @Test func musicClosed() async throws {
        let w = try await started()
        try await w.check(at: T + 5)
        w.library.tracks.value = nil
        try await w.check(at: T + 20 * 3600)
        #expect(try await w.engine.status().problems == [])
        try await w.check(at: T + 26 * 3600)
        let problems = try await w.engine.status().problems
        #expect(problems.map(\.kind) == [.musicClosed] && problems.first?.text.contains("more than a day") == true)
        #expect(w.banners.value.contains { $0.contains("Open") && $0.contains("Music") })
    }

    @Test func offline() async throws {
        let w = try await started()
        w.lastfm.isOffline.value = true
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        #expect(try await w.engine.status().problems.map(\.kind) == [.offline])
    }

    @Test(arguments: [33, 17]) func historyCannotBeRead(_ code: Int) async throws {
        let w = try await started()
        w.lastfm.historyError.value = code
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        let problems = try await w.engine.status().problems
        #expect(problems.map(\.kind) == [.history])
        #expect(problems[0].text.contains(code == 33 ? "Last.fm Pro" : "hidden"))
        #expect(w.lastfm.scrobbled.isEmpty)
    }

    @Test func aKeyWithoutProLosesNoPlays() async throws {
        let w = try await started()
        w.lastfm.scrobbleError.value = 33
        w.playOnMac(1, from: T + 100, to: T + 300)
        try await w.check(at: T + 700)
        let status = try await w.engine.status()
        #expect(status.problems.map(\.kind) == [.stopped] && status.problems[0].text.contains("Last.fm Pro"))
        #expect(status.counts["pending"] == 1 && status.counts["unknown"] == nil)
        w.lastfm.scrobbleError.value = nil
        try await w.signIn(ApiKey(key: "own", secret: "s"))
        try await w.check(at: T + 1300)
        #expect(w.lastfm.scrobbled == ["Song 1", "Song 1"])  // the refused request and the one that arrived
        #expect(try await w.engine.status().counts["sent"] == 1)
    }

    @Test func lastfmAppAndOtherCopy() async throws {
        let w = try await started()
        try await w.check(at: T + 5)
        w.appRunning.value = true
        await w.engine.setOtherCopyRuns(true)
        #expect(try await w.engine.status().problems.map(\.kind) == [.listenerSilent, .lastfmApp])
    }

    @Test func otherTexts() {
        func text(_ kind: LastestEngine.Problem.Kind, _ words: String) -> ViewerCore.Problem? {
            ProblemTexts.text(.init(kind, words), lastLibraryCheck: T, now: T)
        }
        #expect(text(.stopped, "2026-12-25 10:00:00 Last.fm error 9: invalid session")?.text.contains("sign in again") == true)
        #expect(text(.stopped, "Last.fm error 10: invalid API key")?.text.contains("API key") == true)
        #expect(text(.unknownOutcome, "2 play(s) may or may not have reached Last.fm, not sent again")?.action == .dismissUnknown)
        #expect(text(.requestAllowance, "This month's Last.fm request allowance is used up (1 of 1).")?.kind == .requests)
        #expect(text(.secondWriter, "3 scrobbles arrived")?.kind == .secondScrobbler)
        #expect(text(.heldPlays, "1 new held play(s)") == nil)
    }

    @Test func unknownPlaysCanBeDismissed() async throws {
        let w = try await started()
        try await w.check(at: T + 5)
        let db = try Database(path: w.folder.appendingPathComponent("lastest.db").path)
        try db.run("INSERT INTO scrobbles VALUES('mac',?,'A','Band','',200,NULL,1,'unknown','why',?,?)", [T - 500, T, T])
        #expect(try await w.engine.status().problems.map(\.kind) == [.unknownOutcome])
        try await w.engine.dismissUnknown()
        #expect(try await w.engine.status().problems == [])
    }
}
