import Foundation
import Testing
@testable import LastestCounts

struct SnapshotTests {
    struct Fake: LibraryReading {
        var tracks: [LibraryTrack] = []
        var error: LibraryReadError?
        func read() async throws -> [LibraryTrack] {
            if let error { throw error }
            return tracks
        }
    }

    func track(_ pid: String = "A", count: Int = 3, played: Double? = 1000) -> LibraryTrack {
        LibraryTrack(pid: pid, name: "Song", artist: "Band", album: "LP", dur: 200.5, count: count, played: played,
                     cloud: "matched")
    }

    @Test func dateThatComesBackIsNotNew() {
        var state = LibraryState()
        _ = state.record([track(played: 1000)], at: 10_000)
        #expect(state.record([track(count: 4, played: 2000)], at: 20_000).countChanges.map(\.moved) == [true])
        // a merge puts the old date back, then restores it with a higher count
        #expect(state.record([track(count: 4, played: 1000)], at: 30_000).changed == 0)
        let diff = state.record([track(count: 5, played: 2000)], at: 40_000)
        #expect(diff.changed == 1)
        #expect(diff.countChanges.map(\.moved) == [false])
        var spent: [Double: String] = [:]
        let plays = Counts.derive(changes: diff.countChanges, macPlays: [], now: 40_060, spent: &spent)
        #expect(plays.map(\.status) == [.held])
    }

    @Test func everyFailureLeavesTheStateAlone() async {
        var state = LibraryState()
        _ = state.record([track()], at: 10_000)
        for error in [LibraryReadError.timedOut(seconds: 180), .libraryChanged, .scriptFailed("boom"), .unreadable("x")] {
            let result = await state.snapshot(now: 20_000, reader: Fake(error: error))
            #expect(result.outcome == .failed(error.description))
            #expect(result.state == state)
        }
        let double = await state.snapshot(now: 20_000, reader: Fake(tracks: [track(count: 4), track(count: 3)]))
        #expect(double.outcome == .failed("the library has the same track id twice"))
        #expect(double.state == state)
        // the next good one covers the whole period
        let good = await state.snapshot(now: 30_000, reader: Fake(tracks: [track(count: 4, played: 15_000)]))
        guard case .taken(let diff) = good.outcome else { Issue.record("not taken"); return }
        #expect(diff.countChanges.map(\.prevSnapAt) == [10_000])
    }

    @Test func stateSurvivesSaving() throws {
        var state = LibraryState()
        _ = state.record([track()], at: 10_000)
        _ = state.record([track(count: 4, played: 2000.123), track("B", played: nil)], at: 20_000)
        #expect(try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state)) == state)
    }
}
