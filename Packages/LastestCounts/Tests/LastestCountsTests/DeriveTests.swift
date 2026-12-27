import Testing
@testable import LastestCounts

/// Rules that the recorded cases do not cover.
struct DeriveTests {
    let prev = 1_800_000_000.0

    func change(_ pid: String = "A", name: String? = "Song", after: Int = 4, played: Double? = 1_800_010_000) -> CountChange {
        CountChange(pid: pid, snapAt: prev + 21_600, prevSnapAt: prev, name: name, artist: "Band", album: nil, dur: 200,
                    countBefore: 3, countAfter: after, played: played)
    }

    func derive(_ changes: [CountChange], _ macs: [MacPlayInput] = []) -> (plays: [CountPlay], spent: [Double: String]) {
        var spent: [Double: String] = [:]
        let plays = Counts.derive(changes: changes, macPlays: macs, now: prev + 21_660, spent: &spent)
        return (plays, spent)
    }

    @Test func countThatDidNotRiseUsesNoMacPlay() {
        let mac = MacPlayInput(start: prev + 9800, end: prev + 10_000, title: "Song", artist: "Band", pid: "A", ok: true,
                               finished: true)
        let result = derive([change(after: 3)], [mac])
        #expect(result.plays.isEmpty)
        #expect(result.spent.isEmpty)
    }

    @Test func zeroDateMeansNoDate() {
        #expect(derive([change(played: 0)]).plays.map(\.reason) == ["count rose without a new play date"])
    }

    @Test func missingNameAndEmptyNameAreTheSameSong() {
        let plays = derive([change(name: nil), change("B", name: "")]).plays
        #expect(plays.map(\.pid) == ["B", "A"])  // the second copy is moved one second earlier
        #expect(plays.map(\.status) == [.held, .wouldSend])
    }
}
