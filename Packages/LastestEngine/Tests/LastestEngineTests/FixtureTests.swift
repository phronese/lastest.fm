import Foundation
import LastestCounts
import LastestPlays
import LastfmClient
import Testing
@testable import LastestEngine

/// The recorded cases of the Python version, run through this engine.
struct FixtureTests {
    // MARK: ledger

    /// Values of the wrong type are read by the importer; only the fixture's missing start times need no refusal here.
    static func settings(_ config: JSON, _ world: World) throws -> EngineSettings {
        let old = try OldConfig(data: JSONSerialization.data(withJSONObject: config))
        var s = world.settings
        s.sendingEnabled = old.sendingEnabled
        s.sendFrom = old.sendFrom
        s.promoteLimit = old.promoteLimit
        return s
    }

    static func newPlay(_ p: JSON) -> NewPlay {
        NewPlay(ts: number(p["ts"]) ?? number(p["start"])!, title: p["title"] as? String, artist: p["artist"] as? String,
                album: p["album"] as? String, dur: number(p["dur"]), pid: p["pid"] as? String,
                exact: p["exact"] as? Bool ?? true)
    }

    static func add(_ w: World, _ source: String, _ play: JSON, _ status: String, _ reason: String?, _ now: Double) throws -> Bool {
        try w.ledger.add(PlaySource(rawValue: source)!, newPlay(play), PlayStatus(rawValue: status)!, reason, now: now)
    }

    static func addHistory(_ w: World, _ rows: [JSON]) throws {
        for h in rows {
            try w.db.run("INSERT INTO lf VALUES(?,?,?,0,0,0)", [number(h["ts"]), h["title"] as? String, h["artist"] as? String])
        }
    }

    @Test func ledgerSequences() async throws {
        let cases = try Fixture.load("ledger", "sequence")
        #expect(cases.count >= 19)
        for f in cases {
            let w = try World()
            var results: [Any] = []
            for op in f.input["ops"] as! [JSON] {
                switch op["op"] as! String {
                case "add":
                    results.append(try Self.add(w, op["source"] as! String, op["play"] as! JSON, op["status"] as! String,
                                                op["reason"] as? String, number(op["now"])!))
                case "promote":
                    let settings = try Self.settings(op["config"] as! JSON, w), running = op["app_running"] as! Bool
                    // The dry run must list exactly what is released
                    let planned = try w.ledger.promotable(settings, appRunning: running)
                    let before = Set(try w.db.rows("SELECT rowid FROM scrobbles WHERE status='pending'") { $0.int64(0) })
                    let r = try w.ledger.promote(settings, appRunning: running)
                    let after = Set(try w.db.rows("SELECT rowid FROM scrobbles WHERE status='pending'") { $0.int64(0) })
                    if settings.maySend { #expect(after.subtracting(before) == Set(planned), "\(f.name)") }
                    results.append(["promoted": r.promoted, "warning": r.warning ?? NSNull()] as JSON)
                case "decide":
                    results.append(try w.ledger.decide((op["ids"] as! [NSNumber]).map(\.int64Value), approve: op["approve"] as! Bool,
                                                       sending: op["sending"] as! Bool))
                case "open_held":
                    w.clock.value = number(op["now"])!
                    let engine = w.engine()
                    let held = try await engine.allOpenHeld()
                    results.append(held.map { NSNumber(value: $0) })
                case "counts": results.append(try w.ledger.counts())
                case "history":
                    try Self.addHistory(w, [op])
                    results.append(NSNull())
                default: Issue.record("unknown op in \(f.name)")
                }
            }
            #expect(same(results, f.expected["results"]), "\(f.name): \(results)")
            let rows = try w.db.json(["id", "source", "ts", "title", "artist", "album", "dur", "pid", "exact", "status", "reason",
                                      "first_seen", "sent_at"], "scrobbles ORDER BY rowid")
            #expect(same(rows, f.expected["rows"]), "\(f.name): \(rows)")
        }
    }

    @Test func doubles() throws {
        let cases = try Fixture.load("ledger", "find_double")
        #expect(cases.count >= 5)
        for f in cases {
            let w = try World()
            try Self.addHistory(w, f.input["history"] as! [JSON])
            for r in f.input["ledger_rows"] as! [JSON] {
                _ = try Self.add(w, r["source"] as! String, r["play"] as? JSON ?? r, r["status"] as! String, r["reason"] as? String, 0)
            }
            let statuses = (f.input["counted_statuses"] as! [String]).map { "'\($0)'" }.joined(separator: ",")
            let known = try Known(w.db, rows: "status IN (\(statuses))")
            let found = (f.input["probes"] as! [JSON]).map {
                known.find(number($0["ts"])!, $0["title"] as? String, $0["artist"] as? String, dur: number($0["dur"])) as Any? ?? NSNull()
            }
            #expect(same(found, f.expected["found"]), "\(f.name): \(found)")
        }
    }

    @Test func names() throws {
        let f = try #require(try Fixture.load("ledger", "normalise").first)
        #expect((f.input["strings"] as! [String]).map(NameKey.normalise) == f.expected["normalised"] as! [String])
    }

    // MARK: send

    static func addRows(_ w: World, _ rows: [JSON]) throws {
        for r in rows {
            if let n = r["bulk"] as? Int {
                for i in 0..<n {
                    let row: JSON = ["ts": World.start - number(r["ago"])! - Double(n - i), "title": "\(r["title"]!) \(i)",
                                     "artist": "Band", "album": "Record", "dur": 200.4, "source": "mac", "status": r["status"]!,
                                     "sent_at": r["sent_at"]!]
                    try addRows(w, [row])
                }
                continue
            }
            #expect(try add(w, r["source"] as! String, r, r["status"] as! String, r["reason"] as? String, World.start))
            if let sent = number(r["sent_at"]) { try w.db.run("UPDATE scrobbles SET sent_at=? WHERE rowid=last_insert_rowid()", [sent]) }
        }
    }

    static func answer(_ r: JSON, crash: @escaping @Sendable () -> Void) -> FakeLastfm.Answer? {
        let type = r["type"] as! String, status = r["status"] as? Int ?? 0, body = r["body"] as? String ?? ""
        let timeout = r["kind"] as? String == "timeout"
        switch type {
        case "http": return { _ in HTTPResponse(status: status, body: Data(body.utf8)) }
        case "exception": return { _ in throw URLError(timeout ? .timedOut : .networkConnectionLost) }
        case "crash": return { _ in crash(); throw URLError(.unknown) }
        default: return nil
        }
    }

    static func loadKeys(_ w: World, _ input: JSON) {
        let k = input["keys"] as? [String: String]
        w.keys.value = k.map { Credentials(username: "somebody", apiKey: $0["api_key"]!, sharedSecret: $0["shared_secret"]!, sessionKey: $0["session_key"]!) }
    }

    static func check(_ posts: [FakeLastfm.Post], _ expected: [JSON], _ secret: String?, _ name: String) {
        #expect(posts.count == expected.count, "\(name)")
        for (post, e) in zip(posts, expected) {
            #expect(post.request.method == "POST")
            #expect(post.request.url.absoluteString == e["url"] as? String, "\(name)")
            #expect(post.request.timeout == number(e["timeout"]), "\(name)")
            let count = FakeLastfm.count(post.form)
            #expect(count == e["count"] as? Int, "\(name)")
            #expect(post.form["api_sig"] == Signing.apiSig(post.form, secret: secret!), "\(name)")
            if let params = e["params"] as? [String: String] {
                #expect(post.form.filter { !["api_key", "sk", "api_sig"].contains($0.key) } == params, "\(name)")
                #expect(post.form["api_sig"] == e["api_sig"] as? String, "\(name)")
            } else {
                #expect(post.form["track[0]"] == e["first_track"] as? String, "\(name)")
                #expect(post.form["track[\(count - 1)]"] == e["last_track"] as? String, "\(name)")
            }
        }
    }

    /// The texts are Python's, except for the names of exception types.
    static func plain(_ text: Any?) -> Any {
        guard let text = text as? String else { return NSNull() }
        for start in ["request failed (", "could not load the Last.fm keys ("] {
            if let at = text.range(of: start) { return String(text[..<at.upperBound]) }
        }
        return text
    }

    static func plainRows(_ rows: Any?) -> [JSON] {
        (rows as! [JSON]).map { row in row.merging(["reason": plain(row["reason"])]) { $1 } }
    }

    static func resultJSON(_ r: SendResult) -> JSON {
        ["sent": r.sent, "rejected": r.rejected, "unknown": r.unknown, "held": r.held, "warning": plain(r.warning),
         "stopped": r.stopped ?? NSNull()]
    }

    /// Once deciding exactly as Python does, once with the fresh history that this engine adds.
    @Test(arguments: [false, true]) func sending(refresh: Bool) async throws {
        let cases = try Fixture.load("send", "send")
        #expect(cases.count >= 45)
        for f in cases {
            // With a fresh history these two do send; that is the intended difference, tested in EngineTests
            if refresh, ["history_never_fetched", "history_stale"].contains(f.name) { continue }
            var w = try World()
            Self.loadKeys(w, f.input)
            try Self.addRows(w, f.input["ledger_rows"] as! [JSON])
            try Self.addHistory(w, f.input["history"] as! [JSON])
            w.lastfm.history.value = (f.input["history"] as! [JSON]).map { (Int(number($0["ts"])!), $0["title"] as! String, $0["artist"] as! String) }
            if let at = number(f.input["history_fetched_at"]) { try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [at]) }
            if let at = number(f.input["history_fetch_failed_at"]) { try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,'down')", [at]) }
            if f.input["stopped_file"] as! Bool { try Data("earlier".utf8).write(to: w.url("STOPPED")) }

            // A crash: what is on disk while the request is under way is all that the next run has
            let crashed = Box<URL?>(nil)
            let source = w.folder
            let crash: @Sendable () -> Void = {
                let copy = source.deletingLastPathComponent().appendingPathComponent("lastest-engine-crash-\(UUID().uuidString)")
                try! FileManager.default.copyItem(at: source, to: copy)
                crashed.value = copy
            }
            let accept: FakeLastfm.Answer = { form in
                let n = FakeLastfm.count(form), item: JSON = ["ignoredMessage": ["code": "0", "#text": ""]]
                return try json(["scrobbles": ["scrobble": Array(repeating: item, count: n), "@attr": ["accepted": n, "ignored": 0]]])
            }
            w.lastfm.answers.value = (f.input["responses"] as! [JSON]).map { Self.answer($0, crash: crash) ?? accept }

            var settings = try Self.settings(f.input["config"] as! JSON, w)
            settings.refreshHistoryBeforeSending = refresh
            var engine = w.engine(settings)
            for (run, expected) in zip(f.input["runs"] as! [JSON], f.expected["runs"] as! [JSON]) {
                w.clock.value = number(run["now"])!
                if let at = number(run["history_fetched_at"]) { try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [at]) }
                let other = f.input["lock_busy"] as! Bool ? SenderLock(w.url("send.lock")) : nil
                w.lastfm.posts.value = []
                let result = try await engine.sendPending()
                withExtendedLifetime(other) {}
                Self.check(w.lastfm.posts.value, expected["requests"] as! [JSON], w.keys.value?.sharedSecret, f.name)

                if let folder = crashed.value {
                    #expect((expected["result"] as! JSON)["crashed"] as? Bool == true)
                    crashed.value = nil
                    let keys = w.keys.value
                    w = try World(now: w.clock.value, folder: folder)
                    w.keys.value = keys
                    settings = try Self.settings(f.input["config"] as! JSON, w)
                    settings.refreshHistoryBeforeSending = refresh
                    engine = w.engine(settings)
                } else {
                    var want = expected["result"] as! JSON
                    want["warning"] = Self.plain(want["warning"])
                    var got = Self.resultJSON(result)
                    if refresh, f.name == "missing_keys" {
                        #expect((got["warning"] as? String)?.contains("could not read the Last.fm keys") == true)
                        got["warning"] = want["warning"]
                    }
                    #expect(same(got, want), "\(f.name): \(got)")
                }
                #expect(FileManager.default.fileExists(atPath: w.url("STOPPED").path) == expected["stopped_file_exists"] as! Bool, "\(f.name)")
                if expected["rows"] != nil {
                    let rows = try w.db.json(["id", "source", "ts", "title", "artist", "status", "reason", "sent_at"], "scrobbles ORDER BY rowid")
                    #expect(same(Self.plainRows(rows), Self.plainRows(expected["rows"])), "\(f.name): \(rows)")
                } else {
                    #expect(same(try w.ledger.counts(), expected["status_counts"]), "\(f.name)")
                }
            }
        }
    }

    @Test func cycles() async throws {
        let cases = try Fixture.load("send", "cycle")
        #expect(cases.count >= 2)
        for f in cases {
            let w = try World(now: number(f.input["now"])!)
            Self.loadKeys(w, f.input)
            try Self.addRows(w, f.input["ledger_rows"] as! [JSON])
            try Self.addHistory(w, f.input["history"] as! [JSON])
            w.lastfm.history.value = (f.input["history"] as! [JSON]).map { (Int(number($0["ts"])!), $0["title"] as! String, $0["artist"] as! String) }
            try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [number(f.input["history_fetched_at"])])
            w.appRunning.value = f.input["app_running"] as! Bool
            // Through the public entry
            let report = await w.engine(try Self.settings(f.input["config"] as! JSON, w)).run()
            #expect(report.resolved == f.expected["resolved"] as? Int, "\(f.name)")
            #expect(report.promoted == f.expected["promoted"] as? Int, "\(f.name)")
            #expect(report.problems.first { $0.kind == .lastfmAppRunning }?.text == f.expected["promote_warning"] as? String, "\(f.name)")
            #expect(same(Self.resultJSON(report.send), f.expected["result"]), "\(f.name): \(report)")
            Self.check(w.lastfm.posts.value, f.expected["requests"] as! [JSON], w.keys.value?.sharedSecret, f.name)
            let rows = try w.db.json(["id", "source", "ts", "title", "status", "reason", "sent_at"], "scrobbles ORDER BY rowid")
            #expect(same(rows, f.expected["rows"]), "\(f.name): \(rows)")
        }
    }

    @Test func resolving() throws {
        let cases = try Fixture.load("send", "resolve_unknown")
        #expect(cases.count >= 2)
        for f in cases {
            let w = try World()
            try Self.addRows(w, f.input["ledger_rows"] as! [JSON])
            try Self.addHistory(w, f.input["history"] as! [JSON])
            #expect(try w.ledger.resolveUnknown() == f.expected["resolved"] as? Int, "\(f.name)")
            let rows = try w.db.json(["id", "ts", "title", "status", "reason", "sent_at"], "scrobbles ORDER BY rowid")
            #expect(same(rows, f.expected["rows"]), "\(f.name): \(rows)")
        }
    }

    @Test func historyUpdates() async throws {
        let cases = try Fixture.load("send", "history_update")
        #expect(cases.count >= 4)
        for f in cases {
            let w = try World(now: number(f.input["now"])!)
            for at in f.input["previous_successful_fetches"] as! [NSNumber] {
                try w.db.run("INSERT INTO lf_fetch VALUES(?,0,0,0,NULL)", [at.doubleValue])
            }
            try Self.addHistory(w, f.input["history_before"] as! [JSON])
            for own in f.input["app_submissions_and_own_rows"] as! [JSON] {
                #expect(try w.ledger.add(.mac, NewPlay(ts: number(own["start"])!, title: own["title"] as? String), .sent, nil, now: 0))
            }
            w.lastfm.history.value = (f.input["fetched"] as! [JSON]).map { (Int(number($0["ts"])!), $0["title"] as! String, $0["artist"] as! String) }
            w.lastfm.historyFails.value = f.input["fetch_fails"] as! Bool
            let got: Any
            switch try await w.engine().updateHistory(minGap: ScrobbleEngine.historyGap) {
            case .notYet: got = NSNull()
            case .failed: got = ["error": true]
            case .updated(let r): got = ["rows": r.rows, "new": r.new, "late": r.late, "baseline": r.baseline]
            }
            #expect(same(got, f.expected["result"]), "\(f.name): \(got)")
            let rows = try w.db.json(["ts", "title", "artist", "first_seen", "baseline", "late"], "lf ORDER BY ts,title,artist")
            #expect(same(rows, f.expected["history_after"]), "\(f.name): \(rows)")
        }
    }

    @Test func signatures() throws {
        for f in try Fixture.load("send", "sign") {
            #expect(Signing.apiSig(f.input["params"] as! [String: String], secret: f.input["secret"] as! String) == f.expected["api_sig"] as? String)
        }
    }

    // MARK: counts

    /// The Python text speaks of the copied Mac log, which this engine does not have.
    static let notCovered = "the Mac log does not cover this period, cannot subtract Mac plays"

    @Test func pipelines() throws {
        let cases = try Fixture.load("counts", "pipeline")
        #expect(cases.count >= 34)
        for f in cases {
            let w = try World(), now = number(f.input["now"])!
            for at in f.input["snapshots"] as! [NSNumber] { try w.db.run("INSERT INTO lib_snap VALUES(?,1,0,NULL)", [at.doubleValue]) }
            for c in f.input["count_changes"] as! [JSON] {
                let pid = c["pid"] as? String, snap = number(c["snap_at"]), played = number(c["played"])
                try w.db.run("INSERT INTO count_change VALUES(?,?,?,?,?,?,?,'',?,?,?)",
                             [pid, snap, number(c["prev_snap_at"]), c["name"] as? String, c["artist"] as? String, c["album"] as? String,
                              number(c["dur"]), c["count_before"] as? Int, c["count_after"] as? Int, played])
                if c["moved"] as! Bool { try w.db.run("INSERT INTO lib_change(pid,played,seen_at) VALUES(?,?,?)", [pid, played, snap]) }
            }
            try Self.addHistory(w, f.input["lastfm_history"] as! [JSON])
            if let at = number(f.input["begin_at"]) { try w.db.run("INSERT INTO snap_done VALUES(?,NULL,0,'begin',0,NULL)", [at]) }
            for r in f.input["ledger_before"] as! [JSON] {
                #expect(try Self.add(w, r["source"] as! String, r["play"] as! JSON, r["status"] as! String, r["reason"] as? String, now))
            }
            let events = (f.input["events"] as! [JSON]).map { e in
                MusicEvent(at: number(e["at"])!, kind: e["event"] as? String, state: e["state"] as? String, name: e["name"] as? String,
                           artist: e["artist"] as? String, album: e["album"] as? String, totalMs: number(e["total_ms"]),
                           pid: e["pid"] as? String, lastAlive: number(e["last_alive"]), boot: number(e["boot"]))
            }
            let pipeline = Pipeline(db: w.db, listener: Listener(events: events, alive: number(f.input["listener_alive"]), now: now),
                                    holdsEstimates: false)
            #expect(try pipeline.addMac() == f.expected["mac_added"] as? Int, "\(f.name)")
            let r = try pipeline.addCounts()
            #expect(same(["added": r.added, "waiting": r.waiting, "warn": r.warnings] as JSON, f.expected["result"]), "\(f.name): \(r)")
            let rows = try w.db.json(["source", "ts", "title", "artist", "album", "dur", "pid", "exact", "status", "reason"],
                                     "scrobbles ORDER BY source,ts,title,pid").map { row in
                row.merging(["reason": (row["reason"] as? String)?.replacingOccurrences(of: Pipeline.notCovered, with: Self.notCovered)
                             ?? NSNull()]) { $1 }
            }
            #expect(same(rows, f.expected["rows"]), "\(f.name): \(rows)")
            let done = try w.db.json(["snap_at", "prev_snap_at", "basis", "added", "note"], "snap_done ORDER BY snap_at")
            #expect(same(done, f.expected["snap_done"]), "\(f.name): \(done)")
            let spent = try w.db.json(["start", "pid", "snap_at"], "mac_spent ORDER BY start")
            #expect(same(spent, f.expected["mac_spent"]), "\(f.name): \(spent)")
        }
    }

    /// The same cases as in LastestCounts, but with the state going through the database between the steps.
    @Test func snapshotsThroughTheDatabase() async throws {
        let cases = try Fixture.load("counts", "snapshot_diff")
        #expect(cases.count >= 8)
        for f in cases {
            let w = try World()
            let store = LibraryStore(db: w.db)
            for (step, expected) in zip(f.input["steps"] as! [JSON], f.expected["steps"] as! [JSON]) {
                let at = number(step["at"])!
                w.library.error.value = step["music_running"] as? Bool == false ? .musicNotOpen
                    : step["same"] as? Bool == false ? .libraryChanged : (step["error"] as? String).map { .scriptFailed($0) }
                w.library.tracks.value = (step["tracks"] as? [JSON] ?? []).map {
                    LibraryTrack(pid: $0["pid"] as! String, name: $0["name"] as? String, artist: $0["artist"] as? String,
                                 album: $0["album"] as? String, dur: number($0["dur"]), count: $0["count"] as? Int ?? 0,
                                 played: number($0["played"]), cloud: $0["cloud"] as? String)
                }
                let state = try store.load()
                let (outcome, next) = await state.snapshot(now: at, reader: w.library)
                switch outcome {
                case .taken(let diff): try store.save(diff, at: at, from: state, to: next)
                case .failed(let why): try store.saveFailure(why, at: at)
                default: break
                }
                let changes = try w.db.rows("SELECT pid,count_before,count_after,played,prev_snap_at FROM count_change WHERE snap_at=? ORDER BY pid", [at]) {
                    [$0.text(0) as Any? ?? NSNull(), $0.int(1) as Any? ?? NSNull(), $0.int(2)!, $0.double(3) as Any? ?? NSNull(), $0.double(4)!]
                }
                let want = (expected["count_changes"] as! [JSON]).map { c in
                    ["pid", "count_before", "count_after", "played", "prev_snap_at"].map { c[$0] ?? NSNull() }
                }
                #expect(same(changes, want), "\(f.name): \(changes)")
                let moved = try w.db.rows("SELECT pid FROM lib_change WHERE seen_at=? ORDER BY pid", [at]) { $0.text(0)! }
                #expect(moved == (expected["moved_pids"] as! [String]).sorted(), "\(f.name)")
            }
        }
    }
}

extension ScrobbleEngine {
    /// Python's open_held: also the plays that are on Last.fm already.
    func allOpenHeld() throws -> [Int64] {
        try plays(database(), "status='held' AND ts>?", [clock() - Ledger.maxAge], "ts").map(\.id)
    }
}
