import Foundation

/// One row of a scrobbles table.
struct LedgerRow {
    struct Key: Hashable { var source: String, ts: Int, title: String, artist: String }

    var id: Int64
    var key: Key
    var exact: Bool
    var status: String
    var reason: String?
    var firstSeen: Double
    var sentAt: Double?
    var duration: Double

    static func load(_ url: URL) throws -> [Key: LedgerRow] {
        let rows = try ReadOnlyDatabase(url).rows(
            "SELECT rowid,source,ts,title,artist,exact,status,reason,first_seen,sent_at,dur FROM scrobbles").map {
            LedgerRow(id: Int64($0[0].double!), key: Key(source: $0[1].string ?? "", ts: Int($0[2].double ?? 0),
                                                       title: $0[3].string ?? "", artist: $0[4].string ?? ""),
                      exact: $0[5].double == 1, status: $0[6].string ?? "", reason: $0[7].string,
                      firstSeen: $0[8].double ?? 0, sentAt: $0[9].double, duration: $0[10].double ?? 0)
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })
    }

    /// What it comes down to for the listener.
    var outcome: String {
        switch status {
        case "sent", "sending", "pending", "would_send", "unknown": "send"
        default: status
        }
    }

    var text: String {
        "\(key.source) \(stamp(Double(key.ts))) \(key.artist) | \(key.title) (\(Int(duration)) s, "
            + "\(exact ? "exact" : "estimated") time) \(status)" + (reason.map { ": \($0)" } ?? "")
            + ", first seen \(stamp(firstSeen))" + (sentAt.map { ", sent \(stamp($0))" } ?? "")
    }
}

func stamp(_ time: Double) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return format.string(from: Date(timeIntervalSince1970: time))
}

struct Comparison {
    var lines: [String] = []
    /// Rows that differ in presence, outcome, status or reason.
    var differences = 0

    init(swift: [LedgerRow.Key: LedgerRow], python: [LedgerRow.Key: LedgerRow]) {
        func section(_ title: String, _ rows: [String]) {
            lines.append("\(title): \(rows.count)")
            lines += rows.map { "    " + $0 }
        }
        func ordered(_ keys: some Sequence<LedgerRow.Key>) -> [LedgerRow.Key] {
            keys.sorted { ($0.ts, $0.source, $0.title) < ($1.ts, $1.source, $1.title) }
        }
        let both = ordered(Set(swift.keys).intersection(python.keys))
        let sends = { (row: LedgerRow?) in row?.outcome == "send" }
        func pair(_ k: LedgerRow.Key) -> String {
            "Swift: \(swift[k]?.text ?? "no such play") || Python: \(python[k]?.text ?? "no such play")"
        }
        let all = ordered(Set(swift.keys).union(python.keys))
        let extra = all.filter { sends(swift[$0]) && !sends(python[$0]) }
        let missing = all.filter { !sends(swift[$0]) && sends(python[$0]) }
        let otherwise = all.filter { sends(swift[$0]) == sends(python[$0]) && swift[$0]?.outcome != python[$0]?.outcome }
        let status = both.filter { swift[$0]!.outcome == python[$0]!.outcome && swift[$0]!.status != python[$0]!.status }
        let reason = both.filter { swift[$0]!.outcome == python[$0]!.outcome && swift[$0]!.reason != python[$0]!.reason }
        let details = both.filter {
            let a = swift[$0]!, b = python[$0]!
            return a.exact != b.exact || a.duration != b.duration || abs(a.firstSeen - b.firstSeen) > 0.001
        }
        let when = both.filter { abs((swift[$0]!.sentAt ?? 0) - (python[$0]!.sentAt ?? 0)) > 0.001 }

        lines.append("rows: Swift \(swift.count), Python \(python.count), same play in both \(both.count)")
        for (name, table) in [("Swift", swift), ("Python", python)] {
            let counts = Dictionary(grouping: table.values) { "\($0.key.source) \($0.status)" }.mapValues(\.count)
            lines.append("    \(name): " + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        }
        section("Swift sends or would send, Python does not", extra.map(pair))
        section("Python sends or would send, Swift does not", missing.map(pair))
        section("held against rejected, or only in one ledger", otherwise.map(pair))
        section("same outcome, other status", status.map(pair))
        section("same outcome, other reason", reason.map(pair))
        section("same play, other estimate flag, duration or time of discovery", details.map(pair))
        section("sent at another moment", when.map(pair))
        differences = Set(extra + missing + otherwise + status + reason + details + when).count
    }
}
