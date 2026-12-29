import Foundation
import LastestCounts
import LastestEngine
import LastfmClient

/// Scrobbles by itself: the app's settings and sign-in around `ScrobbleEngine`, which does the work.
///
/// Like that engine it has its own queue, because the Keychain and the disk can make it wait.
public actor NativeEngine: Engine {
    private nonisolated let queue = DispatchSerialQueue(label: "lastest.native", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public nonisolated let folder: URL
    public nonisolated let eventFile: URL
    public nonisolated let heartbeatFile: URL

    private(set) var settings: NativeSettings
    private let engine: ScrobbleEngine
    private let account: Account
    private let lastfmAppRunning: @Sendable () throws -> Bool
    private let clock: @Sendable () -> Double
    private let adjust: @Sendable (inout EngineSettings) -> Void
    private var signIn: PendingSignIn?
    private var isFinishing = false
    private var otherCopyRuns = false

    private struct PendingSignIn {
        let key: ApiKey
        let isOwn: Bool
        let token: String
    }

    /// - Parameters:
    ///   - keychainService: under which name the keys are stored.
    ///   - notify: a sentence for a notification.
    public init(folder: URL, keychainService: String, notify: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(folder: folder, sharedKey: .shared, keychain: KeychainStore(service: keychainService),
                  transport: URLSessionTransport(), library: LibraryReader(), notify: notify)
    }

    /// For looking at the app without consequences: no Keychain, no network, no Music.
    public static func tryOut(folder: URL) -> NativeEngine {
        NativeEngine(folder: folder, sharedKey: nil, keychain: KeychainStore(service: "try", backend: MemoryKeychain()),
                     transport: Offline(), library: ClosedMusic(), pythonJobLoaded: { false }, adjust: { $0.sendingEnabled = false })
    }

    /// `adjust` has the last word on the settings of the engine.
    init(folder: URL, sharedKey: ApiKey?, keychain: KeychainStore, transport: any Transport, library: any LibraryReading,
         lastfmAppRunning: @escaping @Sendable () throws -> Bool = LastfmApp.isRunning,
         pythonJobLoaded: @escaping @Sendable () throws -> Bool = PythonJob.isLoaded,
         clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
         notify: @escaping @Sendable (String) -> Void = { _ in }, adjust: @escaping @Sendable (inout EngineSettings) -> Void = { _ in }) {
        self.folder = folder
        settings = NativeSettings.load(from: folder)
        account = Account(sharedKey: sharedKey, keychain: keychain)
        self.lastfmAppRunning = lastfmAppRunning
        self.clock = clock
        self.adjust = adjust
        var first = settings.engineSettings(folder: folder)
        adjust(&first)
        eventFile = first.eventFile
        heartbeatFile = first.heartbeatFile
        engine = ScrobbleEngine(settings: first, credentials: { [account] in try account.credentials() }, transport: transport,
                                library: library, lastfmAppRunning: lastfmAppRunning, pythonJobLoaded: pythonJobLoaded, clock: clock) { problem in
            if problem.kind == .heldPlays { return notify("There are plays to review before they can be scrobbled.") }
            if let text = ProblemTexts.text(problem, lastLibraryCheck: nil, now: clock())?.text { notify(text) }
        }
    }

    // MARK: Checks

    /// One full check, once the first run is done. Until then the recorder already runs, but nothing reads or sends.
    public func check() async {
        guard settings.setupDone else { return }
        await engine.run()
    }

    public func checkNow() async throws -> Bool {
        await check()
        return true
    }

    /// Whether the last check could not reach Last.fm.
    func isOffline() async -> Bool { (try? await status())?.problems.contains { $0.kind == .offline } ?? false }

    /// Before the app quits: waits for a send that is under way.
    public func close() async { await engine.close() }

    public func setOtherCopyRuns(_ on: Bool) { otherCopyRuns = on }

    // MARK: Decisions

    public func approve(_ ids: [Int64]) async throws -> Int { try await engine.approve(ids) }
    public func skip(_ ids: [Int64]) async throws -> Int { try await engine.skip(ids) }
    public func dismissUnknown() async throws { try await engine.dismissUnknown() }

    public func setPaused(_ on: Bool) async throws {
        let now = clock()
        try await change { $0.setPaused(on, at: now) }
    }

    public func setSending(_ on: Bool) async throws {
        if on { try requireSession() }
        try await change {
            $0.sendingEnabled = on
            $0.resumesAfterSignIn = false
        }
    }

    public func start() async throws {
        let session = try requireSession()
        if let refusal = try await engine.takeoverProblem() { throw Self.explain(refusal: refusal) }
        let now = clock()
        try await change {
            $0.sendOnly(from: now)
            $0.setupDone = true
            $0.sendingEnabled = false
            $0.resumesAfterSignIn = false
            $0.lastAccount = session.name  // nothing from before now is sent, so there is nothing to confirm
        }
        // Normally there are none. After losing settings.json an old ledger could still have some.
        try await engine.withdrawPending()
        try await change { $0.sendingEnabled = true }
    }

    @discardableResult
    private func requireSession() throws -> Session {
        guard let session = try account.saved().session else { throw EngineError.command("Connect to Last.fm first.") }
        return session
    }

    /// For a ledger from the Python version whose old folder was moved or forgotten.
    public func useOldFolder(_ folder: URL) async throws {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("state/lastest.db").path) else {
            throw EngineError.command("This is not the folder of the Python version. Choose the one with config.json and the folder state in it.")
        }
        try await change { $0.importedFrom = folder.path }
        if let refusal = try await engine.takeoverProblem() { throw Self.explain(refusal: refusal) }
    }

    private static func explain(refusal: String) -> EngineError {
        let problem = ProblemTexts.text(.init(.sender, refusal), lastLibraryCheck: nil, now: 0)
        let text = problem?.text ?? "The Python version can still send."
        return problem?.action == .chooseOldFolder ? .oldFolderNeeded(text) : .command(text)
    }

    /// Takes effect at once, also when it cannot be saved: switching off must always work. Calls can overlap while the
    /// engine takes the settings over, so repeat until it has the newest ones.
    private func change(_ body: (inout NativeSettings) -> Void) async throws {
        body(&settings)
        let saving = Result { try settings.save(in: folder) }
        var given: NativeSettings
        repeat {
            given = settings
            var new = given.engineSettings(folder: folder)
            adjust(&new)
            try await engine.update(new)
        } while given != settings
        do { try saving.get() } catch { throw EngineError.command("This setting could not be saved.") }
    }

    // MARK: Signing in

    public func beginSignIn(ownKey: ApiKey?) async throws -> URL {
        guard let key = try ownKey ?? account.key() else { throw EngineError.command("Enter your Last.fm API key and shared secret first.") }
        let client = LastfmClient(apiKey: key.key, secret: key.secret, transport: engine.transport)
        let isOwn = try ownKey != nil || account.saved().ownKey != nil
        let token: String
        do { token = try await client.getToken() } catch { throw Self.explain(error) }
        signIn = PendingSignIn(key: key, isOwn: isOwn, token: token)
        return client.authorizationURL(token: token)
    }

    public func finishSignIn() async throws -> Bool {
        guard let pending = signIn, !isFinishing else { return false }
        isFinishing = true
        defer { isFinishing = false }
        let client = LastfmClient(apiKey: pending.key.key, secret: pending.key.secret, transport: engine.transport)
        let session: Session
        do {
            session = try await client.getSession(token: pending.token)
        } catch {
            if error.isTokenNotApproved { return false }
            if case .api(15, _) = error { signIn = nil }
            if case .authentication(4) = error { signIn = nil }
            throw signIn == nil ? EngineError.approvalExpired : Self.explain(error)
        }
        guard signIn?.token == pending.token else { return false }  // signed out or started again meanwhile

        // What was meant for one account must not reach another
        let last = settings.lastAccount, now = clock()
        let isOther = last.map { $0.lowercased() != session.name.lowercased() } ?? false
        if isOther {
            try await change { $0.sendOnly(from: now) }
            try await engine.withdrawPending()
        }
        try account.save(ownKey: pending.isOwn ? pending.key : nil, session: session)
        signIn = nil
        try await engine.clearStop()
        try await change {
            if !$0.needsAccountConfirmed { $0.lastAccount = session.name }
            $0.isSubscriber = nil
            if $0.resumesAfterSignIn, !isOther { $0.sendingEnabled = true }
            $0.resumesAfterSignIn = false
        }
        return true
    }

    public func confirmAccount(isSame: Bool) async throws {
        let session = try requireSession()
        guard settings.needsAccountConfirmed else { return }
        if !isSame {
            let now = clock()
            try await change { $0.sendOnly(from: now) }
            try await engine.withdrawPending()
        }
        try await change { $0.lastAccount = session.name }  // sending waited for this
    }

    public func signOut() async throws {
        signIn = nil
        try await change {
            if $0.sendingEnabled { $0.resumesAfterSignIn = true }
            $0.sendingEnabled = false
        }
        try account.signOut()
    }

    public func removeOwnKey() async throws {
        try await signOut()
        try account.save(ownKey: nil, session: nil)
    }

    public func shouldOfferOwnKey() async -> Bool {
        guard !settings.ownKeyOffered, let key = account.sharedKey, let saved = try? account.saved(), saved.ownKey == nil,
              let session = saved.session else { return false }
        if settings.isSubscriber == nil {
            let client = LastfmClient(apiKey: key.key, secret: key.secret, transport: engine.transport)
            // No answer, or one without the field: ask nothing, and try again at the next launch or sign-in
            guard let answer = try? await client.isSubscriber(user: session.name) else { return false }
            guard (try? account.saved().session) == session else { return false }
            try? await change { $0.isSubscriber = answer }
        }
        return settings.isSubscriber == true && !settings.ownKeyOffered
    }

    public func ownKeyWasOffered() async { try? await change { $0.ownKeyOffered = true } }

    private static func explain(_ error: LastfmError) -> EngineError {
        switch error {
        case .authentication(26): .command("Last.fm has suspended this API key.")
        case .authentication(33): .command("This API key does not work, because its owner has no active Last.fm Pro subscription.")
        case .authentication: .command("Last.fm does not accept this API key and shared secret.")
        case .notDelivered, .outcomeUnknown: .command("Last.fm cannot be reached. Check your connection and try again.")
        case .rateLimited: .command("Last.fm is busy. Try again in a few minutes.")
        case .invalidRequest: .command("This month's requests to Last.fm are used up.")
        case .api, .badResponse: .command("Last.fm did not give a usable answer. Try again in a moment.")
        }
    }

    // MARK: Status

    public func status() async throws -> Status {
        let s = try await engine.status()
        let saved = Result { try account.saved() }, now = s.generatedAt
        var native = NativeState(needsSetup: !settings.setupDone, isPaused: settings.isPaused, isSending: settings.sendingEnabled,
                                 hasSharedKey: account.sharedKey != nil, requests: s.requests.requests,
                                 requestAllowance: s.requests.allowance)
        if case .success(let saved) = saved {
            native.username = saved.session?.name
            native.hasOwnKey = saved.ownKey != nil
            native.accountToConfirm = settings.needsAccountConfirmed ? saved.session?.name : nil
        }
        return Status(generatedAt: now, counts: s.counts, sentToday: s.sentToday, sentThisWeek: s.sentThisWeek,
                      lastSnapshot: s.lastLibraryCheck, lastRun: s.lastRun, listenerAlive: s.listenerAlive,
                      nowPlaying: s.nowPlaying.map { nowPlaying($0, canSend: canSend(s, saved)) }, problems: settings.setupDone ? problems(s, saved) : [],
                      held: s.held.filter { !isFromBefore($0) }.map(Self.held), recent: s.recent.map(recent), native: native)
    }

    private func problems(_ s: EngineStatus, _ saved: Result<Account.Saved, any Error>) -> [Problem] {
        var out = ProblemTexts.problems(s.problems, lastLibraryCheck: s.lastLibraryCheck, now: s.generatedAt)
        switch saved {
        case .failure: out.append(ProblemTexts.keychain)
        case .success(let saved):
            // A refused sign-in says the same in better words
            if saved.session == nil, !out.contains(where: { $0.kind == .stopped }) { out.append(ProblemTexts.signedOut) }
            if let name = saved.session?.name, settings.needsAccountConfirmed { out.append(ProblemTexts.confirmAccount(name)) }
        }
        if settings.sendingEnabled, !settings.needsAccountConfirmed, !s.maySend, EngineSettings.isDebugBuild { out.append(ProblemTexts.debugBuild) }
        if otherCopyRuns {
            out.removeAll { $0.kind == .listenerSilent }
            out.append(ProblemTexts.otherCopy)
        }
        if (try? lastfmAppRunning()) == true, !out.contains(where: { $0.kind == .lastfmApp }) { out.append(ProblemTexts.lastfmApp) }
        // Counted afresh, because a run that finds everything used up stops reporting when nothing runs
        if s.requests.isUsedUp, !out.contains(where: { $0.kind == .requests }),
           let used = ProblemTexts.text(.init(.requestAllowance, "used up"), lastLibraryCheck: nil, now: s.generatedAt) { out.append(used) }
        return ProblemTexts.sorted(out)
    }

    /// Whether a play could go out now. A lost connection does not count: that one is sent later by itself.
    private func canSend(_ s: EngineStatus, _ saved: Result<Account.Saved, any Error>) -> Bool {
        guard case .success(let saved) = saved, saved.session != nil else { return false }
        return s.maySend && !s.requests.isUsedUp && !s.problems.contains { $0.kind == .stopped }
    }

    private func nowPlaying(_ p: LastestEngine.NowPlaying, canSend: Bool) -> NowPlaying {
        let verdict: NowPlaying.Verdict = switch p.verdict {
        case .tooShort: .tooShort
        case .noLength: .noLength
        case .willScrobble, .counted:
            settings.isPaused ? .paused : !canSend ? .notSent : (try? lastfmAppRunning()) == true ? .leftToLastfmApp
                : p.verdict == .counted ? .counted : .willScrobble
        }
        return NowPlaying(title: p.title, artist: p.artist, listened: p.listened, duration: p.duration, verdict: verdict,
                          album: p.album, pid: p.pid)
    }

    private static func held(_ p: LedgerPlay) -> HeldPlay {
        HeldPlay(id: p.id, source: p.source.rawValue, ts: p.ts, exact: p.exact, title: p.title, artist: p.artist,
                 reason: p.reason ?? "", album: p.album, pid: p.pid)
    }

    /// From before scrobbling started. It waits for nothing, and nobody is asked about it.
    private func isFromBefore(_ p: LedgerPlay) -> Bool {
        p.ts < (p.source == .mac ? settings.sendMacFrom : settings.sendCountsFrom) ?? .infinity
    }

    private func recent(_ p: LedgerPlay) -> RecentPlay {
        var outcome = RecentPlay.Outcome(rawValue: p.outcome.rawValue) ?? .waiting
        if outcome == .waiting && p.reason != "approved by hand" || outcome == .review, isFromBefore(p) { outcome = .skipped }
        return RecentPlay(id: p.id, source: p.source.rawValue, ts: p.ts, exact: p.exact, title: p.title, artist: p.artist,
                          outcome: outcome, album: p.album, pid: p.pid)
    }
}

private struct Offline: Transport {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse { throw URLError(.notConnectedToInternet) }
}

private struct ClosedMusic: LibraryReading {
    func read() async throws -> [LibraryTrack] { throw LibraryReadError.musicNotOpen }
}
