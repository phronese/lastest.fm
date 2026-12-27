import Foundation
import LastestCounts
import LastfmClient

/// Plays the outside world for one engine: the clock, Last.fm and the Music library, as they were during a recorded run.
///
/// The Python engine looked at the clock separately for each part of a run. The engine asks for the time without saying
/// why, so the clock moves on to the next part when the engine touches what ends the current one.
///
/// Nothing here can reach the network.
final class Stage: Transport, LibraryReading, @unchecked Sendable {
    struct Post: Hashable { var ts: Int, title: String, artist: String, duration: Double }
    private enum Part { case fetch, snapshot, listen, send }

    private let lock = NSLock()
    private let recording: Recording
    private let closedLoop: Bool
    private let prompt: Double?
    private var run = RecordedRun(end: 0, listened: 0)
    private var part = Part.fetch
    private var fetched = false
    private var read = false
    private var posted: [(post: Post, at: Double)] = []
    private var surprises: [String] = []

    /// - closedLoop: scrobbles that Python sent only show up in the history once this engine has sent them too.
    /// - prompt: other scrobbles show up this many seconds after they started, instead of when Python first saw them.
    init(_ recording: Recording, closedLoop: Bool, prompt: Double?) {
        self.recording = recording
        self.closedLoop = closedLoop
        self.prompt = prompt
    }

    var now: Double { lock.withLock { time } }
    var posts: [(post: Post, at: Double)] { lock.withLock { posted } }

    private var time: Double {
        switch part {
        case .fetch: run.fetch ?? run.snapshot ?? run.listened
        case .snapshot: run.snapshot ?? run.listened
        case .listen: run.listened
        case .send: run.sent ?? run.listened + 0.05
        }
    }

    func begin(_ run: RecordedRun) {
        lock.withLock { (self.run, part, fetched, read) = (run, run.fetch == nil ? .snapshot : .fetch, false, false) }
    }

    /// What the engine did differently from Python in the run that just ended.
    func finish() -> [String] {
        lock.withLock {
            if run.fetch != nil && !fetched { surprises.append("did not fetch the history, Python did") }
            if run.snapshot != nil && !read && run.snapshot! >= recording.countingBegan {
                surprises.append("did not read the library, Python did")
            }
            defer { surprises = [] }
            return surprises
        }
    }

    /// The engine asks this between the counting and the sending. Last.fm.app is taken to be closed.
    func appRunning() -> Bool {
        lock.withLock { part = .send }
        return false
    }

    func read() async throws -> [LibraryTrack] {
        let snapshot: Double? = try lock.withLock {
            read = true
            defer { part = .listen }
            // Python counted nothing before this moment
            guard let at = run.snapshot, at >= recording.countingBegan else {
                if run.end >= recording.countingBegan { surprises.append("read the library, Python did not") }
                return nil
            }
            if run.snapshotFailed { throw LibraryReadError.scriptFailed("recorded failure") }
            return at
        }
        guard let snapshot else { throw LibraryReadError.musicNotOpen }
        return recording.library(at: snapshot)
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try lock.withLock { request.method == "GET" ? try history(request) : try accept(request) }
    }

    private func history(_ request: HTTPRequest) throws -> HTTPResponse {
        let now = time
        if part != .send {
            fetched = true
            if run.fetch == nil { surprises.append("fetched the history, Python did not") }
            part = .snapshot
            if run.fetchFailed { throw URLError(.notConnectedToInternet) }
        }
        let from = Int(Self.form(request.url.query(percentEncoded: true) ?? "")["from"] ?? "") ?? 0
        var tracks: [[String: Any]] = []
        func add(_ ts: Int, _ title: String, _ artist: String) {
            guard ts >= from else { return }
            tracks.append(["name": title, "artist": ["#text": artist], "date": ["uts": String(ts)]])
        }
        for row in recording.history {
            if closedLoop && row.own { continue }
            guard row.firstSeen <= now || !row.own && prompt.map({ Double(row.ts) + $0 <= now }) ?? false else { continue }
            add(row.ts, row.title, row.artist)
        }
        if closedLoop { for p in posted { add(p.post.ts, p.post.title, p.post.artist) } }
        return try Self.answer(["recenttracks": ["track": tracks, "@attr": ["totalPages": "1"]]])
    }

    private func accept(_ request: HTTPRequest) throws -> HTTPResponse {
        let form = Self.form(String(decoding: request.body ?? Data(), as: UTF8.self))
        guard form["method"] == "track.scrobble" else { throw RequestRefused("not a scrobble") }
        var items: [[String: Any]] = []
        while let title = form["track[\(items.count)]"], let ts = form["timestamp[\(items.count)]"].flatMap(Int.init) {
            posted.append((Post(ts: ts, title: title, artist: form["artist[\(items.count)]"] ?? "",
                                duration: Double(form["duration[\(items.count)]"] ?? "") ?? 0), time))
            items.append(["timestamp": String(ts), "ignoredMessage": ["code": "0", "#text": ""]])
        }
        return try Self.answer(["scrobbles": ["scrobble": items, "@attr": ["accepted": items.count, "ignored": 0]]])
    }

    private static func answer(_ json: [String: Any]) throws -> HTTPResponse {
        HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: json))
    }

    private static func form(_ text: String) -> [String: String] {
        Dictionary(text.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map {
                $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }) { $1 }
    }
}
