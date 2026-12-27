import Foundation
import Testing
@testable import LastestCounts

typealias JSON = [String: Any]

struct Fixture {
    let name: String
    let input: JSON
    let expected: JSON

    static func load(_ folders: [String], kind: String) throws -> [Fixture] {
        // Packages/LastestCounts/Tests/LastestCountsTests/Support.swift, so five levels up is the repository
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        var places = folders.map { root.appendingPathComponent("Fixtures/\($0)") }
        if let extra = ProcessInfo.processInfo.environment["LASTEST_EXTRA_FIXTURES"] {
            places.append(URL(fileURLWithPath: extra))
        }
        return try places.flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }
            .compactMap { file in
                let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? JSON)
                let input = try #require(json["input"] as? JSON)
                guard input["kind"] as? String == kind else { return nil }
                return Fixture(name: try #require(json["name"] as? String), input: input,
                               expected: try #require(json["expected"] as? JSON))
            }
    }
}

func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

func spentMap(_ value: Any?) -> [Double: String] {
    Dictionary(uniqueKeysWithValues: (value as! [JSON]).map { (number($0["start"])!, $0["pid"] as! String) })
}

func countChange(_ c: JSON) -> CountChange {
    CountChange(pid: c["pid"] as! String, snapAt: number(c["snap_at"])!, prevSnapAt: number(c["prev_snap_at"])!,
                name: c["name"] as? String, artist: c["artist"] as? String, album: c["album"] as? String,
                dur: number(c["dur"]), cloud: c["cloud"] as? String, countBefore: c["count_before"] as? Int,
                countAfter: c["count_after"] as! Int, played: number(c["played"]), moved: c["moved"] as? Bool)
}

/// The answer of the script for the tracks of a snapshot step.
func libraryOutput(_ step: JSON) throws -> Data {
    let tracks = step["tracks"] as? [JSON] ?? []
    var columns: JSON = ["same": step["same"] as? Bool ?? true]
    for field in ["pid", "name", "artist", "album", "dur", "count", "played", "cloud"] {
        columns[field] = tracks.map { $0[field] ?? NSNull() }
    }
    return try JSONSerialization.data(withJSONObject: columns)
}

/// Stands in for pgrep and osascript. Music is never contacted.
final class FakeRunner: CommandRunning, @unchecked Sendable {
    let musicRunning: Bool, output: Data, error: String?
    private(set) var calls: [[String]] = []

    init(musicRunning: Bool = true, output: Data = Data(), error: String? = nil) {
        self.musicRunning = musicRunning
        self.output = output
        self.error = error
    }

    func run(_ path: String, _ arguments: [String], timeout: Double) async throws -> CommandResult {
        calls.append([path] + arguments)
        if path == "/usr/bin/pgrep" { return CommandResult(status: musicRunning ? 0 : 1, stdout: Data(), stderr: Data()) }
        return CommandResult(status: error == nil ? 0 : 1, stdout: output, stderr: Data((error ?? "").utf8))
    }
}
