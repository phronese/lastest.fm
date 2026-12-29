import Foundation

/// What the app needs from whatever does the scrobbling: `PythonLedgerEngine` shows the old Python version,
/// `NativeEngine` scrobbles by itself.
public protocol Engine: Sendable {
    func status() async throws -> Status
    /// Both return how many plays really changed. The engine may refuse one, for example because it is on Last.fm.
    func approve(_ ids: [Int64]) async throws -> Int
    func skip(_ ids: [Int64]) async throws -> Int
    /// True when the check is done, false when it was only started.
    func checkNow() async throws -> Bool

    // Only in native mode. Elsewhere these throw `notAvailable`.

    /// Mac plays during a pause are recorded and never sent. iPhone and iPad plays go on.
    func setPaused(_ on: Bool) async throws
    func setSending(_ on: Bool) async throws
    func dismissUnknown() async throws
    /// The page where the user allows access. With a key of the user, that key takes over once access is given; Last.fm
    /// has then accepted it, because asking for the page takes a signed request.
    func beginSignIn(ownKey: ApiKey?) async throws -> URL
    /// False as long as the user has not allowed access.
    func finishSignIn() async throws -> Bool
    func signOut() async throws
    /// Also signs out, because a sign-in belongs to one key.
    func removeOwnKey() async throws
    /// Whether to ask this Last.fm Pro subscriber, once, for an API key of their own.
    func shouldOfferOwnKey() async -> Bool
    func ownKeyWasOffered() async
    /// The answer after a move: whether this is the account of the Python version. If not, only new plays are sent.
    func confirmAccount(isSame: Bool) async throws
    /// Where the folder of the Python version is now, after it was moved.
    func useOldFolder(_ folder: URL) async throws
    /// Ends the first run: from this moment plays are sent.
    func start() async throws
}

extension Engine {
    public func setPaused(_ on: Bool) async throws { throw EngineError.notAvailable }
    public func setSending(_ on: Bool) async throws { throw EngineError.notAvailable }
    public func dismissUnknown() async throws { throw EngineError.notAvailable }
    public func beginSignIn(ownKey: ApiKey?) async throws -> URL { throw EngineError.notAvailable }
    public func finishSignIn() async throws -> Bool { throw EngineError.notAvailable }
    public func signOut() async throws { throw EngineError.notAvailable }
    public func removeOwnKey() async throws { throw EngineError.notAvailable }
    public func shouldOfferOwnKey() async -> Bool { false }
    public func ownKeyWasOffered() async {}
    public func confirmAccount(isSame: Bool) async throws { throw EngineError.notAvailable }
    public func useOldFolder(_ folder: URL) async throws { throw EngineError.notAvailable }
    public func start() async throws { throw EngineError.notAvailable }
}

public enum EngineError: Error, Equatable, LocalizedError {
    case noFolder
    case noLedger
    case busy
    case database(String)
    case command(String)
    case debugBuild
    case notAvailable
    case approvalExpired
    /// Can be solved with `useOldFolder`.
    case oldFolderNeeded(String)

    public var errorDescription: String? {
        switch self {
        case .noFolder: "Choose the data folder in Settings to get started."
        case .noLedger: "There is no scrobble ledger in the data folder."
        case .busy: "The ledger is busy. It will be read again in a moment."
        case .database: "The scrobble ledger could not be read."
        case .command(let text), .oldFolderNeeded(let text): text
        case .debugBuild: "This is not available in a debug build."
        case .approvalExpired: "The approval has expired. Connect again."
        case .notAvailable: "The Python version does not support this."
        }
    }
}

/// One moment in the life of the engine. Times are Unix seconds.
public struct Status: Codable, Equatable, Sendable {
    public var generatedAt: Double
    /// Rows in the ledger per status, exactly as stored.
    public var counts: [String: Int]
    /// Plays that were sent since local midnight, by the time of sending.
    public var sentToday: Int
    /// The same since the start of this calendar week.
    public var sentThisWeek: Int
    /// Last good reading of the Music library, which is where iPhone and iPad plays come from.
    public var lastSnapshot: Double?
    public var lastRun: Double?
    public var listenerAlive: Double?
    public var nowPlaying: NowPlaying?
    public var problems: [Problem]
    public var held: [HeldPlay]
    public var recent: [RecentPlay]
    /// Only in native mode.
    public var native: NativeState?

    public init(generatedAt: Double, counts: [String: Int] = [:], sentToday: Int = 0, sentThisWeek: Int = 0,
                lastSnapshot: Double? = nil, lastRun: Double? = nil, listenerAlive: Double? = nil, nowPlaying: NowPlaying? = nil,
                problems: [Problem] = [], held: [HeldPlay] = [], recent: [RecentPlay] = [], native: NativeState? = nil) {
        self.generatedAt = generatedAt
        self.counts = counts
        self.sentToday = sentToday
        self.sentThisWeek = sentThisWeek
        self.lastSnapshot = lastSnapshot
        self.lastRun = lastRun
        self.listenerAlive = listenerAlive
        self.nowPlaying = nowPlaying
        self.problems = problems
        self.held = held
        self.recent = recent
        self.native = native
    }

    /// Held plays a person can decide on. A play that is on Last.fm already cannot be approved.
    public var toReview: [HeldPlay] { held.filter { !$0.onLastfm } }

    public var icon: IconState {
        if !problems.isEmpty || native?.needsSetup == true { return .needsAction }
        if native?.isPaused == true { return .paused }
        return toReview.isEmpty ? .normal : .review
    }
}

/// What there is to know when the app does the scrobbling itself.
public struct NativeState: Codable, Equatable, Sendable {
    public var needsSetup: Bool
    public var isPaused: Bool
    /// The switch "Send to Last.fm".
    public var isSending: Bool
    /// nil when nobody is signed in.
    public var username: String?
    /// The same name while the user still has to say whether the Python version scrobbled to it.
    public var accountToConfirm: String?
    public var hasOwnKey: Bool
    public var hasSharedKey: Bool
    /// Requests to Last.fm in this calendar month.
    public var requests: Int
    public var requestAllowance: Int

    public init(needsSetup: Bool = false, isPaused: Bool = false, isSending: Bool = true, username: String? = nil,
                hasOwnKey: Bool = false, hasSharedKey: Bool = false, requests: Int = 0, requestAllowance: Int = 50_000) {
        self.needsSetup = needsSetup
        self.isPaused = isPaused
        self.isSending = isSending
        self.username = username
        self.hasOwnKey = hasOwnKey
        self.hasSharedKey = hasSharedKey
        self.requests = requests
        self.requestAllowance = requestAllowance
    }
}

public enum IconState: String, Codable, Sendable, CaseIterable { case normal, paused, review, needsAction }

public struct Problem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case stopped, listenerSilent, runLate, sender, library, unknownOutcome
        // Only in native mode
        case signedOut, keychain, requests, history, offline, musicDenied, musicClosed, lastfmApp, secondScrobbler, check, confirmAccount
    }
    /// What a person can do about it with one click.
    public enum Action: String, Codable, Sendable { case openAccount, allowMusic, openMusic, dismissUnknown, chooseOldFolder }
    public var kind: Kind
    public var text: String
    /// The engine's own words, for a tooltip.
    public var detail: String?
    public var action: Action?

    public init(kind: Kind, text: String, detail: String? = nil, action: Action? = nil) {
        self.kind = kind
        self.text = text
        self.detail = detail
        self.action = action
    }
}

public struct HeldPlay: Codable, Equatable, Identifiable, Sendable {
    public static let lifetime = 13 * 86400.0

    public var id: Int64
    public var source: String
    public var ts: Double
    public var exact: Bool
    public var title: String
    public var artist: String
    public var reason: String
    public var album: String?
    public var pid: String?

    public init(id: Int64, source: String, ts: Double, exact: Bool, title: String, artist: String, reason: String,
                album: String? = nil, pid: String? = nil) {
        self.id = id
        self.source = source
        self.ts = ts
        self.exact = exact
        self.title = title
        self.artist = artist
        self.reason = reason
        self.album = album
        self.pid = pid
    }

    public var onLastfm: Bool { HeldReason(reason) == .onLastfm }

    /// Whole days until Last.fm no longer takes the play. 0 means it lapses today.
    public func daysLeft(now: Double) -> Int {
        min(13, max(0, Int(((ts + Self.lifetime - now) / 86400).rounded(.down))))
    }
}

public struct RecentPlay: Codable, Equatable, Identifiable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case sent, waiting, skipped, review, onLastfm, unknown
        /// The Last.fm app ran, and it scrobbles Mac plays itself.
        case leftToLastfmApp
    }

    public var id: Int64
    public var source: String
    public var ts: Double
    public var exact: Bool
    public var title: String
    public var artist: String
    public var outcome: Outcome
    public var album: String?
    public var pid: String?

    public init(id: Int64, source: String, ts: Double, exact: Bool, title: String, artist: String, outcome: Outcome,
                album: String? = nil, pid: String? = nil) {
        self.id = id
        self.source = source
        self.ts = ts
        self.exact = exact
        self.title = title
        self.artist = artist
        self.outcome = outcome
        self.album = album
        self.pid = pid
    }
}
