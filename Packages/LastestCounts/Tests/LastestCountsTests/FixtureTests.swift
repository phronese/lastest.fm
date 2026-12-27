import Foundation
import Testing
@testable import LastestCounts

/// Cases recorded from the Python original. LASTEST_EXTRA_FIXTURES may name a folder with more of them.
struct FixtureTests {
    @Test func deriveMatches() throws {
        var checked = 0
        for file in try Fixture.load(["counts"], kind: "derive") {
            let input = file.input
            var spent = spentMap(input["spent"])
            let out = derive(input, &spent)
            try expectSame(out, file.expected, spent, file.name)
            #expect(Counts.totalGuard(out) == file.expected["total_guard"] as? String, "\(file.name)")
            if let late = input["late_pids"] as? [String] {
                #expect(Counts.lateGuard(out, late: Set(late)) == file.expected["late_guard"] as? String, "\(file.name)")
            }
            checked += 1
        }
        #expect(checked >= 61)
    }

    @Test func deriveSequencesMatch() throws {
        var checked = 0
        for file in try Fixture.load(["counts"], kind: "derive_sequence") {
            var spent: [Double: String] = [:]
            let steps = try #require(file.input["steps"] as? [JSON])
            let expected = try #require(file.expected["steps"] as? [JSON])
            #expect(steps.count == expected.count)
            for (i, (step, want)) in zip(steps, expected).enumerated() {
                try expectSame(derive(step, &spent), want, spent, "\(file.name) step \(i)")
            }
            checked += 1
        }
        #expect(checked >= 3)
    }

    @Test func snapshotsMatch() async throws {
        var checked = 0
        for file in try Fixture.load(["counts"], kind: "snapshot_diff") {
            var state = LibraryState()
            let steps = try #require(file.input["steps"] as? [JSON])
            let expected = try #require(file.expected["steps"] as? [JSON])
            #expect(steps.count == expected.count)
            for (i, (step, want)) in zip(steps, expected).enumerated() {
                let name = "\(file.name) step \(i)"
                let runner = FakeRunner(musicRunning: step["music_running"] as? Bool ?? true,
                                        output: try libraryOutput(step), error: step["error"] as? String)
                let result = await state.snapshot(now: number(step["at"])!, reader: LibraryReader(runner: runner))
                state = result.state
                var changes: [CountChange] = [], moved: Set<String> = [], outcome: JSON?
                switch result.outcome {
                case .tooSoon: outcome = nil
                case .musicNotOpen: outcome = ["skipped": "Music is not open"]
                case .failed(let message): outcome = ["error": message]
                case .taken(let diff):
                    outcome = ["tracks": diff.tracks, "changed": diff.changed, "raised": diff.countChanges.count,
                               "baseline": diff.baseline]
                    (changes, moved) = (diff.countChanges, diff.movedPids)
                }
                #expect(outcome as NSDictionary? == want["result"] as? NSDictionary, "\(name)")
                #expect(moved.sorted() == want["moved_pids"] as? [String], "\(name)")
                for change in changes { #expect(change.moved == moved.contains(change.pid), "\(name)") }
                let wanted = try #require(want["count_changes"] as? [JSON]).map(countChange)
                #expect(changes.map { var c = $0; c.moved = nil; return c } == wanted, "\(name)")
            }
            checked += 1
        }
        #expect(checked >= 8)
    }

    @Test func namesMatch() throws {
        var checked = 0
        for file in try Fixture.load(["ledger", "counts"], kind: "normalise") {
            let strings = try #require(file.input["strings"] as? [String])
            let wanted = try #require(file.expected["normalised"] as? [String])
            #expect(strings.count == wanted.count)
            for (text, want) in zip(strings, wanted) {
                let got = SongKey.normalise(text)
                // Swift's == ignores how a character is composed, so compare the scalars
                #expect(got.unicodeScalars.elementsEqual(want.unicodeScalars), "\(text): \(got), not \(want)")
            }
            checked += 1
        }
        #expect(checked >= 1)
    }

    // MARK: -

    private func derive(_ input: JSON, _ spent: inout [Double: String]) -> [CountPlay] {
        let macs = (input["mac_plays"] as! [JSON]).map { m in
            let play = MacPlayInput(start: number(m["start"])!, end: number(m["end"])!, title: m["title"] as? String,
                                    artist: m["artist"] as? String, pid: m["pid"] as? String, ok: m["ok"] as! Bool,
                                    finished: m["finished"] as! Bool, hold: m["hold"] as? String, run: number(m["run"]))
            #expect([play.key.title, play.key.artist] == m["key"] as? [String])
            return play
        }
        return Counts.derive(changes: (input["changes"] as! [JSON]).map(countChange), macPlays: macs,
                             now: number(input["now"])!, spent: &spent, since: number(input["since"]) ?? 0)
    }

    private func expectSame(_ out: [CountPlay], _ expected: JSON, _ spent: [Double: String], _ name: String) throws {
        let plays = try #require(expected["plays"] as? [JSON]).map { p in
            CountPlay(ts: p["ts"] as! Int, title: p["title"] as? String, artist: p["artist"] as? String,
                      album: p["album"] as? String, dur: number(p["dur"])!, pid: p["pid"] as! String,
                      exact: p["exact"] as! Bool, status: .init(rawValue: p["status"] as! String)!,
                      reason: p["reason"] as? String, snapAt: number(p["snap_at"])!)
        }
        #expect(out == plays, "\(name)")
        #expect(spent == spentMap(expected["spent_after"]), "\(name)")
    }
}
