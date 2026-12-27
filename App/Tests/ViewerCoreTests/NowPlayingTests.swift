import Foundation
import Testing
@testable import ViewerCore

private func track(_ at: Double, _ state: String, _ name: String? = "Song", pid: String? = "00000000000000AA",
                   seconds: Double? = 200) -> MacEvent {
    MacEvent(at: at, event: nil, state: state, name: name, artist: name == nil ? nil : "Band",
             total_ms: seconds.map { $0 * 1000 }, pid: pid, last_alive: nil)
}

private func system(_ at: Double, _ event: String, alive: Double? = nil) -> MacEvent {
    MacEvent(at: at, event: event, state: nil, name: nil, artist: nil, total_ms: nil, pid: nil, last_alive: alive)
}

private func verdict(_ events: [MacEvent], _ now: Double) -> NowPlaying.Verdict? {
    MacEvents.nowPlaying(events, now: now)?.verdict
}

@Suite struct NowPlayingTests {
    @Test func rule() {
        #expect(!passesRule(duration: 30, listened: 30))
        #expect(passesRule(duration: 31, listened: 15.5))
        #expect(!passesRule(duration: 200, listened: 99.9))
        #expect(passesRule(duration: 200, listened: 100))
        #expect(!passesRule(duration: 1000, listened: 239))
        #expect(passesRule(duration: 1000, listened: 240))
        #expect(!passesRule(duration: nil, listened: 500))
    }

    @Test func countsFromHalfway() {
        #expect(verdict([track(0, "Playing")], 99) == .willScrobble)
        #expect(verdict([track(0, "Playing")], 100) == .counted)
        #expect(verdict([track(0, "Playing", seconds: 30)], 20) == .tooShort)
        #expect(verdict([track(0, "Playing", seconds: nil)], 20) == .noLength)
    }

    @Test func pausedTimeDoesNotCount() {
        let events = [track(0, "Playing"), track(60, "Paused"), track(500, "Playing")]
        #expect(MacEvents.nowPlaying(Array(events.prefix(2)), now: 70) == nil)
        #expect(MacEvents.nowPlaying(events, now: 530)?.listened == 90)
        #expect(verdict(events, 530) == .willScrobble)
        #expect(verdict(events, 540) == .counted)
    }

    @Test func idle() {
        #expect(verdict([], 0) == nil)
        #expect(verdict([track(0, "Playing"), track(50, "Stopped", nil, pid: nil)], 51) == nil)
        #expect(verdict([track(0, "Playing"), system(50, "sleep"), system(90, "wake")], 91) == nil)
        #expect(verdict([track(0, "Playing"), system(90, "start", alive: 50)], 91) == nil)
        // More than a minute past the end without a word: a notification was missed.
        #expect(verdict([track(0, "Playing")], 259) == .counted)
        #expect(verdict([track(0, "Playing")], 261) == nil)
    }

    @Test func lateStopOfThePreviousTrackEndsNothing() {
        let next = track(200, "Playing", "Next", pid: "00000000000000BB")
        #expect(MacEvents.nowPlaying([track(0, "Playing"), next, track(201, "Stopped")], now: 210)?.title == "Next")
        #expect(MacEvents.nowPlaying([track(0, "Playing"), next, track(205, "Stopped")], now: 210) == nil)
    }

    @Test func repeatedNotificationIsNoise() {
        #expect(MacEvents.nowPlaying([track(0, "Playing"), track(0.5, "Playing")], now: 50)?.listened == 50)
    }

    @Test func repeatOneStartsAgain() {
        let events = [track(0, "Playing"), track(200, "Playing")]
        #expect(MacEvents.nowPlaying(events, now: 210)?.listened == 10)
        #expect(verdict(events, 210) == .willScrobble)
        #expect(verdict(events, 300) == .counted)
    }

    @Test func theRestAfterALongPauseDoesNotCountTwice() {
        let counted = [track(0, "Playing"), track(120, "Paused"), track(4000, "Playing")]
        #expect(verdict(counted, 4010) == .counted)
        let notCounted = [track(0, "Playing"), track(60, "Paused"), track(4000, "Playing")]
        #expect(verdict(notCounted, 4010) == .willScrobble)
    }

    @Test func damagedLinesAreSkipped() {
        let text = """
        ":"cut in half"}
        {"album":null,"artist":"Band","at":10.5,"name":"Song","pid":"FF00000000000001","state":"Playing","total_ms":200000}
        {"at":11,"event":"wa
        """
        let events = MacEvents.parse(Data(text.utf8))
        #expect(events.count == 1)
        #expect(MacEvents.nowPlaying(events, now: 20.5)?.listened == 10)
    }

    @Test func albumAndIDComeAlongForTheCover() {
        let text = #"{"album":"Album","artist":"Band","at":10,"name":"Song","pid":"FF00000000000001","state":"Playing","total_ms":200000}"#
        let playing = MacEvents.nowPlaying(MacEvents.parse(Data(text.utf8)), now: 20)
        #expect(playing?.album == "Album" && playing?.pid == "FF00000000000001")
    }
}
