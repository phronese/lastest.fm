import Foundation
import LastestEngine

/// Puts the engine's own words into a sentence for a person, with a button where one helps.
enum ProblemTexts {
    /// Most serious first. The popover shows the first one.
    private static let order: [Problem.Kind] = [
        .signedOut, .stopped, .keychain, .confirmAccount, .listenerSilent, .requests, .history, .offline, .musicDenied, .lastfmApp,
        .secondScrobbler, .musicClosed, .sender, .library, .check, .unknownOutcome,
    ]

    /// - lastLibraryCheck: the last good reading of the Music library, if there ever was one.
    static func problems(_ found: [LastestEngine.Problem], lastLibraryCheck: Double?, now: Double) -> [Problem] {
        var out: [Problem] = []
        for problem in found {
            if let one = text(problem, lastLibraryCheck: lastLibraryCheck, now: now), !out.contains(where: { $0.kind == one.kind }) {
                out.append(one)
            }
        }
        return sorted(out)
    }

    static func sorted(_ problems: [Problem]) -> [Problem] {
        problems.sorted { (order.firstIndex(of: $0.kind) ?? order.count) < (order.firstIndex(of: $1.kind) ?? order.count) }
    }

    /// nil for what a person does not need to know.
    static func text(_ problem: LastestEngine.Problem, lastLibraryCheck: Double?, now: Double) -> Problem? {
        let detail = problem.text
        func make(_ kind: Problem.Kind, _ text: String, _ action: Problem.Action? = nil) -> Problem {
            Problem(kind: kind, text: text, detail: detail, action: action)
        }
        switch problem.kind {
        case .stopped:
            if code(in: detail) == 33 {
                return make(.stopped, "The owner of the API key has no active Last.fm Pro subscription. Nothing is sent. Use a key of "
                            + "your own, or sign in again once the subscription is active.", .openAccount)
            }
            let keyIsBad = [10, 13, 26].contains(code(in: detail) ?? 0)
            return make(.stopped, code(in: detail) == nil ? "Sending has stopped after an unexpected problem. Sign in again to go on."
                : keyIsBad ? "Last.fm no longer accepts the API key. Nothing is sent."
                : "Last.fm refused the sign-in. Nothing is sent until you sign in again.", .openAccount)
        case .listener: return make(.listenerSilent, "Plays on this Mac are not being recorded right now.")
        case .history, .sender: return connection(problem, make)
        case .library:
            let age = lastLibraryCheck.map { now - $0 } ?? .infinity
            if detail.contains("-1743") {
                return make(.musicDenied, "Lastest.fm may not read Music, so iPhone and iPad plays are missing.", .allowMusic)
            }
            if detail.contains("Music is not open") {
                return age <= 86400 ? nil : make(.musicClosed, lastLibraryCheck == nil
                    ? "Open Music, so that iPhone and iPad plays can be counted."
                    : "Music has been closed for more than a day. Open it to pick up iPhone and iPad plays.", .openMusic)
            }
            // One failed reading is no news. The next one covers the same period.
            guard detail.hasPrefix("no library snapshot"), detail.contains("(") else { return nil }
            return make(.library, "The Music library could not be read, so iPhone and iPad plays are missing.")
        case .secondWriter:
            return make(.secondScrobbler, "Another scrobbler also sends plays to this account. Turn it off to prevent doubles.")
        case .lastfmAppRunning: return lastfmApp
        case .unknownOutcome:
            let n = Int(detail.prefix { $0.isNumber }) ?? 0
            return make(.unknownOutcome, n == 1 ? "1 play may or may not have reached Last.fm. It will not be sent again."
                : "\(n) plays may or may not have reached Last.fm. They will not be sent again.", .dismissUnknown)
        case .requestAllowance:
            return make(.requests, detail.contains("used up")
                ? "This month's requests to Last.fm are used up. Plays are kept and sent next month if they are not too old." : detail)
        case .failure: return make(.check, "The last check for new plays did not finish.")
        case .heldPlays, .damagedEvents: return nil  // the plays themselves are in the review list
        }
    }

    static let lastfmApp = Problem(kind: .lastfmApp, text: "The Last.fm app is running, so plays on this Mac are left to it. "
                                   + "To let Lastest.fm scrobble them, quit the Last.fm app. iPhone and iPad plays are still scrobbled.")
    static let signedOut = Problem(kind: .signedOut, text: "You are not signed in to Last.fm. Plays are recorded, but not sent.",
                                   action: .openAccount)
    static let keychain = Problem(kind: .keychain, text: "The Keychain cannot be read, so nothing is sent.", action: .openAccount)
    static func confirmAccount(_ name: String) -> Problem {
        Problem(kind: .confirmAccount, text: "Is \(name) the account that the Python version scrobbled to? Nothing is sent until you answer.",
                action: .openAccount)
    }
    static let debugBuild = Problem(kind: .sender, text: "This is a debug build. It never sends anything to Last.fm.")
    static let otherCopy = Problem(kind: .listenerSilent, text: "Another copy of Lastest.fm is running. Quit one of them.")

    private static func connection(_ problem: LastestEngine.Problem,
                                   _ make: (Problem.Kind, String, Problem.Action?) -> Problem) -> Problem? {
        let detail = problem.text
        if detail.contains(/URLError -(?:1001|1003|1004|1005|1006|1009|1018|1020)\b/) {
            return make(.offline, "No connection to Last.fm. Plays are kept and sent later.", nil)
        }
        switch code(in: detail) {
        case 32?, 33?:
            return make(.history, "The API key cannot read your listening history, because its owner has no active Last.fm Pro "
                        + "subscription. Without that check nothing is sent.", .openAccount)
        case 17?:
            return make(.history, "Your listening history on Last.fm is hidden, so doubles cannot be ruled out and nothing is sent. "
                        + "Turn off \"Hide recent listening information\" in your Last.fm privacy settings.", nil)
        case 4?, 9?, 10?, 13?, 26?: return make(.history, "Last.fm no longer accepts the API key. Nothing is sent.", .openAccount)
        default: break
        }
        // Signed out, and the request allowance, have their own message
        if detail.contains("no Last.fm") || detail.contains("Last.fm keys") || detail.contains("allowance") { return nil }
        if problem.kind == .history { return make(.history, "Your listening history could not be read. Until that works, nothing is sent.", nil) }
        if detail.contains("another send run is busy") { return otherCopy }
        if detail.contains("still runs on this Mac") {
            return make(.sender, detail.hasPrefix("could not check")
                ? "It could not be checked whether the Python version is still active on this Mac, so nothing is sent."
                : "The Python version is still active on this Mac. Stop it first, because both could send the same play.", nil)
        }
        // Its folder was moved or forgotten, or the stop file in it is gone
        if detail.contains("its folder is not set") || detail.contains("no STOPPED file") {
            return make(.sender, "The Python version can still send. Until it is stopped, this app sends nothing. Did you move its "
                        + "folder? Then choose it again.", .chooseOldFolder)
        }
        if detail.contains("Python version") { return make(.sender, "The Python version can still send. Until it is stopped, this app sends nothing.", nil) }
        if detail.contains("daily scrobble limit") { return make(.sender, "Last.fm takes no more scrobbles today. The rest follows later.", nil) }
        if detail.contains("send cap") || detail.contains("unknown outcome") { return nil }
        return make(.sender, "The last attempt to send scrobbles to Last.fm ran into a problem.", nil)
    }

    private static func code(in text: String) -> Int? {
        text.firstMatch(of: /Last\.fm error (\d+)/).flatMap { Int($0.1) }
    }
}
