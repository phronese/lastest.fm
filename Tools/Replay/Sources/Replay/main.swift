import Foundation
import LastestCounts
import LastestEngine

let usage = """
usage:
  Replay run <recording folder> <new output folder> [options]
      --against <lastest.db>  compare with this ledger instead of the one in the recording
      --refresh-history       fetch the history again before each send, as the app does
      --prune                 forget old history, as the app does
      --hold-estimates        hold plays with an estimated time, as the app does
      --closed-loop           show a scrobble in the history only once this engine has sent it
      --prompt-history <s>    show scrobbles by others this many seconds after they started
      --hand                  repeat the decisions in hand.json
      --start <lastest.db> --from <unix time>
                              take over this ledger and replay only the runs from that time on
  Replay read-library <new output file> [lastest.db]
      read the real Music library once and compare it with the lib table
"""

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool {
    guard let i = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: i)
    return true
}
@MainActor func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    defer { arguments.removeSubrange(i...i + 1) }
    return arguments[i + 1]
}

@MainActor func replay() async throws {
    let against = option("--against"), prompt = option("--prompt-history").flatMap(Double.init)
    let start = option("--start"), from = option("--from").flatMap(Double.init) ?? 0
    let refresh = flag("--refresh-history"), prune = flag("--prune"), estimates = flag("--hold-estimates"), closed = flag("--closed-loop"), byHand = flag("--hand")
    guard arguments.count == 3 else { fail(usage) }
    guard !EngineSettings.isDebugBuild else { fail("build with -c release: a debug build of the engine never sends, also not to a fake") }
    let recording = try Recording(folder: URL(fileURLWithPath: arguments[1]))
    let out = URL(fileURLWithPath: arguments[2])
    guard !FileManager.default.fileExists(atPath: out.path) else { fail("\(out.path) exists, choose a new folder") }
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    if let start { try FileManager.default.copyItem(atPath: start, toPath: out.appendingPathComponent("lastest.db").path) }

    var settings = EngineSettings(dataFolder: out)
    settings.sendFrom = recording.config.sendFrom
    settings.refreshHistoryBeforeSending = refresh
    if !prune { settings.historyKeepDays = nil }
    settings.holdEstimatedPlays = estimates
    let stage = Stage(recording, closedLoop: closed, prompt: prompt)
    let engine = ScrobbleEngine(
        settings: settings,
        credentials: { Credentials(username: "replay", apiKey: "fake", sharedSecret: "fake", sessionKey: "fake") },
        transport: stage, library: stage, lastfmAppRunning: { stage.appRunning() },
        pythonJobLoaded: { false }, clock: { stage.now })

    let runs = recording.runs.filter { $0.end >= from }
    guard let first = runs.first, let last = runs.last else { fail("no runs from that time on") }
    var hand = byHand ? recording.hand.filter { $0.before >= from } : [], oddities: [String] = []
    for run in runs {
        let entry = recording.sending(at: run.end)
        settings.sendingEnabled = entry.sending
        settings.promoteLimit = entry.promoteLimit
        try await engine.update(settings)

        let due = hand.filter { $0.before <= run.end }
        if !due.isEmpty {
            hand.removeAll { $0.before <= run.end }
            let ledger = try LedgerRow.load(settings.dataFolder.appendingPathComponent("lastest.db"))
            for decision in due {
                let key = LedgerRow.Key(source: decision.source, ts: decision.ts, title: decision.title, artist: decision.artist)
                guard let row = ledger[key] else { oddities.append("\(stamp(run.end)) no such play to decide on: \(key)"); continue }
                let changed = try await decision.approve ? engine.approve([row.id]) : engine.skip([row.id])
                if changed != 1 { oddities.append("\(stamp(run.end)) decision by hand refused: \(row.text)") }
            }
        }

        try recording.events.prefix { $0.at <= run.listened }.map { $0.line + "\n" }.joined()
            .write(to: settings.eventFile, atomically: true, encoding: .utf8)
        if let alive = run.alive {
            if !FileManager.default.fileExists(atPath: settings.heartbeatFile.path) { try Data().write(to: settings.heartbeatFile) }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: alive)],
                                                  ofItemAtPath: settings.heartbeatFile.path)
        }

        stage.begin(run)
        let report = await engine.run()
        oddities += stage.finish().map { "\(stamp(run.end)) \($0)" }
        if report.snapshotsWaiting != run.waiting {
            oddities.append("\(stamp(run.end)) snapshots waiting: Swift \(report.snapshotsWaiting), Python \(run.waiting)")
        }
        if report.send.sent != run.sentCount {
            oddities.append("\(stamp(run.end)) sent in this run: Swift \(report.send.sent), Python \(run.sentCount)")
        }
        for p in report.problems where [.failure, .sender, .stopped].contains(p.kind) {
            oddities.append("\(stamp(run.end)) \(p.kind.rawValue): \(p.text)")
        }
    }
    await engine.close()

    let mine = out.appendingPathComponent("lastest.db")
    let comparison = Comparison(swift: try LedgerRow.load(mine),
                                python: try LedgerRow.load(against.map { URL(fileURLWithPath: $0) } ?? recording.database))
    print("\(runs.count) runs, \(stamp(first.end)) to \(stamp(last.end))")
    comparison.lines.forEach { print($0) }
    print("runs that went differently: \(oddities.count)")
    oddities.forEach { print("    \($0)") }
    try compareInputs(mine, recording.database, from: recording.countingBegan)
    reportDoubles(stage.posts, recording)
    print("DIFFERENCES \(comparison.differences) ODDITIES \(oddities.count)")
}

/// The replay is only worth something if both engines saw the same changes.
func compareInputs(_ mine: URL, _ python: URL, from: Double) throws {
    let a = try ReadOnlyDatabase(mine), b = try ReadOnlyDatabase(python)
    for (name, sql) in [
        ("count changes", "SELECT * FROM count_change"),
        ("date changes", "SELECT pid,played,seen_at,count_after FROM lib_change WHERE seen_at>\(from)"),
        ("snapshots", "SELECT at FROM lib_snap WHERE error IS NULL AND at>=\(from)"),
        ("judged snapshots", "SELECT snap_at,prev_snap_at,done_at,basis,added,note FROM snap_done WHERE basis<>'begin'"),
        ("Mac plays subtracted", "SELECT start,pid,snap_at FROM mac_spent"),
        ("history fetches", "SELECT at,rows,new,error IS NULL FROM lf_fetch"),
    ] {
        let x = Set(try a.rows(sql)), y = Set(try b.rows(sql))
        print("\(name): Swift \(x.count), Python \(y.count), equal \(x.intersection(y).count)")
    }
}

func reportDoubles(_ posts: [(post: Stage.Post, at: Double)], _ recording: Recording) {
    print("posted to the fake Last.fm: \(posts.count)")
    var doubles: [String] = []
    for (i, a) in posts.enumerated() {
        for b in posts.dropFirst(i + 1) where a.post.title == b.post.title && a.post.artist == b.post.artist
            && Double(abs(a.post.ts - b.post.ts)) < 0.9 * max(a.post.duration, 60) {
            doubles.append("\(a.post.title) at \(stamp(Double(a.post.ts))) and \(stamp(Double(b.post.ts)))")
        }
        for h in recording.history where !h.own && h.title == a.post.title && h.artist == a.post.artist
            && Double(abs(a.post.ts - h.ts)) < 0.9 * max(a.post.duration, 60) {
            doubles.append("\(a.post.title) at \(stamp(Double(a.post.ts))), on Last.fm from elsewhere at \(stamp(Double(h.ts)))")
        }
    }
    print("sent twice, or on Last.fm already from elsewhere: \(doubles.count)")
    doubles.forEach { print("    \($0)") }
}

/// Reads the real library, never writes to it.
@MainActor func readLibrary() async throws {
    guard (2...3).contains(arguments.count) else { fail(usage) }
    let out = URL(fileURLWithPath: arguments[1])
    if !FileManager.default.fileExists(atPath: out.path) {
        let began = Date()
        let tracks = try await LibraryReader(timeout: 600).read()
        try JSONEncoder().encode(tracks).write(to: out)
        print("read \(tracks.count) tracks in \(Int(Date().timeIntervalSince(began))) s, begun \(stamp(began.timeIntervalSince1970))")
    }
    guard arguments.count == 3 else { return }
    let tracks = try JSONDecoder().decode([LibraryTrack].self, from: Data(contentsOf: out))
    let db = try ReadOnlyDatabase(URL(fileURLWithPath: arguments[2]))
    let stored = Dictionary(uniqueKeysWithValues: try db.rows("SELECT pid,name,artist,album,dur,count,played,cloud FROM lib").map {
        ($0[0].string!, LibraryTrack(pid: $0[0].string!, name: $0[1].string, artist: $0[2].string, album: $0[3].string,
                                     dur: $0[4].double, count: Int($0[5].double ?? 0), played: $0[6].double, cloud: $0[7].string))
    })
    let last = try db.rows("SELECT at,tracks FROM lib_snap WHERE error IS NULL ORDER BY at DESC LIMIT 1")[0]
    print("Swift \(tracks.count) tracks, \(Set(tracks.map(\.pid)).count) different ids; "
          + "Python snapshot of \(stamp(last[0].double!)): \(Int(last[1].double!)) tracks, \(stored.count) ever seen")
    let here = Set(tracks.map(\.pid))
    print("only in Swift: \(tracks.filter { stored[$0.pid] == nil }.count), only in Python: \(stored.keys.filter { !here.contains($0) }.count)")
    let changed = tracks.filter { t in stored[t.pid].map { $0.count != t.count || $0.played != t.played } ?? true }
    let other = tracks.filter { t in stored[t.pid].map { $0 != t && $0.count == t.count && $0.played == t.played } ?? false }
    print("other play count or date: \(changed.count)")
    for t in changed.prefix(20) {
        let p = stored[t.pid]
        print("    \(t.artist ?? "") | \(t.name ?? ""): count \(p.map { String($0.count) } ?? "none") to \(t.count), "
              + "played \(p?.played.map(stamp) ?? "never") to \(t.played.map(stamp) ?? "never")")
    }
    print("same count and date, other name, artist, album, duration or cloud status: \(other.count)")
    for t in other.prefix(20) { print("    Swift \(t) || Python \(stored[t.pid]!)") }
}

do {
    switch arguments.first {
    case "run": try await replay()
    case "read-library": try await readLibrary()
    default: fail(usage)
    }
} catch {
    fail("failed: \(error)")
}
