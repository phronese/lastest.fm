import Foundation
import LastfmClient
import Testing
@testable import LastestEngine

private let T = World.start  // 15 January 2027
private let key = ScrobbleEngine.keyID("fake-api-key")  // the one in World
private let february = 1_801_440_000.0  // 1 February 2027, 00:00 UTC

struct RequestUsageTests {
    private func world(used: Int = 0, announced: Int = 0) throws -> World {
        let w = try World()
        if used > 0 { try w.db.run("INSERT INTO api_usage VALUES('2027-01',?,?,?)", [key, used, announced]) }
        return w
    }

    private func settings(_ w: World, allowance: Int) -> EngineSettings {
        var s = w.settings
        s.monthlyRequestAllowance = allowance
        return s
    }

    private func texts(_ problems: [Problem]) -> [String] {
        problems.filter { $0.kind == .requestAllowance }.map(\.text)
    }

    private func freshHistory(_ w: World) throws {
        try w.db.run("INSERT OR REPLACE INTO lf_fetch VALUES(?,0,0,0,NULL)", [w.clock.value - 10])
    }

    // MARK: counting

    @Test func aRunCountsItsHistoryAndItsBatches() async throws {
        let w = try world()
        for i in 0..<60 { try w.add(Double(1000 + 300 * i), "S\(i)") }
        let engine = w.engine()
        #expect(await engine.run().send.sent == 60)
        // The hourly fetch, the one before sending, and two batches
        #expect(w.lastfm.historyRequests.value == 2 && w.lastfm.posts.value.count == 2)
        #expect(try await engine.status().requests == RequestUsage(month: "2027-01", requests: 4, allowance: 50_000))
    }

    @Test func everyHistoryPageCounts() async throws {
        struct Pages: Transport {
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                try json(["recenttracks": ["track": [JSON](), "@attr": ["totalPages": "3"]]])
            }
        }
        let w = try world()
        let engine = ScrobbleEngine(settings: w.settings, credentials: { [keys = w.keys] in keys.value! }, transport: Pages(),
                                    library: w.library, lastfmAppRunning: { false }, pythonJobLoaded: { false }, clock: { T })
        await engine.run()
        #expect(try await engine.status().requests.requests == 3)
    }

    @Test func loginCallsThroughTheEnginesTransportCount() async throws {
        let w = try world()
        let engine = w.engine()
        let client = LastfmClient(apiKey: "fake-api-key", secret: "fake-secret", transport: engine.transport)
        w.lastfm.answers.value = [{ _ in try json(["token": "t"]) }, { _ in try json(["error": 14, "message": "x"], status: 403) },
                                  { _ in try json(["session": ["name": "somebody", "key": "k"]]) }]
        #expect(try await client.getToken() == "t")
        await #expect(throws: LastfmError.self) { try await client.getSession(token: "t") }
        #expect(try await client.getSession(token: "t").name == "somebody")
        #expect(try await engine.status().requests.requests == 3)
    }

    @Test(arguments: [URLError.Code.timedOut, .notConnectedToInternet, .networkConnectionLost])
    func failedBatchesCount(_ code: URLError.Code) async throws {
        let w = try world()
        try w.add(100, "A")
        try freshHistory(w)
        w.lastfm.answers.value = [{ _ in throw URLError(code) }]
        let engine = w.engine()
        #expect(await engine.run().send.unknown == 1)
        #expect(try await engine.status().requests.requests == 2)  // the history and the batch
    }

    @Test func failedHistoryFetchesCount() async throws {
        let w = try world()
        w.lastfm.historyFails.value = true
        let engine = w.engine()
        for _ in 0..<3 { await engine.run() }
        #expect(w.lastfm.historyRequests.value == 3)
        #expect(try await engine.status().requests.requests == 3)
    }

    @Test func theCountIsSavedBeforeTheRequestLeaves() async throws {
        let w = try world()
        let folder = w.folder
        let seen = Box(-1)
        w.lastfm.duringHistory.value = {
            let db = try? Database(path: folder.appendingPathComponent("lastest.db").path)
            seen.value = (try? db?.rows("SELECT requests FROM api_usage", []) { $0.int(0) ?? 0 }.first) ?? -1
        }
        await w.engine().run()
        #expect(seen.value == 1)
    }

    @Test func countsSurviveClosingAndReopening() async throws {
        let w = try world()
        let first = w.engine()
        await first.run()
        await first.close()
        #expect(try await first.status().requests.requests == 1)
        await first.close()
        let second = w.engine()
        #expect(try await second.status().requests.requests == 1)
        w.clock.value += 3600
        await second.run()
        #expect(try await second.status().requests.requests == 2)
    }

    // MARK: months

    @Test func aNewMonthStartsAtZero() async throws {
        #expect(ScrobbleEngine.month(february - 1) == "2027-01" && ScrobbleEngine.month(february) == "2027-02")
        #expect(ScrobbleEngine.month(february, back: 2) == "2026-12" && ScrobbleEngine.month(february, back: 12) == "2026-02")
        let w = try world()
        w.clock.value = february - 1
        let engine = w.engine()
        await engine.run()
        #expect(try await engine.status().requests.month == "2027-01")
        w.clock.value = february + 3600
        #expect(try await engine.status().requests == RequestUsage(month: "2027-02", requests: 0, allowance: 50_000))
        await engine.run()
        #expect(try await engine.status().requests.requests == 1)
        #expect(try w.db.rows("SELECT requests FROM api_usage ORDER BY month") { $0.int(0) } == [1, 1])
    }

    @Test func thirteenMonthsAreKept() async throws {
        let w = try world()
        for month in ["2025-06", "2025-12", "2026-01", "2026-02", "2026-12"] {
            try w.db.run("INSERT INTO api_usage VALUES(?,?,7,0)", [month, key])
        }
        await w.engine().run()
        #expect(try w.db.rows("SELECT month FROM api_usage ORDER BY month") { $0.text(0) }
                == ["2026-01", "2026-02", "2026-12", "2027-01"])
    }

    // MARK: warnings

    @Test func warnsOnceAtHalfAndOnceAtNinetyPercent() async throws {
        let w = try world(used: 24_999)
        let engine = w.engine()
        let half = "Half of this month's Last.fm request allowance is used (25,000 of 50,000)."
        #expect(texts(await engine.run().problems) == [half])
        #expect(try texts(await engine.status().problems) == [half])
        #expect(try await engine.status().requests.share == 0.5)
        w.clock.value += 3600
        #expect(texts(await engine.run().problems).isEmpty)
        await engine.close()
        let reopened = w.engine()
        w.clock.value += 3600
        #expect(texts(await reopened.run().problems).isEmpty)

        try w.db.run("UPDATE api_usage SET requests=44999")
        w.clock.value += 3600
        let almost = "90% of this month's Last.fm request allowance is used (45,000 of 50,000)."
        #expect(texts(await reopened.run().problems) == [almost])
        w.clock.value += 3600
        #expect(texts(await reopened.run().problems).isEmpty)
        #expect(texts(w.notices.value) == [half, almost])

        // A new month warns again
        w.clock.value = february
        try w.db.run("INSERT INTO api_usage VALUES('2027-02',?,25011,0)", [key])
        #expect(texts(await reopened.run().problems) == ["Half of this month's Last.fm request allowance is used (25,012 of 50,000)."])
    }

    @Test func belowTheShareThereIsNoWarning() async throws {
        let w = try world(used: 24_998)
        #expect(texts(await w.engine().run().problems).isEmpty)
    }

    @Test func theShareIsASetting() async throws {
        let w = try world(used: 24)
        var s = settings(w, allowance: 100)
        s.requestWarningShare = 0.25
        #expect(texts(await w.engine(s).run().problems) == ["25% of this month's Last.fm request allowance is used (25 of 100)."])
    }

    // MARK: the hard stop

    @Test(arguments: [true, false]) func usedUpSendsNothingAndChangesNoRow(refresh: Bool) async throws {
        let w = try world(used: 50, announced: 2)
        try w.add(100, "Pending", .pending); try w.add(1000, "Held", .held); try w.add(2000, "Unknown", .unknown)
        try w.add(3000, "Sent", .sent); try w.add(4000, "Rejected", .rejected)
        if !refresh { try freshHistory(w) }
        var s = settings(w, allowance: 50)
        s.refreshHistoryBeforeSending = refresh
        let engine = w.engine(s)
        let columns = ["title", "status", "reason", "sent_at"], before = try w.db.json(columns, "scrobbles ORDER BY rowid")
        let fetches = try w.db.rows("SELECT at FROM lf_fetch") { $0.double(0) }
        for _ in 0..<3 {
            let report = await engine.run()
            #expect(report.send == SendResult())
            #expect(texts(report.problems) == ["This month's Last.fm request allowance is used up (50 of 50). Nothing is fetched or "
                + "sent until next month. Plays stay stored and go out then if they are still within Last.fm's 14-day limit."])
            #expect(!report.problems.contains { [.history, .sender, .failure].contains($0.kind) })
            w.clock.value += 600
        }
        #expect(w.lastfm.posts.value.isEmpty && w.lastfm.historyRequests.value == 0)
        #expect(same(try w.db.json(columns, "scrobbles ORDER BY rowid"), before))
        #expect(try w.db.rows("SELECT at FROM lf_fetch") { $0.double(0) } == fetches)
        #expect(try await engine.status().requests == RequestUsage(month: "2027-01", requests: 50, allowance: 50))
        #expect(texts(w.notices.value).count == 1)
    }

    @Test func pendingPlaysGoOutInTheNextMonth() async throws {
        let w = try world(used: 50)
        w.clock.value = february - 7200
        try w.add(100, "A", .pending)
        let engine = w.engine(settings(w, allowance: 50))
        #expect(await engine.run().send.sent == 0)
        w.clock.value = february
        #expect(await engine.run().send.sent == 1)
    }

    /// Two history fetches and one batch fit. The second batch does not, and its rows were never marked.
    @Test func runningOutBetweenTwoBatches() async throws {
        let w = try world()
        for i in 0..<60 { try w.add(Double(1000 + 300 * i), "S\(i)") }
        let engine = w.engine(settings(w, allowance: 3))
        let report = await engine.run()
        #expect(report.send == SendResult(sent: 50))
        #expect(texts(report.problems).count == 1)
        #expect(w.lastfm.posts.value.count == 1)
        #expect(try w.ledger.counts() == ["sent": 50, "pending": 10])
        #expect(try w.db.rows("SELECT 1 FROM scrobbles WHERE status='pending' AND sent_at IS NOT NULL", [], { _ in }).isEmpty)
    }

    /// The last request goes to something else, such as a login, after the rows were marked.
    @Test func aBatchRefusedAtTheLastMomentStaysPending() async throws {
        let w = try world(used: 50)
        let engine = w.engine(settings(w, allowance: 50))
        let client = LastfmClient(apiKey: "fake-api-key", secret: "b", sessionKey: "c", transport: engine.transport)
        do throws(LastfmError) {
            _ = try await client.scrobble([Scrobble(artist: "Band", track: "A", timestamp: 1)])
            Issue.record("nothing may be sent")
        } catch {
            #expect(error.nothingStored)
            #expect(error == .invalidRequest("this month's Last.fm request allowance is used up"))
        }
        #expect(w.lastfm.posts.value.isEmpty)
        #expect(try await engine.status().requests.requests == 50)
    }

    @Test func enginesOnOneLedgerShareTheAllowance() async throws {
        let w = try world()
        let clients = (0..<4).map { _ in
            LastfmClient(apiKey: "a", secret: "b", transport: w.engine(settings(w, allowance: 25)).transport)
        }
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask { for _ in 0..<10 { _ = try? await client.recentTracks(user: "somebody", from: 0) } }
            }
        }
        #expect(w.lastfm.historyRequests.value == 25)
        #expect(try w.db.rows("SELECT requests FROM api_usage") { $0.int(0) } == [25])
    }

    // MARK: keys

    /// Changing to a key of one's own must work when the shared one is used up.
    @Test func eachKeyHasItsOwnAllowance() async throws {
        let w = try world(used: 50, announced: 3)
        try w.add(100, "A", .pending)
        let engine = w.engine(settings(w, allowance: 50))
        #expect(await engine.run().send.sent == 0)
        w.lastfm.answers.value = [{ _ in try json(["token": "t"]) }]
        #expect(try await LastfmClient(apiKey: "own", secret: "b", transport: engine.transport).getToken() == "t")
        #expect(try await engine.status().requests.requests == 50)
        w.keys.value?.apiKey = "own"
        #expect(try await engine.status().requests.requests == 1)
        #expect(await engine.run().send.sent == 1)
        w.keys.value?.apiKey = "fake-api-key"
        #expect(try await engine.status().requests.isUsedUp)
        #expect(try !w.dump().joined().contains("own"))
    }

    @Test func aTableWithoutKeysIsReplaced() throws {
        let w = try World()
        try w.db.execute("DROP TABLE api_usage; CREATE TABLE api_usage(month TEXT PRIMARY KEY, requests INTEGER, announced INTEGER)")
        try Schema.create(in: w.db)
        try Schema.create(in: w.db)
        try w.db.run("INSERT INTO api_usage VALUES('2027-01','k',1,0)")
        #expect(try w.db.rows("SELECT requests FROM api_usage WHERE key='k'") { $0.int(0) } == [1])
    }
}
