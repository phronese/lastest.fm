import Foundation

/// Texts that depend on numbers and times, kept apart from the views so they can be tested.
public enum Words {
    public static func headline(_ status: Status) -> String {
        let n = status.sentToday
        if status.native?.needsSetup == true { return "Lastest.fm is not set up yet." }
        let state = !status.problems.isEmpty ? "Needs attention. " : status.native?.isPaused == true ? "Paused. "
            : status.native?.isSending == false ? "Sending is off. " : "All good. "
        return state
            + (n == 1 ? "1 scrobble today." : "\(n == 0 ? "No" : String(n)) scrobbles today.")
    }

    public static func phoneCheck(_ status: Status, locale: Locale = .current) -> String {
        guard let at = status.lastSnapshot else { return "iPhone and iPad have not been checked yet." }
        let when = time(at, now: status.generatedAt, locale: locale)
        return "iPhone and iPad checked \(when.first?.isNumber == true && isToday(at, status.generatedAt) ? "at " : "")\(when)."
    }

    /// The same moment for a narrow column: "14:05", "Yesterday", "3 Dec" or "Not yet".
    public static func phoneCheckShort(_ status: Status, locale: Locale = .current) -> String {
        guard let at = status.lastSnapshot else { return "Not yet" }
        if isToday(at, status.generatedAt) { return clock(at, locale) }
        return isYesterday(at, status.generatedAt) ? "Yesterday" : day(at)
    }

    public static func review(_ count: Int) -> String { count == 1 ? "1 scrobble to review" : "\(count) scrobbles to review" }

    public static func daysLeft(_ days: Int) -> String {
        switch days {
        case 0: "Lapses today"
        case 1: "1 day left"
        default: "\(days) days left"
        }
    }

    public static func verdict(_ verdict: NowPlaying.Verdict) -> String {
        switch verdict {
        case .willScrobble: "Will scrobble"
        case .counted: "Counted"
        case .tooShort: "Too short to scrobble"
        case .noLength: "Unknown length, will not scrobble"
        case .paused: "Paused, will not scrobble"
        case .notSent: "Recorded, not sent"
        case .leftToLastfmApp: "Left to the Last.fm app"
        }
    }

    /// What there is to say about a recent track. Nothing when it simply is on Last.fm.
    public static func note(_ outcome: RecentPlay.Outcome) -> String? {
        switch outcome {
        case .sent, .onLastfm: nil
        case .waiting: "Waiting"
        case .skipped: "Skipped"
        case .leftToLastfmApp: "Left to Last.fm app"
        case .review: "To review"
        case .unknown: "Not certain"
        }
    }

    /// What a move from the Python version would lead to.
    public static func move(_ check: PythonMove.Check) -> String {
        func plays(_ n: Int) -> String { n == 0 ? "No plays" : n == 1 ? "1 play" : "\(n) plays" }
        let waiting = "\(plays(check.plays.count)) would be released for Last.fm, and \(plays(check.pending).lowercased()) \(check.pending == 1 ? "was" : "were") already on the way."
        return waiting + (check.sends ? "" : " The Python version was not sending, so the app starts with sending off.")
    }

    private static func isToday(_ at: Double, _ now: Double) -> Bool {
        Calendar.current.isDate(Date(timeIntervalSince1970: at), inSameDayAs: Date(timeIntervalSince1970: now))
    }

    private static func isYesterday(_ at: Double, _ now: Double) -> Bool {
        Calendar.current.date(byAdding: .day, value: -1, to: Date(timeIntervalSince1970: now)).map {
            Calendar.current.isDate(Date(timeIntervalSince1970: at), inSameDayAs: $0)
        } ?? false
    }

    private static func clock(_ at: Double, _ locale: Locale) -> String {
        let format = DateFormatter()
        format.locale = locale
        format.dateStyle = .none
        format.timeStyle = .short
        return format.string(from: Date(timeIntervalSince1970: at))
    }

    private static func day(_ at: Double) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_GB")
        format.dateFormat = "d MMM"
        return format.string(from: Date(timeIntervalSince1970: at))
    }

    /// "14:05", "yesterday 14:05" or "3 Dec 14:05". An estimated time gets "about" in front.
    public static func time(_ at: Double, now: Double, exact: Bool = true, locale: Locale = .current) -> String {
        let text = (exact ? "" : "about ") + clock(at, locale)
        if isToday(at, now) { return text }
        return (isYesterday(at, now) ? "yesterday " : day(at) + " ") + text
    }

    /// "3 minutes ago" or "2 hours ago", and from yesterday on the time itself. Just after midnight the last few
    /// hours still count as hours.
    public static func relative(_ at: Double, now: Double, exact: Bool = true, locale: Locale = .current) -> String {
        let minutes = Int(max(0, now - at) / 60), hours = minutes / 60
        guard isToday(at, now) || hours < 3 else { return time(at, now: now, exact: exact, locale: locale) }
        if minutes == 0 { return "just now" }
        let amount = hours == 0 ? "\(minutes) minute" + (minutes == 1 ? "" : "s") : "\(hours) hour" + (hours == 1 ? "" : "s")
        return "\(exact ? "" : "about ")\(amount) ago"
    }
}

public enum LastfmLink {
    public static let home = URL(string: "https://www.last.fm")!

    public static func track(title: String, artist: String) -> URL? {
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        return URL(string: "https://www.last.fm/music/\(part(artist))/_/\(part(title))")
    }

    public static func artist(_ name: String) -> URL? {
        name.isEmpty ? nil : URL(string: "https://www.last.fm/music/\(part(name))")
    }

    public static func profile(_ name: String) -> URL? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : URL(string: "https://www.last.fm/user/\(part(name))")
    }

    /// Last.fm writes a space as + and therefore a real plus sign as %252B.
    private static func part(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-_.~ ")
        return (text.replacingOccurrences(of: "+", with: "%2B").addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            .replacingOccurrences(of: " ", with: "+")
    }
}
