import XCTest
@testable import LastestPlays

/// Boundaries that decide between one scrobble, none and two. The fixtures cover the normal stories.
final class MacPlaysTests: XCTestCase {
    private let t = 1_800_000_000.0

    private func track(_ at: Double, _ state: String, _ name: String? = "A", ms: Double? = 200_000) -> MusicEvent {
        MusicEvent(at: t + at, state: state, name: name, artist: "Artist", album: "Album", totalMs: ms,
                   pid: name.map { String(repeating: $0, count: 16) })
    }

    private func build(_ events: MusicEvent..., now: Double = 100_000) -> [MacPlay] {
        MacPlays.build(events, now: t + now)
    }

    func testDuplicateWindowIsInclusive() {
        // After a pause a second "Playing" matters only outside the window.
        let at1 = build(track(0, "Playing"), track(185, "Playing"), track(186, "Playing"), track(200, "Stopped"))
        XCTAssertEqual(at1.map { $0.start - t }, [0, 185])
        let later = build(track(0, "Playing"), track(1, "Playing", ms: 1000), track(200, "Stopped"))
        XCTAssertEqual(later.count, 1)
        let short = build(track(0, "Playing", ms: 1000), track(1, "Playing", ms: 1000), track(2, "Stopped", ms: 1000))
        XCTAssertEqual(short.count, 1)  // 1.0 s is still a duplicate, although the track is over
        let next = build(track(0, "Playing", ms: 1000), track(1.01, "Playing", ms: 1000), track(2, "Stopped", ms: 1000))
        XCTAssertEqual(next.count, 2)
    }

    func testReplayAtExactlyNinetyPercent() {
        XCTAssertEqual(build(track(0, "Playing"), track(180, "Playing"), track(380, "Stopped")).count, 2)
        XCTAssertEqual(build(track(0, "Playing"), track(179.9, "Playing"), track(200, "Stopped")).count, 1)
    }

    func testLateStopIsStrictlyWithinTwoSeconds() {
        let late = build(track(0, "Playing"), track(200, "Playing", "B"), track(201.9, "Stopped"), track(400, "Stopped", "B"))
        XCTAssertEqual(late[1].listened, 200, accuracy: 0.001)
        let real = build(track(0, "Playing"), track(200, "Playing", "B"), track(202, "Stopped"), track(400, "Stopped", "B"))
        XCTAssertEqual(real[1].listened, 2, accuracy: 0.001)
    }

    func testStuckIsStrictlyMoreThanAMinutePastTheEnd() {
        XCTAssertNil(build(track(0, "Playing"), track(260, "Playing", "B"))[0].hold)
        let past = build(track(0, "Playing"), track(260.1, "Playing", "B"))[0]
        XCTAssertEqual(past.hold, MacPlays.ranPast)
        XCTAssertFalse(past.finished)
    }

    func testLastfmRule() {
        XCTAssertFalse(MacPlays.passes(nil, 1000))
        XCTAssertFalse(MacPlays.passes(30, 30))
        XCTAssertTrue(MacPlays.passes(30.001, 15.001))
        XCTAssertFalse(MacPlays.passes(480, 239.999))
        XCTAssertTrue(MacPlays.passes(480, 240))
        XCTAssertTrue(MacPlays.passes(4800, 240))
    }

    func testEmptyTextCountsAsMissing() {
        let blank = MusicEvent(at: t + 100, kind: "", state: "Playing", name: "", pid: "")
        let plays = build(track(0, "Playing"), blank, track(300, "Stopped"))
        XCTAssertEqual(plays.count, 1)
        XCTAssertEqual(plays[0].listened, 100, accuracy: 0.001)
    }

    func testUnknownStateIsIgnored() {
        let plays = build(track(0, "Playing"), track(50, "Interrupted"), MusicEvent(at: t + 60), track(200, "Stopped"))
        XCTAssertEqual(plays.count, 1)
        XCTAssertTrue(plays[0].finished)
    }

    func testParseKeepsWhatIsReadable() {
        func parse(_ text: String) -> [MusicEvent] { MusicEvent.parse(Data(text.utf8)) }
        XCTAssertEqual(parse(""), [])
        XCTAssertEqual(parse("\n \t\r\n"), [])
        // Valid JSON without a usable time is damage too.
        for bad in ["12", "[]", "{}", #"{"at":"5"}"#, #"{"at":null}"#, "\0\0\0\0"] {
            XCTAssertEqual(parse(#"{"at":1,"event":"wake"}"# + "\n" + bad), [MusicEvent(at: 1, kind: "wake")], bad)
            XCTAssertEqual(parse(bad + "\n" + #"{"at":1,"event":"wake"}"#).first, MusicEvent(at: 0, kind: "damaged"), bad)
        }
        // Only a start line survives being glued to a broken one.
        XCTAssertEqual(parse(#"{"album":"Di{"at":5,"event":"wake"}"# + "\n" + #"{"at":6,"event":"wake"}"#).first?.kind, "damaged")
    }

    func testJSONIsReadAsStrictlyAsPythonDoes() {
        func parse(_ text: String) -> MusicEvent? { MusicEvent.parse(Data((text + "\n").utf8)).first }
        let good: [(String, MusicEvent)] = [
            (#" { "at" : 1.5e1 , "name" : "a\"\\\/\u00e9\ud83c\udfb5\n" } "#, MusicEvent(at: 15, name: "a\"\\/é🎵\n")),
            (#"{"at":1,"at":2,"x":[1,{"y":[]},true,null]}"#, MusicEvent(at: 2)),
            (#"{"at":-0,"name":5,"total_ms":"x"}"#, MusicEvent(at: 0)),
        ]
        for (text, want) in good { XCTAssertEqual(parse(text), want, text) }
        for bad in [#"{"at":01}"#, #"{"at":1.}"#, #"{"at":.5}"#, #"{"at":+1}"#, #"{"at":1,}"#, #"{"at":1}}"#, #"{"at":1} x"#,
                    #"{at:1}"#, #"{"at":1,"name":"\x"}"#, #"{"at":1,"name":"\u12"}"#, "{\"at\":1,\"name\":\"\0\"}",
                    "{\"at\":1}\0", "\u{FEFF}{\"at\":1}"] {
            XCTAssertNil(parse(bad), bad)
        }
    }

    func testFoldingWhereFoundationDiffers() {
        XCTAssertEqual(NameKey.normalise("\u{1C80}\u{1C88}"), "\u{432}\u{A64B}")
        XCTAssertEqual(NameKey.normalise("\u{AB70}\u{13A0}\u{13F8}"), "\u{13A0}\u{13A0}\u{13F0}")
    }
}
