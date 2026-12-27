import Foundation
import LastestCounts
import LastfmClient
import Testing
@testable import LastestEngine

/// Whole days of made-up listening, recorded step by step from the Python version (see Timelines/generate.py). Here
/// they go through the public `run()`, with the three intended differences switched off. After every step all tables
/// must be the same.
struct TimelineTests {
    static func load() throws -> [URL] {
        var folders = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Timelines")]
        if let extra = ProcessInfo.processInfo.environment["LASTEST_TIMELINES"] { folders.append(URL(fileURLWithPath: extra)) }
        return try folders.flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }

    static let columns = [
        "scrobbles": "source,ts,title,artist,album,dur,pid,exact,status,reason,first_seen,sent_at",
        "lf": "ts,title,artist,first_seen,baseline,late", "lf_fetch": "at,rows,new,late",
        "lib": "pid,name,artist,cloud,count,played,album,dur", "lib_snap": "at,tracks,changed",
        "lib_change": "pid,played,seen_at,name,artist,cloud,count_before,count_after",
        "count_change": "pid,snap_at,prev_snap_at,name,artist,album,dur,cloud,count_before,count_after,played",
        "snap_done": "snap_at,prev_snap_at,done_at,basis,added,note", "mac_spent": "start,pid,snap_at"]

    /// Rows as sorted text: the order in which Swift and Python insert equal things does not matter.
    static func texts(_ rows: [[Any]]) -> [String] {
        rows.map { row in
            row.map { value in
                if let s = value as? String {
                    let plain = FixtureTests.plain(s) as! String
                    return plain.replacingOccurrences(of: Pipeline.notCovered, with: FixtureTests.notCovered)
                }
                return (value as? NSNumber).map { String(format: "%.3f", $0.doubleValue) } ?? "null"
            }.joined(separator: " | ")
        }.sorted()
    }

    static func table(_ db: Database, _ name: String) throws -> [[Any]] {
        let names = columns[name]!.split(separator: ",").map(String.init)
        return try db.rows("SELECT \(columns[name]!) FROM \(name)") { row in
            names.indices.map { i in
                let text = ["source", "title", "artist", "album", "pid", "status", "reason", "name", "cloud", "basis", "note"]
                return (text.contains(names[i]) ? row.text(Int32(i)) as Any? : row.double(Int32(i)) as Any?) ?? NSNull()
            }
        }
    }

    @Test func sameLedgerAsPythonAfterEveryRun() async throws {
        let files = try Self.load()
        #expect(files.count >= 12)
        var runs = 0, sent = 0
        for file in files {
            let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! JSON
            let name = fixture["name"] as! String
            let w = try World()
            var settings = try FixtureTests.settings((fixture["input"] as! JSON)["config"] as! JSON, w)
            settings.refreshHistoryBeforeSending = false
            settings.historyKeepDays = nil
            settings.holdEstimatedPlays = false
            let engine = w.engine(settings)
            FileManager.default.createFile(atPath: w.url("mac-events.jsonl").path, contents: nil)
            for (n, step) in ((fixture["expected"] as! JSON)["steps"] as! [JSON]).enumerated() {
                w.clock.value = number(step["now"])!
                w.appRunning.value = step["app_running"] as! Bool
                if step["clear_stop"] != nil { try await engine.clearStop() }
                let lines = step["lines"] as! [String]
                let handle = try FileHandle(forWritingTo: w.url("mac-events.jsonl"))
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
                try handle.close()
                try w.setAlive(number(step["alive"]))
                w.library.error.value = switch step["library"] as! String {
                case "closed": .musicNotOpen
                case "error": .scriptFailed("broken")
                default: nil
                }
                w.library.tracks.value = (step["tracks"] as! [JSON]).map {
                    LibraryTrack(pid: $0["pid"] as! String, name: $0["name"] as? String, artist: $0["artist"] as? String,
                                 album: $0["album"] as? String, dur: number($0["dur"]), count: $0["count"] as! Int,
                                 played: number($0["played"]), cloud: $0["cloud"] as? String)
                }
                w.lastfm.history.value = (step["history"] as! [[Any]]).map { (($0[0] as! NSNumber).intValue, $0[1] as! String, $0[2] as! String) }
                w.lastfm.historyFails.value = step["history_fails"] as! Bool
                w.lastfm.posts.value = []
                w.lastfm.answers.value = (step["answers"] as! [JSON]).map { a in
                    if a["exception"] != nil { return { _ in throw URLError(.cannotConnectToHost) } }
                    let status = a["status"] as! Int, body = Data((a["body"] as! String).utf8)
                    return { _ in HTTPResponse(status: status, body: body) }
                }
                for decision in step["decide"] as! [[NSNumber]] {
                    _ = decision[1].boolValue ? try await engine.approve([decision[0].int64Value]) : try await engine.skip([decision[0].int64Value])
                }

                let report = await engine.run()
                runs += 1
                sent += report.send.sent
                try #require(!report.problems.contains { $0.kind == .failure }, "\(name) step \(n): \(report.problems)")
                let posts = w.lastfm.posts.value.map { p in
                    (0..<FakeLastfm.count(p.form)).map { [p.form["timestamp[\($0)]"]!, p.form["track[\($0)]"]!] }
                }
                try #require(posts == step["posts"] as! [[[String]]], "\(name) step \(n): \(posts)")
                #expect(FileManager.default.fileExists(atPath: w.url("STOPPED").path) == step["stopped"] as! Bool, "\(name) step \(n)")
                for (table, rows) in step["tables"] as? [String: [[Any]]] ?? [:] {
                    let got = Self.texts(try Self.table(w.db, table)), want = Self.texts(rows)
                    let extra = Set(got).subtracting(want).sorted().prefix(3), missing = Set(want).subtracting(got).sorted().prefix(3)
                    try #require(got == want, "\(name) step \(n) \(table): only in Swift \(extra), only in Python \(missing)")
                }
            }
        }
        print("timelines: \(files.count) cases, \(runs) runs, \(sent) sent")
        #expect(sent > 0)
    }
}
