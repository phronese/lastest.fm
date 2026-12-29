import Foundation
import LastestCounts
import LastfmClient
import Testing
@testable import LastestEngine

private let T = World.start

private func track(_ at: Double, _ state: String, _ n: Int, ms: Int = 200_000) -> JSON {
    ["at": at, "state": state, "name": "Song \(n)", "artist": "Band", "album": "Record", "total_ms": ms, "pid": pid(n)]
}
private func pid(_ n: Int) -> String { String(format: "%016X", n) }
private func lib(_ n: Int, _ count: Int, _ played: Double?) -> LibraryTrack {
    LibraryTrack(pid: pid(n), name: "Song \(n)", artist: "Band", album: "Record", dur: 200, count: count, played: played, cloud: "matched")
}

struct EngineTests {
    // MARK: end to end

    /// Song 1 is played on the Mac, song 2 on a phone. Both counts rise. Each is sent once, whatever happens next.
    @Test func eventsAndSnapshotsAreSentOnce() async throws {
        let w = try World(now: T)
        w.lastfm.remembers.value = true
        w.library.tracks.value = [lib(1, 5, T - 90_000), lib(2, 7, T - 90_000)]
        try w.writeEvents([["at": T - 5000, "event": "start", "last_alive": NSNull(), "boot": NSNull()]], alive: T)
        var settings = w.settings
        settings.sendFrom = [.mac: T, .counts: T]
        let engine = w.engine(settings)
        let first = await engine.run()  // the baseline
        #expect(first.problems == [])
        #expect(first.send == SendResult())

        w.clock.value = T + 3700
        w.library.tracks.value = [lib(1, 6, T + 300), lib(2, 8, T + 1000)]
        try w.writeEvents([["at": T - 5000, "event": "start", "last_alive": NSNull(), "boot": NSNull()],
                           track(T + 100, "Playing", 1), track(T + 300, "Stopped", 1)], alive: T + 3700)
        let second = await engine.run()
        #expect(second.macAdded == 1)
        #expect(second.snapshotsWaiting == 1)  // two minutes for the last events to be written
        #expect(second.send.sent == 1)

        w.clock.value = T + 4300
        try w.setAlive(T + 4300)
        let third = await engine.run()
        #expect(third.countsAdded == 1)
        #expect(third.send.sent == 1)
        #expect(third.problems == [])
        #expect(try w.statuses() == ["Song 1": "sent", "Song 2": "sent"])
        #expect(w.lastfm.posts.value.map { $0.form["track[0]"] } == ["Song 1", "Song 2"])
        #expect(w.lastfm.posts.value.map { $0.form["timestamp[0]"] } == ["\(Int(T) + 100)", "\(Int(T) + 800)"])

        // The same input again: nothing is added and nothing is sent, also by a new engine and after another snapshot
        let rows = try w.db.json(["source", "ts", "title", "status", "sent_at"], "scrobbles ORDER BY rowid")
        await engine.close()
        for (engine, later) in [(engine, 4300.0), (engine, 4900), (w.engine(settings), 5500), (w.engine(settings), 9000), (w.engine(settings), 9600)] {
            w.clock.value = T + later
            try w.setAlive(T + later)
            let again = await engine.run()
            #expect(again.macAdded == 0 && again.countsAdded == 0 && again.promoted == 0 && again.send == SendResult())
            #expect(again.problems == [])
            await engine.close()
        }
        #expect(w.lastfm.posts.value.count == 2)
        #expect(same(try w.db.json(["source", "ts", "title", "status", "sent_at"], "scrobbles ORDER BY rowid"), rows))
    }

    // MARK: what may send

    @Test func sendingIsOffByDefault() async throws {
        let w = try World()
        try w.add(100, "A"); try w.add(1000, "B", .pending)
        #expect(EngineSettings(dataFolder: w.folder).sendingEnabled == false)
        var s = EngineSettings(dataFolder: w.folder)
        s.sendFrom = [.mac: 1, .counts: 1]
        s.allowSendingFromDebugBuild = true
        let report = await w.engine(s).run()
        #expect(report.promoted == 0 && w.lastfm.posts.value.isEmpty)
        #expect(try w.statuses() == ["A": "would_send", "B": "pending"])
    }

    @Test func aDebugBuildNeedsAnExplicitPermission() async throws {
        let w = try World()
        try w.add(100, "A"); try w.add(1000, "B", .pending); try w.add(2000, "C", .held)
        var s = w.settings
        s.allowSendingFromDebugBuild = false
        #expect(s.maySend == !EngineSettings.isDebugBuild)
        guard EngineSettings.isDebugBuild else { return }
        let engine = w.engine(s)
        _ = await engine.run()
        #expect(try await engine.approve([w.id("C")]) == 1)
        #expect(w.lastfm.posts.value.isEmpty)
        #expect(try w.statuses() == ["A": "would_send", "B": "pending", "C": "would_send"])
        #expect(try await engine.status().maySend == false)
        s.allowSendingFromDebugBuild = true
        try await engine.update(s)
        _ = await engine.run()
        #expect(try w.statuses() == ["A": "sent", "B": "sent", "C": "sent"])
    }

    @Test func onlyOneEngineOnAFolderEverSends() async throws {
        let w = try World()
        try w.add(100, "A")
        let one = w.engine(), two = w.engine()
        #expect(await one.run().send.sent == 1)
        try w.add(1000, "B")
        // The first engine does nothing at this moment, but it stays the sender
        #expect(await two.run().send.warning == "another send run is busy")
        #expect(try w.statuses()["B"] == "pending")
        #expect(w.lastfm.posts.value.count == 1)
        // Sending is switched off in the first one: then the second may
        var off = w.settings
        off.sendingEnabled = false
        try await one.update(off)
        #expect(await two.run().send.sent == 1)
        #expect(await one.run().send.sent == 0)
        await two.close()
        try await one.update(w.settings)
        try w.add(3000, "C")
        #expect(await one.run().send.sent == 1)
    }

    @Test func twoEnginesAtTheSameMomentSendEachPlayOnce() async throws {
        let w = try World()
        for i in 0..<120 { try w.add(Double(1000 + 300 * i), "S\(i)") }
        let engines = (0..<4).map { _ in w.engine() }
        await withTaskGroup(of: Void.self) { group in
            for e in engines { group.addTask { _ = await e.run() } }
        }
        let sent = w.lastfm.posts.value.flatMap { p in (0..<FakeLastfm.count(p.form)).map { p.form["track[\($0)]"]! } }
        #expect(sent.count == 120 && Set(sent).count == 120)
    }

    @Test func aRemovedLockFileIsNoticed() throws {
        let w = try World()
        let lock = try #require(SenderLock(w.url("send.lock")))
        #expect(lock.isInPlace && SenderLock(w.url("send.lock")) == nil)
        try FileManager.default.removeItem(at: w.url("send.lock"))
        #expect(!lock.isInPlace)
        let other = SenderLock(w.url("send.lock"))
        #expect(other != nil && !lock.isInPlace)
    }

    /// A failed attempt once closed its file twice. The second close hit a file that another thread had just opened.
    @Test func aRefusedLockLeavesOtherFilesAlone() async throws {
        let w = try World()
        let lock = try #require(SenderLock(w.url("send.lock"))), path = w.url("send.lock")
        async let refused = Task.detached { (0..<20_000).allSatisfy { _ in SenderLock(path) == nil } }.value
        async let intact = Task.detached {
            (0..<20_000).allSatisfy { _ in
                let fd = open("/dev/null", O_RDONLY)
                usleep(1)
                return close(fd) == 0
            }
        }.value
        #expect(await refused)
        #expect(await intact)
        withExtendedLifetime(lock) {}
    }

    @Test func refusedLoginStopsUntilAPersonHasLooked() async throws {
        let w = try World()
        try w.add(100, "A")
        w.lastfm.answers.value = [{ _ in try json(["error": 9, "message": "x"], status: 403) }]
        let engine = w.engine()
        #expect(await engine.run().send.stopped == "Last.fm error 9: invalid session")
        #expect(try w.statuses() == ["A": "pending"])
        let next = await engine.run()
        #expect(next.wasStopped && w.lastfm.posts.value.count == 1)
        #expect(await w.engine().run().wasStopped)
        #expect(try await engine.status().problems.first?.kind == .stopped)
        try await engine.clearStop()
        #expect(await engine.run().send.sent == 1)
    }

    @Test func whenItIsUnclearIfLastfmAppRunsNothingIsSent() async throws {
        struct Broken: Error {}
        let w = try World()
        try w.add(100, "A")
        let keys = w.keys, clock = w.clock
        let engine = ScrobbleEngine(settings: w.settings, credentials: { keys.value! }, transport: w.lastfm, library: w.library,
                                    lastfmAppRunning: { throw Broken() }, pythonJobLoaded: { false }, clock: { clock.value })
        let report = await engine.run()
        #expect(report.problems.contains { $0.kind == .sender } && w.lastfm.posts.value.isEmpty)
        #expect(try w.statuses() == ["A": "would_send"])
    }

    /// The Last.fm app in another account on this Mac does not hear the Music of this one.
    @Test func onlyProgramsOfThisUserCount() throws {
        let own = try #require(Bundle.main.executablePath)
        #expect(try LastfmApp.isRunning(own, user: getuid()))
        #expect(try !LastfmApp.isRunning(own, user: getuid() + 1))
        #expect(try !LastfmApp.isRunning(own + "-other", user: getuid()))
    }

    /// Two checks at the same time once found each other, because each had the name it looked for in its own arguments.
    @Test func aProgramThatOnlyMentionsTheAppDoesNotCount() async throws {
        let mark = "/lastest-test-\(UUID().uuidString)/", process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line", mark]
        process.standardInput = Pipe()
        try process.run()
        defer { process.terminate() }
        #expect(try !LastfmApp.isRunning(mark, user: getuid()))
        let found = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<100 { group.addTask { try LastfmApp.isRunning(mark, user: getuid()) } }
            return try await group.reduce(false) { $0 || $1 }
        }
        #expect(!found)
    }

    @Test func macPlaysAreLeftToTheLastfmApp() async throws {
        let w = try World()
        try w.add(100, "Mac"); try w.add(.counts, 1000, "Phone"); try w.add(3000, "Dismissed", .rejected, reason: "dismissed by hand")
        w.appRunning.value = true
        let engine = w.engine()
        #expect(await engine.run().send.sent == 1)
        let recent = try await engine.status().recent
        #expect(recent.first { $0.title == "Mac" }?.outcome == .leftToLastfmApp)
        #expect(recent.first { $0.title == "Phone" }?.outcome == .sent)
        #expect(recent.first { $0.title == "Dismissed" }?.outcome == .skipped)
    }

    // MARK: the Python version next to this one

    /// Two folders have two locks and two ledgers. Only the STOPPED file in the old one keeps Python from sending too.
    @Test func afterAnImportNothingIsSentUntilPythonIsStopped() async throws {
        let w = try World(), old = try World()
        let state = old.url("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data(#"{"sending_enabled": true, "send_from": {"mac": 1, "counts": 1}}"#.utf8).write(to: old.url("config.json"))
        try w.add(100, "A")
        let settings = try OldConfig(contentsOf: old.url("config.json")).apply(to: w.settings)
        let engine = w.engine(settings)
        #expect(await engine.run().send.warning?.hasPrefix("the Python version is not stopped") == true)
        try Data("moved".utf8).write(to: state.appendingPathComponent("STOPPED"))
        var busy = SenderLock(state.appendingPathComponent("send.lock"))
        #expect(busy != nil)
        #expect(await engine.run().send.warning?.hasPrefix("the Python version is still sending") == true)
        #expect(w.lastfm.posts.value.isEmpty)
        busy = nil
        #expect(await engine.run().send.sent == 1)
        // Moved away: it is not known any more whether it is stopped
        try w.add(1000, "B")
        try FileManager.default.removeItem(at: state)
        #expect(await engine.run().send.sent == 0)
    }

    @Test func aCopiedLedgerDoesNotSendWhenTheOldFolderIsForgotten() async throws {
        let w = try World()
        try w.db.execute("CREATE TABLE events(dev TEXT)")  // only the Python version makes this one
        try w.add(100, "A")
        #expect(await w.engine().run().send.warning?.hasPrefix("this ledger comes from the Python version") == true)
        #expect(w.lastfm.posts.value.isEmpty)
    }

    /// A new ledger says nothing about Python. Its launchd job does.
    @Test(arguments: [true, nil] as [Bool?]) func aNewLedgerDoesNotSendWhilePythonRunsOnThisMac(job: Bool?) async throws {
        let w = try World()
        w.pythonJob.value = job
        try w.add(100, "A")
        let engine = w.engine()
        #expect(try await engine.takeoverProblem()?.contains("Python version still runs") == true)
        #expect(await engine.run().send.warning?.contains("Python version still runs") == true)
        #expect(try w.lastfm.posts.value.isEmpty && w.statuses() == ["A": "pending"])
        w.pythonJob.value = false
        #expect(try await engine.takeoverProblem() == nil)
        #expect(await engine.run().send.sent == 1)
    }

    /// After a move the STOPPED file is enough: the job may still be loaded, but does nothing.
    @Test func afterAMoveTheStopFileCountsAndNotTheJob() async throws {
        let w = try World(), old = try World()
        let state = old.url("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data("moved".utf8).write(to: state.appendingPathComponent("STOPPED"))
        w.pythonJob.value = true
        try w.add(100, "A")
        var settings = w.settings
        settings.importedFrom = old.folder
        #expect(await w.engine(settings).run().send.sent == 1)
    }

    @Test func theAnswerOfLaunchd() throws {
        #expect(try PythonJob.isLoaded(exitCode: 0) && !PythonJob.isLoaded(exitCode: 113))
        #expect(throws: PythonJob.CheckFailed.self) { try PythonJob.isLoaded(exitCode: 1) }
    }

    /// In the old folder itself both versions share the ledger and the lock.
    @Test func inPythonsOwnFolderTheSharedLockIsEnough() async throws {
        let parent = try World()
        let w = try World(folder: parent.url("state"))
        try w.db.execute("CREATE TABLE events(dev TEXT)")
        try w.add(100, "A")
        var settings = w.settings
        settings.importedFrom = parent.folder
        #expect(await w.engine(settings).run().send.sent == 1)
    }

    // MARK: a history that proves nothing

    /// The clock ran a day ahead during one fetch and was corrected.
    @Test(arguments: [true, false]) func aFetchDatedInTheFutureDoesNotCount(refresh: Bool) async throws {
        let w = try World()
        try w.add(100, "A"); try w.add(5000, "B")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T + 86400])
        w.lastfm.history.value = [(Int(T) - 90, "A", "Band")]
        var settings = w.settings
        settings.refreshHistoryBeforeSending = refresh
        let engine = w.engine(settings)
        let report = await engine.run()
        #expect(report.send == SendResult(sent: 1, held: 1))
        #expect(try w.statuses() == ["A": "held", "B": "sent"])
        #expect(!report.problems.contains { $0.kind == .secondWriter })
        // It must not pass for a fresh one when the clock gets there either
        w.lastfm.historyFails.value = true
        w.clock.value = T + 86400 + 60
        try w.add(1000, "C")
        #expect(await engine.run().send.sent == 0)
        #expect(w.lastfm.posts.value.count == 1)
    }

    @Test func theHistoryIsTheSignedInUsers() async throws {
        let w = try World()
        try w.db.run("INSERT INTO lf VALUES(?,'Other','Band',0,0,0)", [T - 5000])
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 60])
        w.keys.value?.username = "Somebody"  // the same account
        let engine = w.engine()
        _ = await engine.run()
        #expect(w.lastfm.historyRequests.value == 0)

        // Signed in to another account: what was fetched for the first one is worth nothing
        w.keys.value?.username = "newcomer"
        w.lastfm.history.value = [(Int(T) - 90, "A", "Band")]
        try w.add(100, "A"); try w.add(5000, "Other")
        w.lastfm.historyFails.value = true
        #expect(await engine.run().send.sent == 0)
        w.lastfm.historyFails.value = false
        #expect(await engine.run().send == SendResult(sent: 1, held: 1))
        #expect(try w.statuses() == ["A": "held", "Other": "sent"])
        #expect(Set(w.lastfm.historyUsers.value) == ["newcomer"])
    }

    @Test func signingInToAnotherAccountDuringTheFetchSendsNothing() async throws {
        let w = try World()
        try w.add(100, "A")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 60])
        w.lastfm.duringHistory.value = { [keys = w.keys] in keys.change { $0?.username = "newcomer" } }
        let engine = w.engine()
        #expect(await engine.run().send.warning == "the stored Last.fm history belongs to another account, nothing sent")
        #expect(try w.lastfm.posts.value.isEmpty && w.statuses() == ["A": "pending"])
        #expect(await engine.run().send.sent == 1)
    }

    @Test func withoutTheUsersNameNothingIsSent() async throws {
        for refresh in [true, false] {
            let w = try World()
            try w.add(100, "A")
            try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 60])
            w.keys.value?.username = ""
            var settings = w.settings
            settings.refreshHistoryBeforeSending = refresh
            #expect(await w.engine(settings).run().send.warning != nil)
            #expect(w.lastfm.posts.value.isEmpty)
        }
    }

    // MARK: intended differences from Python

    /// (a) A scrobble that another device made since the hourly fetch is seen, and without a fresh history nothing goes.
    @Test func historyIsFetchedRightBeforeSending() async throws {
        let w = try World()
        try w.add(100, "A"); try w.add(5000, "B")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 600])  // too recent for the hourly fetch
        w.lastfm.history.value = [(Int(T) - 90, "A", "Band")]
        #expect(await w.engine().run().send == SendResult(sent: 1, held: 1))
        #expect(w.lastfm.historyRequests.value == 1)
        #expect(try w.statuses() == ["A": "held", "B": "sent"])
    }

    @Test func pythonsWayWouldHaveSentIt() async throws {
        let w = try World()
        try w.add(100, "A")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 600])
        w.lastfm.history.value = [(Int(T) - 90, "A", "Band")]
        var s = w.settings
        s.refreshHistoryBeforeSending = false
        #expect(await w.engine(s).run().send.sent == 1)
        #expect(w.lastfm.historyRequests.value == 0)
    }

    @Test func withoutAFreshHistoryNothingIsSent() async throws {
        let w = try World()
        try w.add(100, "A")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 600])
        w.lastfm.historyFails.value = true
        let engine = w.engine()
        let report = await engine.run()
        #expect(report.send.warning?.hasPrefix("the Last.fm history could not be refreshed, nothing sent") == true)
        #expect(w.lastfm.posts.value.isEmpty)
        #expect(try w.statuses() == ["A": "pending"])
        w.lastfm.historyFails.value = false
        w.clock.value += 600
        #expect(await engine.run().send.sent == 1)
    }

    @Test func nothingToSendMeansNoExtraRequest() async throws {
        let w = try World()
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 600])
        _ = await w.engine().run()
        #expect(w.lastfm.historyRequests.value == 0)
    }

    /// (b)
    @Test(arguments: [21, nil, 3] as [Int?]) func oldHistoryIsPruned(days: Int?) async throws {
        let w = try World(), day = 86400.0
        for age in [1.0, 14.5, 20.9, 21.1, 400] {
            try w.db.run("INSERT INTO lf VALUES(?,?,'Band',0,0,0)", [T - age * day, "\(age)"])
        }
        var s = w.settings
        s.historyKeepDays = days
        _ = await w.engine(s).run()
        let left = try w.db.rows("SELECT title FROM lf ORDER BY ts DESC") { $0.text(0)! }
        // Asking for 3 days keeps 15: what is still fetched must not come back as a late arrival
        #expect(left == (days == 21 ? ["1.0", "14.5", "20.9"] : days == nil ? ["1.0", "14.5", "20.9", "21.1", "400.0"] : ["1.0", "14.5"]))
    }

    @Test func aFailedFetchPrunesNothing() async throws {
        let w = try World()
        try w.db.run("INSERT INTO lf VALUES(?,'Old','Band',0,0,0)", [T - 40 * 86400])
        w.lastfm.historyFails.value = true
        _ = await w.engine().run()
        #expect(try w.db.rows("SELECT 1 FROM lf", [], { _ in }).count == 1)
    }

    /// (c) A song played on a phone before the start and again after it. Both counts arrive in one sync, and only the last
    /// play has a real time.
    @Test(arguments: [true, false]) func aPlayWithAnEstimatedTimeWaitsForAPerson(hold: Bool) async throws {
        let w = try World(now: T)
        w.library.tracks.value = [lib(1, 5, T - 90_000)]
        let start: JSON = ["at": T - 5000, "event": "start", "last_alive": NSNull(), "boot": NSNull()]
        try w.writeEvents([start], alive: T)
        var settings = w.settings
        settings.sendFrom = [.mac: T, .counts: T]
        settings.holdEstimatedPlays = hold
        let engine = w.engine(settings)
        await engine.run()
        w.library.tracks.value = [lib(1, 7, T + 2000)]
        for later in [3700.0, 4300] {
            w.clock.value = T + later
            try w.setAlive(T + later)
            await engine.run()
        }
        let sent = w.lastfm.posts.value.flatMap { p in (0..<FakeLastfm.count(p.form)).map { p.form["timestamp[\($0)]"]! } }
        #expect(sent == (hold ? [] : ["\(Int(T) + 1599)"]) + ["\(Int(T) + 1800)"])
        #expect(try await engine.status().held.map(\.reason) == (hold ? [Pipeline.estimated] : []))
    }

    // MARK: how much history is fetched

    /// From which moment each history request asked.
    private func starts(_ w: World) -> [Double] { w.lastfm.historyFrom.value.map { $0 - T } }

    @Test func onlyWhatIsNeededIsFetchedBetweenTwoFullFetches() async throws {
        let w = try World(), fortnight = 14 * 86400.0
        let engine = w.engine()
        await engine.run()
        w.clock.value = T + 3600
        await engine.run()  // joins up with the previous fetch
        try w.add(20_000, "Phone")
        w.clock.value = T + 4200
        #expect(await engine.run().send.sent == 1)  // from the oldest play, less its length
        w.clock.value = T + 6 * 3600
        await engine.run()
        #expect(starts(w) == [-fortnight, -3600, 3600 - 20_000 - 200 - 3600, 6 * 3600 - fortnight])
    }

    @Test func aPartialFetchStillFindsTheDoubleOfAnOldPlay() async throws {
        let w = try World(), engine = w.engine()
        await engine.run()
        w.lastfm.history.value = [(Int(T) - 200_000, "A", "Band")]  // arrives late, after the full fetch
        try w.add(200_100, "A")
        w.clock.value = T + 600
        #expect(await engine.run().send == SendResult(held: 1))
        #expect(starts(w).last! > -14 * 86400 && w.lastfm.posts.value.isEmpty)
    }

    /// The fetch that is under way does not go back far enough for a play that is approved meanwhile.
    @Test func anOldPlayApprovedDuringAPartialFetchWaitsForTheNextOne() async throws {
        let w = try World(), engine = w.engine()
        await engine.run()
        try w.add(500_000, "Old", .held); try w.add(100, "New")
        w.lastfm.history.value = [(Int(T) - 500_050, "Old", "Band")]
        let old = try w.id("Old")
        w.lastfm.duringHistory.value = { #expect((try? await engine.approve([old])) == 1) }
        w.clock.value = T + 600
        #expect(await engine.run().send == SendResult(sent: 1))
        #expect(try w.statuses() == ["Old": "pending", "New": "sent"])
        w.lastfm.duringHistory.value = nil
        #expect(await engine.run().send == SendResult(held: 1))
        #expect(w.lastfm.posts.value.count == 1)
    }

    /// Another client scrobbles normally between our fetches. The full fetch later must not call that a second scrobbler.
    @Test func partialFetchesLeaveNoGap() async throws {
        let w = try World(), engine = w.engine()
        await engine.run()
        for hour in 1...7 {
            w.lastfm.history.change { $0.append((Int(T) + hour * 3600 - 3000, "S\(hour)", "Band")) }
            w.clock.value = T + Double(hour) * 3600
            #expect(await !engine.run().problems.contains { $0.kind == .secondWriter })
        }
        #expect(try w.db.rows("SELECT count(*) FROM lf WHERE late=1") { $0.int(0) } == [0])
        #expect(try w.db.rows("SELECT count(*) FROM lf") { $0.int(0) } == [7])
    }

    /// Error 33 refuses the whole request, so nothing was stored.
    @Test func withoutProForTheKeyPlaysStayPending() async throws {
        let w = try World()
        try w.add(100, "A")
        w.lastfm.answers.value = [{ _ in try json(["error": 33, "message": "x"], status: 403) }]
        let engine = w.engine(), result = await engine.run().send
        #expect(result.unknown == 0 && result.stopped?.contains("Pro") == true)
        #expect(try w.statuses() == ["A": "pending"])
        try await engine.clearStop()
        #expect(await engine.run().send.sent == 1)
    }

    // MARK: people

    @Test func dryRunListsWithoutChanging() async throws {
        let w = try World()
        try w.add(100, "Mac"); try w.add(.counts, 1000, "Phone"); try w.add(9000, "Too early"); try w.add(3000, "Held", .held)
        var s = w.settings
        s.sendingEnabled = false
        s.sendFrom = [.mac: T - 5000, .counts: T - 5000]
        let engine = w.engine(s)
        let before = try w.dump()
        #expect(try await engine.whatWouldBePromoted().map(\.title) == ["Mac", "Phone"])
        w.appRunning.value = true
        #expect(try await engine.whatWouldBePromoted().map(\.title) == ["Phone"])
        w.appRunning.value = false
        s.promoteLimit = 1
        try await engine.update(s)
        #expect(try await engine.whatWouldBePromoted().map(\.title) == ["Mac"])
        #expect(try w.dump() == before)
        #expect(w.lastfm.posts.value.isEmpty && w.lastfm.historyRequests.value == 0)
    }

    @Test func approveAndSkip() async throws {
        let w = try World()
        try w.add(1000, "Good", .held, reason: "why"); try w.add(3000, "Bad", .held, reason: "why")
        try w.add(5000, "There", .held, reason: "why")
        try w.db.run("INSERT INTO lf VALUES(?,'There','Band',0,0,0)", [T - 5000])
        let engine = w.engine()
        #expect(try await engine.approve([w.id("Good"), w.id("There")]) == 1)
        #expect(try await engine.skip([w.id("Bad")]) == 1)
        #expect(try await engine.skip([w.id("Bad"), w.id("Good")]) == 0)
        #expect(await engine.run().send.sent == 1)
        #expect(try w.statuses() == ["Good": "sent", "Bad": "rejected", "There": "held"])
    }

    /// "Scrobble all": every guard works per play, also between the plays of one approval.
    @Test func approvingManyAtOnceSendsNoDoubles() async throws {
        let w = try World()
        for i in 0..<60 { try w.add(.counts, Double(10_000 + 300 * i), "S\(i)", .held, reason: "why") }
        try w.add(.counts, 5000, "Twice", .held, reason: "why"); try w.add(.mac, 5010, "Twice", .held, reason: "why")
        try w.add(.counts, 7000, "Known", .held, reason: "why")
        try w.db.run("INSERT INTO lf VALUES(?,'Known','Band',0,0,0)", [T - 7000])
        w.lastfm.history.value = [(Int(T) - 7000, "Known", "Band"), (Int(T) - 10_000, "S0", "Band")]  // S0 is not stored yet
        w.lastfm.remembers.value = true
        let engine = w.engine()
        let ids = try w.db.rows("SELECT rowid FROM scrobbles WHERE status='held'") { $0.int64(0) }
        #expect(ids.count == 63)
        #expect(try await engine.approve(ids) == 61)
        #expect(try await engine.approve(ids) == 0)  // a second click
        #expect(await engine.run().send == SendResult(sent: 60, held: 1))
        #expect(w.lastfm.posts.value.map { FakeLastfm.count($0.form) } == [50, 10])
        #expect(await engine.run().send.sent == 0)
        #expect(w.lastfm.history.value.count == 62)
    }

    /// The engine keeps answering during a request. What is approved meanwhile gets the same checks as everything else.
    @Test func approvalsDuringARunCannotSlipPastTheChecks() async throws {
        let w = try World()
        try w.add(1000, "First")
        try w.add(13 * 86400 + 5, "Expired", .held); try w.add(3000, "Late", .held)
        let engine = w.engine()
        let expired = try w.id("Expired"), late = try w.id("Late")
        w.lastfm.duringHistory.value = {
            #expect((try? await engine.approve([expired])) == 1)
        }
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 10])
        w.lastfm.answers.value = [{ form in
            #expect((try? await engine.approve([late])) == 1)  // while the batch is under way
            #expect(FakeLastfm.count(form) == 1)
            let item: JSON = ["ignoredMessage": ["code": "0", "#text": ""]]
            return try json(["scrobbles": ["scrobble": [item], "@attr": ["accepted": 1, "ignored": 0]]])
        }]
        #expect(await engine.run().send == SendResult(sent: 1, held: 1))
        #expect(try w.statuses() == ["First": "sent", "Expired": "held", "Late": "pending"])
        w.lastfm.duringHistory.value = nil
        #expect(await engine.run().send.sent == 1)
        #expect(w.lastfm.posts.value.count == 2)
    }

    @Test func switchingOffHalfwayStopsAfterTheBatch() async throws {
        let w = try World()
        for i in 0..<120 { try w.add(Double(1000 + 300 * i), "S\(i)") }
        let engine = w.engine()
        var off = w.settings
        off.sendingEnabled = false
        let settings = off
        w.lastfm.answers.value = [{ form in
            try await engine.update(settings)
            let item: JSON = ["ignoredMessage": ["code": "0", "#text": ""]]
            return try json(["scrobbles": ["scrobble": Array(repeating: item, count: 50), "@attr": ["accepted": 50, "ignored": 0]]])
        }]
        #expect(await engine.run().send.sent == 50)
        #expect(w.lastfm.posts.value.count == 1)
        #expect(try w.ledger.counts() == ["sent": 50, "pending": 70])
    }

    @Test func aTimeoutIsNeverSentAgain() async throws {
        let w = try World()
        try w.add(1000, "A")
        w.lastfm.answers.value = [{ _ in throw URLError(.timedOut) }]
        let engine = w.engine()
        #expect(await engine.run().send.unknown == 1)
        for _ in 0..<3 { w.clock.value += 600; _ = await engine.run() }
        #expect(w.lastfm.posts.value.count == 1)
        #expect(try await engine.status().problems.contains { $0.kind == .unknownOutcome })
        // It did arrive: the next hourly history settles it
        w.lastfm.history.value = [(Int(T) - 1000, "A", "Band")]
        w.clock.value += 3600
        #expect(await engine.run().resolved == 1)
        #expect(try w.statuses() == ["A": "sent"])
    }

    // MARK: the run itself

    @Test func workHappensOffTheMainThreadAndStatusStaysAvailable() async throws {
        let w = try World()
        let onMain = Box(false), statusDuringRead = Box<EngineStatus?>(nil)
        let engine = ScrobbleEngine(settings: w.settings, credentials: { [keys = w.keys] in
            if Thread.isMainThread { onMain.value = true }
            return keys.value!
        }, transport: w.lastfm, library: w.library, lastfmAppRunning: {
            if Thread.isMainThread { onMain.value = true }
            return false
        }, pythonJobLoaded: { false }, clock: { [clock = w.clock] in
            if Thread.isMainThread { onMain.value = true }
            return clock.value
        })
        w.library.tracks.value = []
        w.library.during.value = { statusDuringRead.value = try? await engine.status() }
        try w.add(100, "A")
        await MainActor.run { onMain.value = false }
        _ = await Task { @MainActor in await engine.run() }.value
        #expect(!onMain.value)
        #expect(statusDuringRead.value?.isRunning == true)
        #expect(try await engine.status().isRunning == false)
    }

    @Test func aSecondCallJoinsTheRunThatIsBusy() async throws {
        let w = try World()
        w.library.tracks.value = []
        let engine = w.engine()
        async let a = engine.run()
        async let b = engine.run()
        let reports = await [a, b]
        #expect(reports[0] == reports[1])
        #expect(w.lastfm.historyRequests.value == 1)
    }

    @Test func aLibraryFailureDoesNotStopTheRest() async throws {
        let w = try World()
        try w.add(1000, "A")
        w.library.error.value = .timedOut(seconds: 180)
        let report = await w.engine().run()
        #expect(report.send.sent == 1)
        #expect(report.problems.contains { $0.kind == .library && $0.text.contains("did not answer") })
    }

    @Test func twoReadersOfTheLibraryCannotCountARiseTwice() async throws {
        let w = try World()
        let store = LibraryStore(db: w.db)
        w.library.tracks.value = [lib(1, 5, nil)]
        func take(_ at: Double, _ state: LibraryState) async throws {
            guard case (.taken(let diff), let next) = await state.snapshot(now: at, reader: w.library) else { Issue.record("not taken"); return }
            try store.save(diff, at: at, from: state, to: next)
        }
        try await take(T, store.load())
        w.library.tracks.value = [lib(1, 6, T + 100)]
        let both = try store.load()
        try await take(T + 4000, both)
        await #expect(throws: LibraryStore.ChangedMeanwhile.self) { try await take(T + 4001, both) }
        #expect(try w.db.rows("SELECT 1 FROM count_change", [], { _ in }).count == 1)
    }

    /// A skipped Mac play just before the library's date, and another that overlaps it for sure: the second is the one.
    /// Checked against Python; the recorded fixtures do not have this case.
    @Test func theOverlappingMacPlayWinsFromAnEarlierPossibleOne() async throws {
        let w = try World(now: T + 4000)
        for at in [T, T + 3600] { try w.db.run("INSERT INTO lib_snap VALUES(?,1,0,NULL)", [at]) }
        try w.db.run("INSERT INTO snap_done VALUES(?,NULL,0,'begin',0,NULL)", [T])
        try w.db.run("INSERT INTO count_change VALUES(?,?,?,'Song 1','Band','Record',100,'',3,4,?)", [pid(1), T + 3600, T, T + 1165])
        try w.db.run("INSERT INTO lib_change(pid,played,seen_at) VALUES(?,?,?)", [pid(1), T + 1165, T + 3600])
        try w.writeEvents([["at": T - 5000, "event": "start"], track(T + 1000, "Playing", 1, ms: 100_000),
                           track(T + 1060, "Playing", 9, ms: 100_000), track(T + 1070, "Stopped", 9, ms: 100_000),
                           track(T + 1130, "Playing", 1, ms: 100_000), track(T + 1190, "Stopped", 1, ms: 100_000)], alive: T + 4000)
        _ = await w.engine().run()
        #expect(try w.db.rows("SELECT reason FROM scrobbles WHERE source='counts'") { $0.text(0) } == [Pipeline.onMac])
        #expect(try w.db.rows("SELECT start FROM mac_spent") { $0.double(0) } == [T + 1130])
    }

    @Test func secondWriterIsReportedButNotWhileLastfmAppRuns() async throws {
        for running in [false, true] {
            let w = try World()
            try w.add(8000, "Ours", .sent)
            try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 3600])
            w.lastfm.history.value = [(Int(T) - 8000, "Ours", "Band"), (Int(T) - 9000, "Theirs", "Band")]
            w.appRunning.value = running
            let report = await w.engine().run()
            #expect(report.problems.contains { $0.kind == .secondWriter } == !running)
            #expect(w.notices.value.contains { $0.kind == .secondWriter } == !running)
        }
    }

    /// With a play waiting, the fetch right before sending is the one that finds the foreign scrobble.
    @Test func secondWriterIsReportedAlsoWhenThereIsSomethingToSend() async throws {
        let w = try World()
        try w.add(100, "A")
        try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [T - 600])
        w.lastfm.history.value = [(Int(T) - 9000, "Theirs", "Band")]
        let engine = w.engine()
        let report = await engine.run()
        #expect(report.send.sent == 1)
        #expect(report.problems.filter { $0.kind == .secondWriter }.map { $0.text.hasPrefix("1 scrobbles") } == [true])
        #expect(w.notices.value.contains { $0.kind == .secondWriter })
        w.clock.value += 600
        #expect(await !engine.run().problems.contains { $0.kind == .secondWriter })  // said once
    }

    @Test func heldAndSilentProblemsAreAnnouncedOnceADay() async throws {
        let w = try World()
        try w.add(12 * 86400, "Expiring", .held, reason: "why"); try w.add(12 * 86400 + 900, "Double", .held, reason: Reason.onLastfm)
        try w.writeEvents([["at": T - 200_000, "event": "start"]], alive: T - 190_000)
        let engine = w.engine()
        let report = await engine.run()
        #expect(report.problems.contains(Problem(.heldPlays, "1 held play(s) expire within 2 days")))
        #expect(report.problems.contains(Problem(.listener, "Mac listener silent for 52 h")))
        w.clock.value += 600
        _ = await engine.run()
        #expect(w.notices.value.map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.heldPlays, .listener])
        w.clock.value += 86400
        try w.setAlive(w.clock.value)
        _ = await engine.run()
        #expect(w.notices.value.filter { $0.kind == .listener }.count == 1)
    }

    // MARK: status

    @Test func statusForTheMenuBar() async throws {
        let w = try World()
        try w.add(4000, "Sent", .sent); try w.db.run("UPDATE scrobbles SET sent_at=?", [T])
        try w.add(3990, "Sent.", .held, reason: Reason.onLastfm)  // the same listen, shown once
        try w.add(9000, "Look", .held, reason: "new track with an existing count")
        try w.add(14 * 86400, "Lapsed", .held, reason: "why")
        try w.add(20_000, "Skipped", .rejected); try w.add(30_000, "Unknown", .unknown)
        try w.db.run("INSERT INTO lib_snap VALUES(?,1,0,NULL)", [T - 500])
        try w.db.run("INSERT INTO lib_snap VALUES(?,0,0,'broken')", [T - 100])
        try w.writeEvents([["at": T - 5000, "event": "start"], track(T - 60, "Playing", 3)], alive: T - 10)
        let engine = w.engine()
        var s = try await engine.status()
        #expect(s.nowPlaying == NowPlaying(title: "Song 3", artist: "Band", listened: 60, duration: 200, verdict: .willScrobble,
                                            album: "Record", pid: pid(3)))
        #expect(s.sentToday == 1 && s.lastLibraryCheck == T - 500 && s.lastRun == nil)
        #expect(s.held.map(\.title) == ["Look"])
        #expect(s.recent.map(\.title) == ["Sent", "Look", "Skipped", "Unknown", "Lapsed"])
        #expect(s.recent.map(\.outcome) == [.sent, .review, .skipped, .unknown, .review])
        #expect(s.problems.map(\.kind) == [.unknownOutcome])
        w.clock.value = T + 50
        #expect(try await engine.status().nowPlaying?.verdict == .counted)
        w.clock.value = T + 300  // far past the end: a notification was missed
        try w.setAlive(T + 300)
        #expect(try await engine.status().nowPlaying == nil)
        w.clock.value = T + 2000
        s = try await engine.status()
        #expect(s.problems.map(\.kind) == [.listener, .unknownOutcome])
    }

    @Test func nowPlayingReadsOnlyTheEndOfALongFile() async throws {
        let w = try World()
        var events: [JSON] = [["at": T - 90_000, "event": "start"]]
        for i in 0..<1500 { events.append(track(T - 80_000 + Double(i) * 50, i % 2 == 0 ? "Playing" : "Stopped", 1)) }
        events.append(track(T - 20, "Playing", 2))
        try w.writeEvents(events, alive: T)
        #expect(try await w.engine().status().nowPlaying?.title == "Song 2")
    }

    // MARK: files and settings

    @Test func oldConfig() throws {
        func read(_ text: String) throws -> OldConfig { try OldConfig(data: Data(text.utf8)) }
        let base = EngineSettings(dataFolder: URL(fileURLWithPath: "/nowhere"))
        let good = try read(#"{"sending_enabled": true, "send_from": {"mac": 1000, "counts": 900.5}, "lastfm_app_check": false, "devices": {"x": 1}}"#)
        #expect(good.refusals.isEmpty && !good.lastfmAppCheck)
        #expect(good.apply(to: base).sendingEnabled)
        #expect(good.apply(to: base).sendFrom == [.mac: 1000, .counts: 900.5])
        #expect(!good.apply(to: base).allowSendingFromDebugBuild)

        for bad in [#"{"sending_enabled": true}"#, #"{"sending_enabled": true, "send_from": {"mac": 1000}}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": 0, "counts": 1000}}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": true, "counts": 1000}}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": "1000", "counts": 1000}}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": -5, "counts": 1000}}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": 9, "counts": 9}, "promote_limit": 1.5}"#,
                    #"{"sending_enabled": true, "send_from": {"mac": 9, "counts": 9}, "promote_limit": true}"#] {
            let old = try read(bad)
            #expect(!old.refusals.isEmpty && !old.apply(to: base).sendingEnabled, "\(bad)")
        }
        for off in ["false", "1", "\"true\"", "null"] {
            let old = try read(#"{"sending_enabled": \#(off), "send_from": {"mac": 9, "counts": 9}, "promote_limit": 1}"#)
            #expect(old.refusals.isEmpty && !old.apply(to: base).sendingEnabled && old.apply(to: base).promoteLimit == 1)
        }
        #expect(throws: OldConfig.Failure.self) { try read("not json") }
    }

    @Test func anotherFolderNeedsAnotherEngine() async throws {
        let w = try World()
        await #expect(throws: ScrobbleEngine.Failure.self) {
            try await w.engine().update(EngineSettings(dataFolder: URL(fileURLWithPath: "/nowhere")))
        }
    }

    @Test func missingEventFileIsNotAFailure() async throws {
        let w = try World()
        let report = await w.engine().run()
        #expect(!report.problems.contains { $0.kind == .failure })
        // One that cannot be read is
        try FileManager.default.createDirectory(at: w.url("mac-events.jsonl"), withIntermediateDirectories: true)
        #expect(await w.engine().run().problems.contains { $0.kind == .failure })
    }

    @Test func keysStayOutOfTheLedgerAndTheReport() async throws {
        let w = try World()
        try w.add(1000, "A")
        w.lastfm.answers.value = [{ form in
            throw NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: form["sk"]!])
        }]
        let report = await w.engine().run()
        let text = "\(report)" + (try w.dump()).joined()
        for secret in ["fake-api-key", "fake-secret", "fake-session"] { #expect(!text.contains(secret)) }
        #expect(report.send.unknown == 1)
    }
}
