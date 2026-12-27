import XCTest
@testable import LastestPlays

/// Uses its own notification name and a temporary folder. Never the real Music notification: a recorder that is
/// running on this Mac would write the test tracks down as real plays.
@MainActor
final class EventRecorderTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var channel = ""
    private var events: URL { folder.appendingPathComponent("state/mac-events.jsonl") }
    private var alive: URL { folder.appendingPathComponent("state/listener.alive") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-" + UUID().uuidString)
        channel = "lastest.test." + UUID().uuidString
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func recorder(heartbeat: TimeInterval = 30) -> EventRecorder {
        EventRecorder(events: events, alive: alive, heartbeat: heartbeat, notificationName: channel)
    }

    private func post(_ info: [String: Any]?) {
        DistributedNotificationCenter.default().postNotificationName(.init(channel), object: nil, userInfo: info,
                                                                     deliverImmediately: false)
    }

    private func lines() -> [String] {
        ((try? String(contentsOf: events, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Blocks the main thread while waiting, so these tests also prove that recording does not need it.
    private func waitForLines(_ count: Int) -> [String] {
        let deadline = Date().addingTimeInterval(5)
        while lines().count < count, Date() < deadline { usleep(10_000) }
        return lines()
    }

    func testLineFormat() throws {
        func text(_ data: Data?) -> String { String(decoding: data ?? Data(), as: UTF8.self) }
        XCTAssertEqual(text(EventLog.track(at: 1.5, ["Player State": "Playing", "Name": "A/B é", "Artist": "Band",
                                                     "Total Time": 200_000, "PersistentID": Int64(-2)])),
                       #"{"album":null,"artist":"Band","at":1.5,"name":"A/B é","pid":"FFFFFFFFFFFFFFFE","state":"Playing","total_ms":200000}"#)
        XCTAssertEqual(text(EventLog.track(at: 1.5, ["Name": 5, "Total Time": "x"])),
                       #"{"album":null,"artist":null,"at":1.5,"name":null,"pid":null,"state":null,"total_ms":null}"#)
        XCTAssertEqual(text(EventLog.start(at: 2.5, lastAlive: nil, boot: 1.25)),
                       #"{"at":2.5,"boot":1.25,"event":"start","last_alive":null}"#)
        XCTAssertEqual(text(EventLog.system(at: 2.5, "sleep")), #"{"at":2.5,"event":"sleep"}"#)
    }

    func testRecordsWithTheRightTimeWhileTheMainThreadIsBusy() throws {
        let r = recorder()
        try r.start()
        defer { r.stop() }
        var posted: [Double] = []
        for i in 0..<3 {
            posted.append(Date().timeIntervalSince1970)
            post(["Player State": "Playing", "Name": "Track \(i)", "Total Time": 200_000, "PersistentID": i + 1])
            usleep(200_000)
        }
        let got = MusicEvent.parse(Data(waitForLines(4).joined(separator: "\n").utf8))
        XCTAssertEqual(got.map(\.kind), ["start", nil, nil, nil])
        XCTAssertEqual(got.dropFirst().map(\.name), ["Track 0", "Track 1", "Track 2"])
        for (event, at) in zip(got.dropFirst(), posted) { XCTAssertEqual(event.at, at, accuracy: 0.15) }
    }

    /// AppKit does this whenever the app stops being active.
    func testStillRecordsWhenTheDefaultCenterIsSuspended() throws {
        let center = DistributedNotificationCenter.default()
        center.suspended = true
        defer { center.suspended = false }
        let r = recorder()
        try r.start()
        defer { r.stop() }
        post(["Player State": "Paused", "Name": "A"])
        XCTAssertEqual(waitForLines(2).count, 2)
    }

    func testSleepAndWakeAreOnDiskWhenTheCallReturns() throws {
        let r = recorder()
        try r.start()
        defer { r.stop() }
        // Posted inside this process only: the Mac does not sleep.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(MusicEvent.parse(try Data(contentsOf: events)).map(\.kind), ["start", "sleep"])
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(MusicEvent.parse(try Data(contentsOf: events)).map(\.kind), ["start", "sleep", "wake"])
    }

    /// A disk that takes a second for a write must not shift the time of a track that starts meanwhile.
    func testASlowDiskDuringWakeOrStartDoesNotDelayTheStampOfATrack() throws {
        for duringStart in [true, false] {
            let r = recorder()
            if !duringStart { try r.start() }
            let posted = expectation(description: "posted"), channel = self.channel
            nonisolated(unsafe) var at = 0.0
            r.writes.async { usleep(1_000_000) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                at = Date().timeIntervalSince1970
                DistributedNotificationCenter.default().postNotificationName(.init(channel), object: nil,
                    userInfo: ["Player State": "Playing", "Name": "A"], deliverImmediately: false)
                posted.fulfill()
            }
            if duringStart { try r.start() } else { r.system("wake") }
            wait(for: [posted], timeout: 5)
            let got = MusicEvent.parse(Data(waitForLines(duringStart ? 2 : 3).joined(separator: "\n").utf8))
            XCTAssertEqual(got.map(\.kind), duringStart ? ["start", nil] : ["start", "wake", nil])
            XCTAssertEqual(try XCTUnwrap(got.last).at, at, accuracy: 0.15)
            r.stop()
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// The main thread was busy when the Mac went to sleep, so "sleep" arrives after waking.
    func testALateSleepGetsTheTimeOfTheRealSleep() throws {
        for trackComesFirst in [false, true] {
            let r = recorder()
            let slept = KernelTime()
            r.lastSleep = { slept.value }
            try r.start()
            slept.value = 2000
            if trackComesFirst {
                post(["Player State": "Paused", "Name": "A"])
                XCTAssertEqual(waitForLines(3).count, 3)
            }
            r.system("sleep"); r.system("wake")
            let late = MusicEvent.parse(try Data(contentsOf: events))
            XCTAssertEqual(late.map(\.kind), ["start", "sleep"] + (trackComesFirst ? [nil] : []) + ["wake"])
            XCTAssertEqual(late[1].at, 2000)

            // The next one is on time. During it the Mac wakes and sleeps by itself, and a track event precedes "wake".
            let before = Date().timeIntervalSince1970
            r.system("sleep")
            slept.value = 3000
            post(["Player State": "Paused", "Name": "A"])
            _ = waitForLines(late.count + 2)
            r.system("wake"); r.system("sleep")
            let next = MusicEvent.parse(try Data(contentsOf: events)).dropFirst(late.count)
            XCTAssertEqual(next.map(\.kind), ["sleep", nil, "wake", "sleep"])
            for e in next { XCTAssertGreaterThanOrEqual(e.at, before) }
            r.stop()
            try FileManager.default.removeItem(at: folder)
        }
    }

    func testStartReportsTheLastHeartbeat() throws {
        let first = recorder()
        try first.start()
        first.stop()
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: alive.path)
        let second = recorder()
        try second.start()
        second.stop()
        let got = MusicEvent.parse(try Data(contentsOf: events))
        XCTAssertEqual(got.map(\.lastAlive), [nil, 1_700_000_000])
        XCTAssertNotNil(got[1].boot)
    }

    func testHeartbeat() throws {
        let r = recorder(heartbeat: 0.1)
        try r.start()
        defer { r.stop() }
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: alive.path)
        usleep(500_000)
        let info = try FileManager.default.attributesOfItem(atPath: alive.path)
        XCTAssertGreaterThan(try XCTUnwrap(info[.modificationDate] as? Date), old)
    }

    func testSecondRecorderOnTheSameFilesIsRefused() throws {
        let first = recorder(), second = recorder()
        try first.start()
        XCTAssertThrowsError(try second.start()) { XCTAssertEqual($0 as? EventRecorder.Failure, .alreadyRunning) }
        XCTAssertEqual(lines().count, 1)
        first.stop()
        XCTAssertNoThrow(try second.start())
        second.stop()
    }

    func testNewLineAfterABrokenOneAndAfterTheFolderIsRemoved() throws {
        try FileManager.default.createDirectory(at: events.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"at":1,"na"#.utf8).write(to: events)
        let r = recorder()
        try r.start()
        defer { r.stop() }
        XCTAssertEqual(MusicEvent.parse(try Data(contentsOf: events)).map(\.kind), ["damaged", "start"])
        try FileManager.default.removeItem(at: events.deletingLastPathComponent())
        r.system("wake")
        XCTAssertEqual(MusicEvent.parse(try Data(contentsOf: events)).map(\.kind), ["wake"])
    }

    func testNothingIsRecordedAfterStop() throws {
        let r = recorder()
        try r.start()
        r.stop()
        post(["Player State": "Playing", "Name": "A"])
        usleep(300_000)
        XCTAssertEqual(lines().count, 1)
    }
}

/// Stands in for the kernel's time of the last sleep.
private final class KernelTime: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 1000.0
    var value: Double {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
