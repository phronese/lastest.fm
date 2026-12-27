import Foundation
import LastestEngine

/// What the app itself remembers in native mode, in settings.json next to the ledger. Holds no keys.
public struct NativeSettings: Codable, Equatable, Sendable {
    /// Set by Start at the end of the first run, or by a move from the Python version.
    public var setupDone = false
    public var sendingEnabled = false
    public var sendMacFrom: Double?
    public var sendCountsFrom: Double?
    public var promoteLimit: Int?
    /// The folder of the Python version that this ledger was copied from.
    public var importedFrom: String?
    public var pauses: [PausePeriod] = []
    /// The user of the last sign-in, also after signing out. After a move only once the user has confirmed the account.
    public var lastAccount: String?
    /// Signing out switched sending off. Signing in to the same account switches it on again.
    public var resumesAfterSignIn = false
    /// nil when not known yet.
    public var isSubscriber: Bool?
    public var ownKeyOffered = false

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        setupDone = try c.decodeIfPresent(Bool.self, forKey: .setupDone) ?? false
        sendingEnabled = try c.decodeIfPresent(Bool.self, forKey: .sendingEnabled) ?? false
        sendMacFrom = try c.decodeIfPresent(Double.self, forKey: .sendMacFrom)
        sendCountsFrom = try c.decodeIfPresent(Double.self, forKey: .sendCountsFrom)
        promoteLimit = try c.decodeIfPresent(Int.self, forKey: .promoteLimit)
        importedFrom = try c.decodeIfPresent(String.self, forKey: .importedFrom)
        pauses = try c.decodeIfPresent([PausePeriod].self, forKey: .pauses) ?? []
        lastAccount = try c.decodeIfPresent(String.self, forKey: .lastAccount)
        resumesAfterSignIn = try c.decodeIfPresent(Bool.self, forKey: .resumesAfterSignIn) ?? false
        isSubscriber = try c.decodeIfPresent(Bool.self, forKey: .isSubscriber)
        ownKeyOffered = try c.decodeIfPresent(Bool.self, forKey: .ownKeyOffered) ?? false
    }

    /// Nobody knows yet whether the plays from the Python version belong to the account that is signed in.
    var needsAccountConfirmed: Bool { setupDone && importedFrom != nil && lastAccount == nil }

    public var isPaused: Bool { pauses.contains { $0.to == nil } }

    mutating func setPaused(_ on: Bool, at now: Double) {
        if on {
            if !isPaused { pauses.append(PausePeriod(from: now)) }
        } else {
            for i in pauses.indices where pauses[i].to == nil { pauses[i].to = now }
        }
        // Older plays can no longer be sent anyway
        pauses.removeAll { ($0.to ?? .infinity) < now - 30 * 86400 }
    }

    /// Nothing from before this moment is sent, also not plays that turn up later.
    mutating func sendOnly(from now: Double) {
        sendMacFrom = now
        sendCountsFrom = now
    }

    func engineSettings(folder: URL) -> EngineSettings {
        var out = EngineSettings(dataFolder: folder)
        out.sendingEnabled = setupDone && sendingEnabled && !needsAccountConfirmed
        out.sendFrom[.mac] = sendMacFrom
        out.sendFrom[.counts] = sendCountsFrom
        out.promoteLimit = promoteLimit
        out.importedFrom = importedFrom.map { URL(fileURLWithPath: $0) }
        out.macPauses = pauses
        return out
    }

    static func file(in folder: URL) -> URL { folder.appendingPathComponent("settings.json") }

    /// A missing or damaged file gives the defaults: nothing is sent and the first run comes again.
    static func load(from folder: URL) -> NativeSettings {
        (try? Data(contentsOf: file(in: folder))).flatMap { try? JSONDecoder().decode(NativeSettings.self, from: $0) } ?? .init()
    }

    func save(in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.file(in: folder), options: .atomic)
    }
}
