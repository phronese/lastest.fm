import Foundation

/// Why a play waits for a person, in plain words. The engine's own texts are matched by a part that does not change.
public enum HeldReason: String, CaseIterable, Codable, Sendable {
    case onLastfm, alreadyCounted, manyAtOnce, manyOfOne, notWatched, alsoOnMac, otherVersion, missedEnd, newInLibrary,
         noNewDate, twiceAtOnce, estimated, tooOld, wrongTime, incomplete, other

    /// The order matters: a reason can consist of several parts, and "already on Last.fm" always wins, because the
    /// engine refuses to scrobble those.
    private static let marks: [(HeldReason, [String])] = [
        (.onLastfm, ["already on Last.fm"]),
        (.alreadyCounted, ["already in the ledger"]),
        (.manyAtOnce, ["from one library snapshot", "with an old play date in one library snapshot"]),
        (.manyOfOne, ["plays of one track in one snapshot"]),
        (.notWatched, ["listener was not running", "the Mac log does not cover", "taken from the log"]),
        (.alsoOnMac, ["same track was playing on the Mac", "may be a Mac play of this track"]),
        (.otherVersion, ["a Mac play with another title"]),
        (.missedEnd, ["ran far past the end"]),
        (.newInLibrary, ["new track with an existing count"]),
        (.noNewDate, ["count rose without a new play date"]),
        (.twiceAtOnce, ["same song counted twice"]),
        (.estimated, ["the time of this play is an estimate"]),
        (.tooOld, ["too old for Last.fm", "older than 13 days"]),
        (.wrongTime, ["timestamp is in the future"]),
        (.incomplete, ["no time, title or artist"]),
    ]

    public init(_ text: String) {
        self = Self.marks.first { $0.1.contains { text.contains($0) } }?.0 ?? .other
    }

    public var title: String {
        switch self {
        case .onLastfm: "Already on Last.fm"
        case .alreadyCounted: "Probably counted already"
        case .manyAtOnce: "Many plays at once"
        case .manyOfOne: "One song, many plays"
        case .notWatched: "May have been played on this Mac"
        case .alsoOnMac: "Same song was playing on this Mac"
        case .otherVersion: "May be another version of a Mac play"
        case .missedEnd: "The end of the song was missed"
        case .newInLibrary: "New in your library with older plays"
        case .noNewDate: "Play count went up without a new play"
        case .twiceAtOnce: "Counted twice at the same moment"
        case .estimated: "Played more than once"
        case .tooOld: "Too old for Last.fm"
        case .wrongTime: "The time looks wrong"
        case .incomplete: "Title or artist is missing"
        case .other: "Needs a look"
        }
    }

    public var explanation: String {
        switch self {
        case .onLastfm: "Nothing to do. Last.fm has these plays, so they will not be sent again."
        case .alreadyCounted: "A play of the same song at about the same time is on its way or was sent."
        case .manyAtOnce: "This often means that a library sync restored old play counts, not that you listened."
        case .manyOfOne: "A sync can restore old play counts. Scrobble these only if you had the song on repeat."
        case .notWatched: "Mac plays were not recorded at that time, so these may not come from your iPhone or iPad."
        case .alsoOnMac: "This could be the Mac play that is counted already."
        case .otherVersion: "A Mac play with a different title ended at the same moment."
        case .missedEnd: "It is not certain that you listened long enough."
        case .newInLibrary: "The song brought its play count along when it was added. Those may be old plays."
        case .noNewDate: "Listening normally changes both. This may be a sync correction."
        case .twiceAtOnce: "The library shows two plays that ended at the same time."
        case .estimated: "Your library only knows when the last play was. This earlier one may be on Last.fm already, or from before you started."
        case .tooOld: "Last.fm does not accept plays from more than two weeks ago."
        case .wrongTime: "The play is dated in the future."
        case .incomplete: "Last.fm needs a time, a title and an artist."
        case .other: "The scrobbler was not sure about these plays."
        }
    }
}

public struct HeldGroup: Equatable, Identifiable, Sendable {
    public var reason: HeldReason
    public var plays: [HeldPlay]
    public var id: String { reason.rawValue }

    /// Whether "Scrobble all" makes sense: Last.fm refuses every play in the other groups.
    public var canScrobbleAll: Bool {
        switch reason {
        case .onLastfm, .tooOld, .wrongTime, .incomplete: false
        default: plays.count > 1
        }
    }
}

/// What to say before many plays are scrobbled at once.
public func scrobbleAllWarning(_ plays: [HeldPlay]) -> String {
    let text = "They go to Last.fm with the next check, and you cannot take them back here. Plays that are on Last.fm already are left out."
    switch plays.filter({ !$0.exact }).count {
    case 0: return text
    case 1: return text + " The time of 1 play is an estimate, so a double of it may not be noticed."
    case let n: return text + " The times of \(n) plays are estimates, so doubles of those may not be noticed."
    }
}

/// Groups with something to decide first, the group that is on Last.fm already last. Newest play on top.
public func groupHeld(_ held: [HeldPlay]) -> [HeldGroup] {
    let groups = Dictionary(grouping: held) { HeldReason($0.reason) }
    return HeldReason.allCases.sorted { ($0 == .onLastfm ? 1 : 0) < ($1 == .onLastfm ? 1 : 0) }.compactMap { reason in
        groups[reason].map { HeldGroup(reason: reason, plays: $0.sorted { ($0.ts, $0.id) > ($1.ts, $1.id) }) }
    }
}
