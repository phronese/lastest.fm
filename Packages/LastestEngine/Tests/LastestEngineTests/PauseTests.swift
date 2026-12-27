import Foundation
import LastestCounts
import Testing
@testable import LastestEngine

private let T = World.start

private func pid(_ n: Int) -> String { String(format: "%016X", n) }
private func track(_ at: Double, _ state: String, _ n: Int) -> JSON {
    ["at": at, "state": state, "name": "Song \(n)", "artist": "Band", "album": "Record", "total_ms": 200_000, "pid": pid(n)]
}
private func lib(_ n: Int, _ count: Int, _ played: Double) -> LibraryTrack {
    LibraryTrack(pid: pid(n), name: "Song \(n)", artist: "Band", album: "Record", dur: 200, count: count, played: played, cloud: "matched")
}

struct PauseTests {
    /// Songs 1 to 3 play on the Mac before, across and after the start of a pause, song 4 on a phone during it. All
    /// four counts rise.
    @Test func macPlaysInAPauseAreNeverSentAndDoNotComeBackAsPhonePlays() async throws {
        let w = try World(now: T)
        w.lastfm.remembers.value = true
        w.library.tracks.value = (1...4).map { lib($0, 5, T - 90_000) }
        let start: JSON = ["at": T - 5000, "event": "start", "last_alive": NSNull(), "boot": NSNull()]
        try w.writeEvents([start], alive: T)
        var settings = w.settings
        settings.sendFrom = [.mac: T, .counts: T]
        let engine = w.engine(settings)
        _ = await engine.run()

        settings.macPauses = [PausePeriod(from: T + 600)]
        try await engine.update(settings)
        w.clock.value = T + 3700
        w.library.tracks.value = [lib(1, 6, T + 300), lib(2, 6, T + 700), lib(3, 6, T + 1200), lib(4, 6, T + 2000)]
        try w.writeEvents([start, track(T + 100, "Playing", 1), track(T + 300, "Stopped", 1), track(T + 500, "Playing", 2),
                           track(T + 700, "Stopped", 2), track(T + 1000, "Playing", 3), track(T + 1200, "Stopped", 3)], alive: T + 3700)
        _ = await engine.run()

        // The pause ends. That changes nothing for what was played in it.
        settings.macPauses = [PausePeriod(from: T + 600, to: T + 4000)]
        try await engine.update(settings)
        for later in [4300.0, 8000, 8600] {
            w.clock.value = T + later
            try w.setAlive(T + later)
            _ = await engine.run()
        }
        #expect(try w.statuses() == ["Song 1": "sent", "Song 2": "rejected", "Song 3": "rejected", "Song 4": "sent"])
        #expect(try w.db.rows("SELECT count(*) FROM scrobbles") { $0.int(0) } == [4])
        #expect(Set(w.lastfm.posts.value.map { $0.form["track[0]"] }) == ["Song 1", "Song 4"])
        #expect(try await engine.status().sentThisWeek == 2)
    }

    @Test func aDismissedUnknownPlayStillBlocksItsDouble() async throws {
        let w = try World()
        try w.add(1000, "A", .unknown); try w.add(980, "A", .held, reason: "new track with an existing count")
        let engine = w.engine()
        #expect(try await engine.status().problems.contains { $0.kind == .unknownOutcome })
        try await engine.dismissUnknown()
        #expect(try await !engine.status().problems.contains { $0.kind == .unknownOutcome })
        #expect(try await engine.approve([w.id("A") + 1]) == 0)
        try w.add(500, "B", .unknown)  // a newer one is news
        #expect(try await engine.status().problems.contains { $0.kind == .unknownOutcome })
    }

    @Test func dismissingWithoutUnknownPlaysHidesNothingLater() async throws {
        let w = try World()
        let engine = w.engine()
        try await engine.dismissUnknown()
        try w.add(500, "B", .unknown)
        #expect(try await engine.status().problems.contains { $0.kind == .unknownOutcome })
    }

    @Test func withdrawnPlaysFromBeforeTheNewStartStayUnsent() async throws {
        let w = try World()
        try w.add(1000, "A", .pending)
        var settings = w.settings
        settings.sendFrom = [.mac: T, .counts: T]
        let engine = w.engine(settings)
        #expect(try await engine.withdrawPending() == 1)
        _ = await engine.run()
        #expect(try w.statuses() == ["A": "would_send"])
        #expect(w.lastfm.posts.value.isEmpty)
    }
}
