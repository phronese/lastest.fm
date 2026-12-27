import CryptoKit
import Foundation
import LastfmClient

/// Requests to Last.fm in one calendar month (UTC) with one API key, counted by this engine.
public struct RequestUsage: Equatable, Sendable {
    /// Like "2026-12".
    public var month: String
    public var requests: Int
    public var allowance: Int

    /// The part of the allowance that is used, 1 when all of it is.
    public var share: Double { allowance > 0 ? Double(requests) / Double(allowance) : 1 }
    public var isUsedUp: Bool { requests >= allowance }
}

/// The engine puts this around the transport it is given, so no call can be made without being counted.
struct CountingTransport: Transport {
    let engine: ScrobbleEngine
    let base: any Transport

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await engine.countRequest(apiKey: Self.apiKey(request))
        return try await base.send(request)
    }

    /// Taken from the request itself, because a sign-in can use another key than the one that is stored.
    private static func apiKey(_ request: HTTPRequest) -> String {
        let form = [request.url.query(percentEncoded: true) ?? "", request.body.map { String(decoding: $0, as: UTF8.self) } ?? ""]
        let pair = form.flatMap { $0.split(separator: "&") }.first { $0.hasPrefix("api_key=") }
        return pair?.dropFirst("api_key=".count).removingPercentEncoding ?? ""
    }
}

extension ScrobbleEngine {
    /// What was announced this month, as stored. Each step is announced once.
    private enum Step: Int {
        case none, warning, almost, usedUp
    }

    private static let almostShare = 0.9
    /// This month and the twelve before it.
    private static let monthsKept = 13

    /// Saved before the request leaves, so a crash or a timeout cannot lose it. Throws `RequestRefused` when the request
    /// must not be made. A request that cannot be counted is not made either.
    func countRequest(apiKey: String) throws {
        let now = clock(), month = Self.month(now), key = Self.keyID(apiKey), allowance = settings.monthlyRequestAllowance
        do {
            let db = try database()
            try db.transaction {
                guard try requestUsage(db, month, key).requests < allowance else {
                    throw RequestRefused("this month's Last.fm request allowance is used up")
                }
                if try db.run("UPDATE api_usage SET requests=requests+1 WHERE month=? AND key=?", [month, key]) == 0 {
                    try db.run("INSERT INTO api_usage VALUES(?,?,1,0)", [month, key])
                    try db.run("DELETE FROM api_usage WHERE month<?", [Self.month(now, back: Self.monthsKept - 1)])
                }
            }
        } catch let error as RequestRefused {
            throw error
        } catch {
            throw RequestRefused("the request could not be counted (\(error))")
        }
    }

    /// Of the key in use: each key has an allowance of its own.
    func requestUsage(_ db: Database) throws -> RequestUsage { try requestUsage(db, Self.month(clock()), currentKeyID) }

    private var currentKeyID: String { Self.keyID((try? credentials())?.apiKey ?? "") }

    /// Tells keys apart in the ledger without storing them.
    static func keyID(_ apiKey: String) -> String {
        SHA256.hash(data: Data("lastest.fm \(apiKey)".utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func requestUsage(_ db: Database, _ month: String, _ key: String) throws -> RequestUsage {
        let requests = try db.rows("SELECT requests FROM api_usage WHERE month=? AND key=?", [month, key]) { $0.int(0) ?? 0 }.first ?? 0
        return RequestUsage(month: month, requests: requests, allowance: settings.monthlyRequestAllowance)
    }

    /// Adds a warning the first time this month that a step is reached. When several are reached at once only the last is
    /// worth telling. Once all is used up every report says so, but there is one banner.
    func reportRequests(_ report: inout RunReport) {
        do {
            let db = try database()
            let usage = try requestUsage(db)
            let step: Step = if usage.isUsedUp { .usedUp }
                else if usage.share >= Self.almostShare { .almost }
                else if usage.share >= settings.requestWarningShare { .warning }
                else { .none }
            guard step != .none else { return }
            // Zero rows also when nothing was counted this month, which takes an allowance of zero
            let isNew = try db.run("UPDATE api_usage SET announced=? WHERE month=? AND key=? AND announced<?",
                                   [step.rawValue, usage.month, currentKeyID, step.rawValue]) == 1
            guard isNew || step == .usedUp else { return }
            let problem = Problem(.requestAllowance, Self.text(step, usage, warningShare: settings.requestWarningShare))
            report.problems.append(problem)
            if isNew { notify(problem) }
        } catch {
            report.problems.append(Problem(.failure, "the Last.fm requests could not be checked: \(error)"))
        }
    }

    private static func text(_ step: Step, _ usage: RequestUsage, warningShare: Double) -> String {
        func number(_ n: Int) -> String { n.formatted(.number.locale(Locale(identifier: "en_US"))) }
        let amount = "(\(number(usage.requests)) of \(number(usage.allowance)))"
        if step == .usedUp {
            return "This month's Last.fm request allowance is used up \(amount). Nothing is fetched or sent until next month. "
                + "Plays stay stored and go out then if they are still within Last.fm's 14-day limit."
        }
        let share = step == .almost ? almostShare : warningShare
        let part = share == 0.5 ? "Half" : "\(Int((share * 100).rounded()))%"
        return "\(part) of this month's Last.fm request allowance is used \(amount)."
    }

    /// The calendar month in UTC, as text that sorts by time.
    static func month(_ time: Double, back: Int = 0) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let parts = calendar.dateComponents([.year, .month], from: Date(timeIntervalSince1970: time))
        let months = parts.year! * 12 + parts.month! - 1 - back
        return String(format: "%04d-%02d", months / 12, months % 12 + 1)
    }
}
