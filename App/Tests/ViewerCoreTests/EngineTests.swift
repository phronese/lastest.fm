import Foundation
import SQLite3
import Testing
@testable import ViewerCore

/// A made-up data folder in the shape the Python scrobbler leaves behind.
private final class Fixture {
    let folder: URL
    let now: Double

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-tests-\(UUID().uuidString)")
        // Noon, so that "today" and "yesterday" do not depend on when the tests run.
        now = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 12 * 3600
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try sql("""
        CREATE TABLE scrobbles(source TEXT, ts INTEGER, title TEXT, artist TEXT, album TEXT, dur INTEGER, pid TEXT,
          exact INTEGER, status TEXT, reason TEXT, first_seen REAL, sent_at REAL, PRIMARY KEY(source, ts, title, artist));
        CREATE TABLE lib_snap(at REAL PRIMARY KEY, tracks INTEGER, changed INTEGER, error TEXT);
        """)
        try healthy()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var state: URL { folder.appendingPathComponent("state") }
    var engine: PythonLedgerEngine { PythonLedgerEngine(folder: folder) { _, _ in throw EngineError.command("not in tests") } }
    func status() throws -> Status { try engine.status(now: now) }

    func sql(_ text: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(state.appendingPathComponent("lastest.db").path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
    }

    func play(_ title: String, ago: Double, _ status: String, reason: String? = nil, source: String = "counts",
              exact: Bool = true, sentAgo: Double? = nil) throws {
        try sql("INSERT INTO scrobbles VALUES('\(source)',\(Int(now - ago)),'\(title)','Band','Album',200,NULL,"
                + "\(exact ? 1 : 0),'\(status)',\(reason.map { "'\($0)'" } ?? "NULL"),\(now - ago),"
                + "\(sentAgo.map { String(now - $0) } ?? "NULL"))")
    }

    func log(ago: Double, _ rest: String = "events+0 plays+0") throws {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = format.string(from: Date(timeIntervalSince1970: now - ago)) + " " + rest + "\n"
        try Data(line.utf8).write(to: state.appendingPathComponent("shadow.log"))
    }

    func alive(ago: Double) throws {
        let url = state.appendingPathComponent("listener.alive")
        try Data().write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: now - ago)], ofItemAtPath: url.path)
    }

    func healthy() throws {
        try log(ago: 300)
        try alive(ago: 20)
    }
}

@Suite struct EngineTests {
    @Test func scrobbleAllIsOfferedWhereItCanWork() {
        func play(_ id: Int64, exact: Bool = true) -> HeldPlay {
            HeldPlay(id: id, source: "counts", ts: 1000, exact: exact, title: "T", artist: "A", reason: "")
        }
        let two = [play(1), play(2, exact: false)]
        #expect(HeldReason.allCases.filter { !HeldGroup(reason: $0, plays: two).canScrobbleAll } == [.onLastfm, .tooOld, .wrongTime, .incomplete])
        #expect(!HeldGroup(reason: .notWatched, plays: [play(1)]).canScrobbleAll)
        #expect(!scrobbleAllWarning([play(1)]).contains("estimate"))
        #expect(scrobbleAllWarning(two).contains("1 play is an estimate"))
        #expect(scrobbleAllWarning(two + [play(3, exact: false)]).contains("2 plays are estimates"))
    }

    @Test func countsAndToday() throws {
        let f = try Fixture()
        try f.play("Morning", ago: 3 * 3600, "sent", sentAgo: 3600)
        try f.play("Late last night", ago: 13 * 3600, "sent", sentAgo: 3600)      // played yesterday, sent today
        try f.play("Yesterday", ago: 30 * 3600, "sent", sentAgo: 20 * 3600)
        try f.play("Refused", ago: 2 * 3600, "rejected", sentAgo: 3600)           // posted, but not a scrobble
        try f.play("Soon", ago: 600, "pending")
        try f.sql("INSERT INTO lib_snap VALUES(\(f.now - 900),10,0,NULL); INSERT INTO lib_snap VALUES(\(f.now - 60),0,0,'failed')")
        try f.play("Last week", ago: 9 * 86400, "sent", sentAgo: 8 * 86400)
        // Yesterday belongs to this week, except on the first day of it.
        let firstDay = Calendar.current.component(.weekday, from: Date(timeIntervalSince1970: f.now)) == Calendar.current.firstWeekday
        let expectedThisWeek = firstDay ? 2 : 3
        let s = try f.status()
        #expect(s.counts == ["sent": 4, "rejected": 1, "pending": 1])
        #expect(s.sentToday == 2)
        #expect(s.sentThisWeek == expectedThisWeek)
        #expect(s.lastSnapshot == f.now - 900)
        #expect(s.problems.isEmpty)
        #expect(s.icon == .normal)
        #expect(Words.headline(s) == "All good. 2 scrobbles today.")
    }

    @Test func heldPlaysAreTheOnesTheCommandLists() throws {
        let f = try Fixture()
        try f.play("Newer", ago: 86400, "held", reason: "new track with an existing count", exact: false)
        try f.play("Older", ago: 5 * 86400, "held", reason: "listener was not running, cannot subtract Mac plays")
        try f.play("There", ago: 2 * 86400, "held", reason: "already on Last.fm")
        try f.play("Lapsed", ago: 13 * 86400 + 60, "held", reason: "too old for Last.fm")
        let s = try f.status()
        #expect(s.held.map(\.title) == ["Older", "There", "Newer"])
        #expect(s.held.map(\.id) == [2, 3, 1])
        #expect(s.toReview.map(\.title) == ["Older", "Newer"])
        #expect(s.held.map(\.exact) == [true, true, false])
        #expect(s.icon == .review)
        #expect(s.held.map { $0.daysLeft(now: f.now) } == [8, 11, 12])
    }

    @Test func onlyDoublesMeansNothingToReview() throws {
        let f = try Fixture()
        try f.play("There", ago: 7200, "held", reason: "already on Last.fm")
        #expect(try f.status().icon == .normal)
    }

    @Test func recentPlays() throws {
        let f = try Fixture()
        for i in 0..<10 { try f.play("Song \(i)", ago: Double(i + 1) * 1000, "sent", source: i % 2 == 0 ? "mac" : "counts", sentAgo: 10) }
        try f.play("Song 0", ago: 990, "held", reason: "already on Last.fm")  // the same listen as the newest
        try f.play("Elsewhere", ago: 500, "held", reason: "already on Last.fm")
        try f.play("Dismissed", ago: 400, "rejected", reason: "dismissed by hand")
        try f.play("Odd", ago: 300, "held", reason: "count rose without a new play date")
        try f.play("Next", ago: 200, "would_send", source: "mac")
        let recent = try f.status().recent
        #expect(recent.map(\.title) == ["Next", "Odd", "Dismissed", "Elsewhere", "Song 0", "Song 1", "Song 2", "Song 3"])
        #expect(recent.map(\.outcome) == [.waiting, .review, .skipped, .onLastfm, .sent, .sent, .sent, .sent])
        #expect(recent[4].source == "mac")
        #expect(recent[4].album == "Album" && recent[4].pid == nil)
    }

    @Test func problems() throws {
        let f = try Fixture()
        try f.alive(ago: 700)
        #expect(try f.status().problems.map(\.kind) == [.listenerSilent])
        try f.log(ago: 1900)
        try f.play("Lost", ago: 600, "unknown", sentAgo: 500)
        #expect(try f.status().problems.map(\.kind) == [.runLate, .listenerSilent, .unknownOutcome])
        try Data("2026-01-01 10:00:00 Last.fm error 9: invalid session\n".utf8).write(to: f.state.appendingPathComponent("STOPPED"))
        let s = try f.status()
        #expect(s.problems.map(\.kind) == [.stopped, .listenerSilent, .unknownOutcome])
        #expect(s.problems[0].text.contains("sign-in"))
        #expect(s.icon == .needsAction)
        #expect(Words.headline(s) == "Needs attention. No scrobbles today.")
    }

    @Test func warningsAboutSendingAreShown() throws {
        let f = try Fixture()
        try f.log(ago: 60, "events+0 WARN: iPhone silent for 30 h; sender: could not load the Last.fm keys (KeyError), nothing sent")
        #expect(try f.status().problems.map(\.kind) == [.sender])
        try f.log(ago: 60, "events+0 WARN: 2 new held play(s), see run.py --held")
        #expect(try f.status().problems.isEmpty)
    }

    @Test func nowPlayingComesFromTheEndOfALongFile() throws {
        let f = try Fixture()
        var text = String(repeating: "{\"at\":1,\"event\":\"wake\"}\n", count: 5000)
        text += "{\"at\":\(f.now - 30),\"state\":\"Playing\",\"name\":\"Now\",\"artist\":\"Band\",\"album\":null,\"total_ms\":180000,\"pid\":null}\n"
        try Data(text.utf8).write(to: f.state.appendingPathComponent("mac-events.jsonl"))
        let playing = try #require(try f.status().nowPlaying)
        #expect(playing.title == "Now")
        #expect(playing.verdict == .willScrobble)
        #expect(abs(playing.listened - 30) < 0.01)
    }

    @Test func missingLedgerAndDatabaseStaysUntouched() throws {
        #expect(throws: EngineError.noLedger) {
            try PythonLedgerEngine(folder: URL(fileURLWithPath: "/nonexistent")).status()
        }
        let f = try Fixture()
        let db = f.state.appendingPathComponent("lastest.db")
        let before = try Data(contentsOf: db), files = try FileManager.default.contentsOfDirectory(atPath: f.state.path).sorted()
        _ = try f.status()
        #expect(try Data(contentsOf: db) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.state.path).sorted() == files)
        #expect(throws: EngineError.self) { try Ledger(path: db.path).rows("DELETE FROM scrobbles") { _ in 0 } }
    }

    @Test func aWriterIsNotBlockedAfterwards() throws {
        let f = try Fixture()
        _ = try f.status()
        try f.sql("BEGIN EXCLUSIVE; COMMIT;")  // fails at once when a reader is still there
        // And while somebody writes, the reader gives up with "busy" instead of waiting forever.
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let path = f.state.appendingPathComponent("lastest.db").path
        sqlite3_open(path, &db)
        sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil)
        #expect(throws: EngineError.busy) { try Ledger(path: path, busyMilliseconds: 50).hasTable("scrobbles") }
    }

    @Test func commands() throws {
        final class Calls: @unchecked Sendable { var list: [[String]] = [] }
        let calls = Calls()
        let engine = PythonLedgerEngine(folder: URL(fileURLWithPath: "/data")) { program, arguments in
            calls.list.append([program] + arguments)
            return (0, "approved: 1 of 2 (a play that is on Last.fm or approved already stays held)\n")
        }
        #expect(try engine.approve([3, 12]) == 1)
        _ = try engine.skip([4])
        #expect(try engine.approve([]) == 0)
        try engine.checkNow()
        #expect(calls.list == [
            ["/usr/bin/python3", "/data/run.py", "--approve", "3", "12"],
            ["/usr/bin/python3", "/data/run.py", "--dismiss", "4"],
            ["/bin/launchctl", "kickstart", "gui/\(getuid())/fm.lastest.scrobbler.shadow"],
        ])
        let broken = PythonLedgerEngine(folder: URL(fileURLWithPath: "/data")) { _, _ in (1, "Traceback") }
        #expect(throws: EngineError.self) { try broken.approve([1]) }
        #expect(throws: EngineError.self) { try broken.checkNow() }
    }

    #if DEBUG
    /// Without a runner of its own the engine would reach the real scrobbler. A debug build must not.
    @Test func aDebugBuildRunsNoCommands() throws {
        // First with something harmless: if this one runs, the test stops before it gets to the real commands.
        try #require(throws: EngineError.debugBuild) { try PythonLedgerEngine.launch("/usr/bin/true", []) }
        let engine = PythonLedgerEngine(folder: URL(fileURLWithPath: "/nonexistent"))
        #expect(throws: EngineError.debugBuild) { try engine.approve([1]) }
        #expect(throws: EngineError.debugBuild) { try engine.skip([1]) }
        #expect(throws: EngineError.debugBuild) { try engine.checkNow() }
        #expect(EngineError.debugBuild.localizedDescription == "This is not available in a debug build.")
    }
    #endif
}

@Suite struct ReviewTests {
    /// The texts are the ones in shadow.py, counts.py, send.py and macplays.py.
    @Test(arguments: [
        ("already on Last.fm", HeldReason.onLastfm),
        ("already on Last.fm; 160 plays from one library snapshot, more than 150: probably a library or iCloud merge", .onLastfm),
        ("already in the ledger", .alreadyCounted),
        ("160 plays from one library snapshot, more than 150: probably a library or iCloud merge", .manyAtOnce),
        ("60 tracks with an old play date in one library snapshot, more than 50: probably a merge", .manyAtOnce),
        ("6 plays of one track in one snapshot", .manyOfOne),
        ("listener was not running, cannot subtract Mac plays", .notWatched),
        ("the Mac log does not cover this period, cannot subtract Mac plays", .notWatched),
        ("Mac plays taken from the log, not from the listener", .notWatched),
        ("same track was playing on the Mac at the same time", .alsoOnMac),
        ("may be a Mac play of this track whose end was not seen", .alsoOnMac),
        ("a Mac play with another title ended at the same moment", .otherVersion),
        ("passes only through an interval that ran far past the end of the track", .missedEnd),
        ("new track with an existing count", .newInLibrary),
        ("count rose without a new play date", .noNewDate),
        ("same song counted twice at the same moment", .twiceAtOnce),
        ("too old for Last.fm", .tooOld), ("older than 13 days", .tooOld),
        ("timestamp is in the future", .wrongTime),
        ("no time, title or artist", .incomplete),
        ("something new", .other),
    ]) func reasons(text: String, expected: HeldReason) {
        #expect(HeldReason(text) == expected)
    }

    @Test func grouping() {
        func play(_ id: Int64, _ ts: Double, _ reason: String) -> HeldPlay {
            HeldPlay(id: id, source: "counts", ts: ts, exact: true, title: "Song \(id)", artist: "Band", reason: reason)
        }
        let groups = groupHeld([
            play(1, 10, "already on Last.fm"),
            play(2, 20, "listener was not running, cannot subtract Mac plays"),
            play(3, 30, "Mac plays taken from the log, not from the listener"),
            play(4, 40, "new track with an existing count"),
        ])
        #expect(groups.map(\.reason) == [.notWatched, .newInLibrary, .onLastfm])
        #expect(groups[0].plays.map(\.id) == [3, 2])
        #expect(groupHeld([]).isEmpty)
    }

    @Test func words() throws {
        let locale = Locale(identifier: "en_GB")
        let noon = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 12 * 3600
        #expect(Words.time(noon - 3600, now: noon, locale: locale) == "11:00")
        #expect(Words.time(noon - 3600, now: noon, exact: false, locale: locale) == "about 11:00")
        #expect(Words.time(noon - 20 * 3600, now: noon, locale: locale).hasPrefix("yesterday "))
        #expect(Words.review(1) == "1 scrobble to review")
        #expect(Words.review(3) == "3 scrobbles to review")
        #expect(Words.relative(noon - 20, now: noon) == "just now")
        #expect(Words.relative(noon - 60, now: noon) == "1 minute ago")
        #expect(Words.relative(noon - 200, now: noon) == "3 minutes ago")
        #expect(Words.relative(noon - 7300, now: noon, exact: false) == "about 2 hours ago")
        #expect(Words.relative(noon - 14.5 * 3600, now: noon, locale: locale) == "yesterday 21:30")
        #expect(Words.relative(noon - 12.5 * 3600, now: noon - 11.5 * 3600, locale: locale) == "1 hour ago")
        #expect(Words.note(.sent) == nil)
        #expect(Words.note(.waiting) == "Waiting")
        #expect(Words.phoneCheckShort(Status(generatedAt: noon)) == "Not yet")
        #expect(Words.phoneCheckShort(Status(generatedAt: noon, lastSnapshot: noon - 20 * 3600)) == "Yesterday")
        #expect(Words.daysLeft(0) == "Lapses today")
        #expect(Words.phoneCheck(Status(generatedAt: noon, lastSnapshot: noon - 60), locale: locale) == "iPhone and iPad checked at 11:59.")
    }

    @Test func links() {
        #expect(LastfmLink.track(title: "What? Yes/No", artist: "Søn & Co")?.absoluteString
            == "https://www.last.fm/music/S%C3%B8n+%26+Co/_/What%3F+Yes%2FNo")
        #expect(LastfmLink.track(title: "1+1", artist: "Band")?.absoluteString == "https://www.last.fm/music/Band/_/1%252B1")
        #expect(LastfmLink.track(title: "", artist: "Band") == nil)
        #expect(LastfmLink.artist("Tin Orchard")?.absoluteString == "https://www.last.fm/music/Tin+Orchard")
        #expect(LastfmLink.artist("") == nil)
        #expect(LastfmLink.profile("  ") == nil)
        #expect(LastfmLink.profile("someone")?.absoluteString == "https://www.last.fm/user/someone")
    }
}
