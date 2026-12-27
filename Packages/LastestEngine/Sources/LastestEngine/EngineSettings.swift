import Foundation

public enum PlaySource: String, Sendable, CaseIterable {
    case mac
    /// iPhone and iPad plays, from play counts that rose.
    case counts
}

/// A stretch of time in which a person had paused scrobbling. Times are Unix seconds.
public struct PausePeriod: Equatable, Codable, Sendable {
    public var from: Double
    /// nil while the pause lasts.
    public var to: Double?

    public init(from: Double, to: Double? = nil) {
        self.from = from
        self.to = to
    }

    /// Also a play that began earlier and was still going when the pause began.
    func overlaps(_ start: Double, _ end: Double) -> Bool { end > from && start < to ?? .infinity }
}

public struct EngineSettings: Equatable, Sendable {
    /// Holds the ledger, the recorder's two files, the stop file and the sender lock. Fixed for the life of an engine.
    public let dataFolder: URL
    /// The folder of the Python version this ledger was copied from: the one with config.json in it. Keep it for good.
    /// Nothing is sent unless its state/STOPPED exists, because otherwise both versions could send the same play. After
    /// archiving that folder, point this at the archive.
    public var importedFrom: URL?

    public var sendingEnabled = false
    /// Only plays that started at or after this Unix time are sent. A source without a time sends nothing.
    public var sendFrom: [PlaySource: Double] = [:]
    /// Mac plays that fall in one of these are recorded and never sent. They still explain a play count that rose, so
    /// they do not come back as iPhone plays. iPhone and iPad plays are not affected.
    public var macPauses: [PausePeriod] = []
    /// Most plays released for sending per run, for a careful first send. nil is no limit.
    public var promoteLimit: Int?
    /// A debug build never sends without this, whatever `sendingEnabled` says. Not public: only the tests can set it.
    var allowSendingFromDebugBuild = false

    // The three intended differences from the Python version.

    /// Fetch the Last.fm history again right before every send, and send nothing when that fails. Off is what Python
    /// does: accept a copy of up to two hours old.
    public var refreshHistoryBeforeSending = true
    /// Forget stored Last.fm history older than this. nil keeps everything, as Python does. Never less than 15 days:
    /// what is still inside the 14 days that are fetched would otherwise come back as a late arrival.
    public var historyKeepDays: Int? = 21
    /// Hold iPhone and iPad plays whose time is only an estimate. When a count rises by two or more, only the last play
    /// has a real time. The others can be from before the start time, or on Last.fm already at their real time, and no
    /// check on the estimated time can see that. Off is what Python does: send them.
    public var holdEstimatedPlays = true

    /// The most requests per calendar month with one API key. At this number the engine makes no more until the next month
    /// or until another key is used. It counts only its own requests, so for a key with more users this is not the whole
    /// picture.
    public var monthlyRequestAllowance = 50_000
    /// The part of the allowance at which the engine warns, once a month. It warns again at 90%.
    public var requestWarningShare = 0.5

    public init(dataFolder: URL) {
        self.dataFolder = dataFolder
    }

    /// The two files the recorder must write for this engine.
    public var eventFile: URL { dataFolder.appendingPathComponent("mac-events.jsonl") }
    public var heartbeatFile: URL { dataFolder.appendingPathComponent("listener.alive") }

    public static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// The only question the engine asks before it releases or sends anything.
    public var maySend: Bool { sendingEnabled && (!Self.isDebugBuild || allowSendingFromDebugBuild) }
}

/// The settings of the Python version's config.json.
public struct OldConfig: Equatable, Sendable {
    /// Only a real `true` counts, not 1 or "true".
    public var sendingEnabled: Bool
    public var sendFrom: [PlaySource: Double]
    public var promoteLimit: Int?
    /// Only for information. In Python it switched off a comparison with Last.fm.app's log, which was not ported. The
    /// check whether Last.fm.app is running never depended on it and is always on.
    public var lastfmAppCheck: Bool
    /// Where the file was. nil when it was read from data.
    public var folder: URL?
    /// Why sending is not switched on although the file says so. Empty when all is well.
    public var refusals: [String]

    public enum Failure: Error { case unreadable }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
        folder = url.deletingLastPathComponent()
    }

    public init(data: Data) throws {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw Failure.unreadable }
        sendingEnabled = Self.bool(json["sending_enabled"]) == true
        lastfmAppCheck = Self.bool(json["lastfm_app_check"]) ?? true
        let from = json["send_from"] as? [String: Any] ?? [:]
        sendFrom = [:]
        for source in PlaySource.allCases { sendFrom[source] = Self.number(from[source.rawValue]) }
        let limit = Self.number(json["promote_limit"])
        promoteLimit = limit.flatMap { Int(exactly: $0) }

        refusals = []
        // Without the exact start times every old row in the ledger could go out again
        for source in PlaySource.allCases where !(sendFrom[source].map { $0 > 0 } ?? false) {
            refusals.append("send_from has no start time for \(source.rawValue)")
        }
        if let raw = json["promote_limit"], !(raw is NSNull), promoteLimit == nil {
            refusals.append("promote_limit is not a whole number")
        }
    }

    /// Takes the values over. Sending is switched on only if it was on and nothing is missing.
    public func apply(to settings: EngineSettings) -> EngineSettings {
        var out = settings
        out.sendFrom = sendFrom.filter { $0.value > 0 }
        out.promoteLimit = promoteLimit
        if let folder { out.importedFrom = folder }
        out.sendingEnabled = sendingEnabled && refusals.isEmpty
        return out
    }

    private static func isBool(_ value: Any) -> Bool { CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() }

    private static func bool(_ value: Any?) -> Bool? {
        guard let value, isBool(value) else { return nil }
        return value as? Bool
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value, !isBool(value) else { return nil }
        return (value as? NSNumber)?.doubleValue
    }
}
