import XCTest
@testable import LastestPlays

/// Every shared case was recorded from the Python original. The Swift code must give the same answer.
final class FixtureTests: XCTestCase {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()  // Tests
        .deletingLastPathComponent().deletingLastPathComponent()  // the package, Packages
        .deletingLastPathComponent().appendingPathComponent("Fixtures")

    func testMacPlays() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.folder.appendingPathComponent("macplays"),
                                                                includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        var count: [String: Int] = [:]
        for file in files {
            let (name, input, expected) = try load(file)
            let kind = try XCTUnwrap(input["kind"] as? String)
            count[kind, default: 0] += 1
            switch kind {
            case "build":
                let plays = MacPlays.build(try events(input["events"]), now: try number(input["now"]))
                compare(plays.map(asJSON), expected["plays"], name)
            case "read":
                let data = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(input["content_base64"] as? String)))
                XCTAssertEqual(MusicEvent.parse(data), try events(expected["events"]), name)
            case "periods":
                let list = try events(input["events"])
                let alive = (input["alive"] as? NSNumber)?.doubleValue
                compare(ListenerPeriods.periods(list, alive: alive).map { [$0.from, $0.to] }, expected["periods"], name)
                compare(ListenerPeriods.gaps(list).map { [$0.from, $0.to] }, expected["gaps"], name)
            default:
                XCTFail("\(name): unknown kind \(kind)")
            }
        }
        print("macplays fixtures:", count.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        XCTAssertGreaterThan(count["build", default: 0], 0)
        XCTAssertGreaterThan(count["read", default: 0], 0)
        XCTAssertGreaterThan(count["periods", default: 0], 0)
    }

    func testNameNormalisation() throws {
        let (_, input, expected) = try load(Self.folder.appendingPathComponent("ledger/name_normalisation.json"))
        let strings = try XCTUnwrap(input["strings"] as? [String])
        let wanted = try XCTUnwrap(expected["normalised"] as? [String])
        XCTAssertEqual(strings.count, wanted.count)
        for (text, want) in zip(strings, wanted) {
            // Scalars, not strings: Swift calls composed and decomposed text equal.
            XCTAssertEqual(Array(NameKey.normalise(text).unicodeScalars), Array(want.unicodeScalars), text)
        }
    }

    // MARK: Helpers

    private func load(_ file: URL) throws -> (String, [String: Any], [String: Any]) {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        return (file.lastPathComponent, try XCTUnwrap(object["input"] as? [String: Any]),
                try XCTUnwrap(object["expected"] as? [String: Any]))
    }

    private func events(_ value: Any?) throws -> [MusicEvent] {
        try XCTUnwrap(value as? [Any]).map { try XCTUnwrap(MusicEvent(json: $0)) }
    }

    private func number(_ value: Any?) throws -> Double { try XCTUnwrap(value as? NSNumber).doubleValue }

    private func asJSON(_ p: MacPlay) -> [String: Any] {
        ["start": p.start, "end": p.end, "until": p.until, "title": p.title, "artist": p.artist, "album": p.album,
         "dur": p.dur ?? NSNull(), "listened": p.listened, "pid": p.pid ?? NSNull(), "ok": p.ok,
         "hold": p.hold ?? NSNull(), "finished": p.finished, "open": p.isOpen,
         "key": [p.key.title, p.key.artist], "run": p.run] as [String: Any]
    }

    /// Same shape and same values; numbers within a thousandth.
    private func compare(_ got: Any?, _ want: Any?, _ path: String) {
        switch (got, want) {
        case let (got as [String: Any], want as [String: Any]):
            XCTAssertEqual(Set(got.keys), Set(want.keys), path)
            for (key, value) in want { compare(got[key], value, "\(path).\(key)") }
        case let (got as [Any], want as [Any]):
            XCTAssertEqual(got.count, want.count, path)
            for (i, pair) in zip(got, want).enumerated() { compare(pair.0, pair.1, "\(path)[\(i)]") }
        case let (got as NSNumber, want as NSNumber):
            let bothFlags = (CFGetTypeID(got) == CFBooleanGetTypeID()) == (CFGetTypeID(want) == CFBooleanGetTypeID())
            XCTAssertTrue(bothFlags, path)
            XCTAssertEqual(got.doubleValue, want.doubleValue, accuracy: 0.001, path)
        case let (got as String, want as String):
            XCTAssertEqual(got, want, path)
        case (is NSNull, is NSNull):
            break
        default:
            XCTFail("\(path): got \(String(describing: got)), want \(String(describing: want))")
        }
    }
}
