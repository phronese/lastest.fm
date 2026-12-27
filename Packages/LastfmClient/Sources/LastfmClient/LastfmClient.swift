import Foundation

/// The Last.fm calls this app needs. It never retries: the engine decides what happens after an error.
public struct LastfmClient: Sendable {
    public static let api = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    public static let timeout: TimeInterval = 30
    /// Most scrobbles in one `track.scrobble` request.
    public static let maxBatch = 50
    static let pageSize = 200

    private let apiKey: String
    private let secret: String
    private let sessionKey: String?
    private let transport: any Transport

    public init(apiKey: String, secret: String, sessionKey: String? = nil,
                transport: any Transport = URLSessionTransport()) {
        self.apiKey = apiKey
        self.secret = secret
        self.sessionKey = sessionKey
        self.transport = transport
    }

    // MARK: - Scrobbling

    /// Posts one batch of at most 50. Mark the rows as sending, and save that, before calling this.
    /// Returns only for a complete answer that matches the batch; anything doubtful throws `outcomeUnknown`.
    public func scrobble(_ batch: [Scrobble]) async throws(LastfmError) -> ScrobbleResult {
        guard (1...Self.maxBatch).contains(batch.count) else {
            throw .invalidRequest("a batch holds 1 to \(Self.maxBatch) scrobbles, not \(batch.count)")
        }
        guard let sessionKey, !sessionKey.isEmpty else { throw .invalidRequest("no session key") }
        var params = ["method": "track.scrobble", "sk": sessionKey]
        for (i, s) in batch.enumerated() {
            params["artist[\(i)]"] = s.artist
            params["track[\(i)]"] = s.track
            params["timestamp[\(i)]"] = String(s.timestamp)
            params["chosenByUser[\(i)]"] = "1"
            if let album = s.album, !album.isEmpty { params["album[\(i)]"] = album }
            if let d = s.duration, d != 0, let whole = Int(exactly: d.rounded(.towardZero)) {
                params["duration[\(i)]"] = String(whole)
            }
        }

        let response: HTTPResponse
        do {
            response = try await transport.send(signedPost(params))
        } catch {
            throw Self.transportError(error)
        }
        let status = response.status
        if status >= 500 { throw .outcomeUnknown("HTTP \(status)") }
        guard let data = Self.object(response.body) else {
            throw .outcomeUnknown("unreadable answer (HTTP \(status))")
        }
        if let raw = data["error"] {
            guard let code = Self.int(raw) else { throw .outcomeUnknown("unreadable answer (HTTP \(status))") }
            if LastfmError.authMessages[code] != nil { throw .authentication(code: code) }
            if code == LastfmError.rateLimitCode { throw .rateLimited }
            throw .outcomeUnknown("Last.fm error \(code)")
        }
        if status != 200 { throw .outcomeUnknown("HTTP \(status)") }
        guard let result = Self.result(data, batch) else {
            throw .outcomeUnknown("incomplete or unexpected answer")
        }
        return result
    }

    /// nil for anything that is not a complete answer to exactly this batch.
    private static func result(_ data: [String: Any], _ batch: [Scrobble]) -> ScrobbleResult? {
        guard let scrobbles = data["scrobbles"] as? [String: Any],
              let items = list(scrobbles["scrobble"]),
              let attr = scrobbles["@attr"] as? [String: Any],
              let accepted = int(attr["accepted"]), let ignored = int(attr["ignored"]),
              items.count == batch.count, accepted + ignored == batch.count
        else { return nil }
        var out: [ScrobbleResult.Item] = []
        for (item, scrobble) in zip(items, batch) {
            // An echoed timestamp that differs means the answer is out of order.
            if let echoed = item["timestamp"], int(echoed) != scrobble.timestamp { return nil }
            guard let message = item["ignoredMessage"] as? [String: Any], let code = int(message["code"])
            else { return nil }
            out.append(.init(scrobble: scrobble, code: code, message: message["#text"] as? String ?? ""))
        }
        let result = ScrobbleResult(items: out)
        return result.accepted == accepted ? result : nil
    }

    // MARK: - History

    /// All scrobbles of `user` between `from` and `to` (Unix seconds), every page. The track playing now is left out.
    /// Any failed page fails the whole call: a partial history must not pass for a fresh one.
    public func recentTracks(user: String, from: Int, to: Int? = nil) async throws(LastfmError) -> [HistoryTrack] {
        var out: [HistoryTrack] = []
        var page = 1
        while true {
            var params = ["method": "user.getrecenttracks", "user": user, "api_key": apiKey, "format": "json",
                          "limit": String(Self.pageSize), "page": String(page), "from": String(from)]
            if let to { params["to"] = String(to) }
            let url = URL(string: Self.api.absoluteString + "?" + Signing.formEncode(params))!
            let data = try await read(HTTPRequest(url: url, method: "GET", timeout: Self.timeout))
            let bad = LastfmError.badResponse("unexpected history answer")
            guard let recent = data["recenttracks"] as? [String: Any],
                  let tracks = Self.list(recent["track"]),
                  let attr = recent["@attr"] as? [String: Any],
                  let pages = Self.int(attr["totalPages"])
            else { throw bad }
            for t in tracks {
                guard let date = t["date"] else { continue }  // now playing
                guard let uts = Self.int((date as? [String: Any])?["uts"]),
                      let title = t["name"] as? String,
                      let artist = (t["artist"] as? [String: Any])?["#text"] as? String
                else { throw bad }
                out.append(HistoryTrack(timestamp: uts, title: title, artist: artist))
            }
            if page >= pages { return out }
            page += 1
        }
    }

    // MARK: - Login

    /// Step 1: a token for the user to approve in the browser.
    public func getToken() async throws(LastfmError) -> String {
        let data = try await read(signedPost(["method": "auth.getToken"]))
        guard let token = data["token"] as? String, !token.isEmpty else { throw .badResponse("no token in the answer") }
        return token
    }

    /// Step 2: open this page so the user can allow access.
    public func authorizationURL(token: String) -> URL {
        URL(string: "https://www.last.fm/api/auth/?" + Signing.formEncode(["api_key": apiKey, "token": token]))!
    }

    /// Step 3: after approval. Throws an error with `isTokenNotApproved` until then.
    public func getSession(token: String) async throws(LastfmError) -> Session {
        let data = try await read(signedPost(["method": "auth.getSession", "token": token]))
        guard let session = data["session"] as? [String: Any],
              let name = session["name"] as? String,
              let key = session["key"] as? String, !key.isEmpty
        else { throw .badResponse("no session in the answer") }
        return Session(name: name, key: key)
    }

    /// Whether this user pays for Last.fm Pro. nil when the answer does not say. The documentation of user.getInfo shows
    /// the field as `<subscriber>1</subscriber>`.
    public func isSubscriber(user: String) async throws(LastfmError) -> Bool? {
        let params = ["method": "user.getinfo", "user": user, "api_key": apiKey, "format": "json"]
        let url = URL(string: Self.api.absoluteString + "?" + Signing.formEncode(params))!
        let data = try await read(HTTPRequest(url: url, method: "GET", timeout: Self.timeout))
        return Self.int((data["user"] as? [String: Any])?["subscriber"]).map { $0 > 0 }
    }

    // MARK: - Shared

    private func signedPost(_ params: [String: String]) -> HTTPRequest {
        var all = params
        all["api_key"] = apiKey
        all["api_sig"] = Signing.apiSig(all, secret: secret)
        all["format"] = "json"
        return HTTPRequest(url: Self.api, method: "POST", body: Data(Signing.formEncode(all).utf8),
                           timeout: Self.timeout)
    }

    /// For calls that store nothing.
    private func read(_ request: HTTPRequest) async throws(LastfmError) -> [String: Any] {
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch {
            throw Self.transportError(error)
        }
        if response.status >= 500 { throw .badResponse("HTTP \(response.status)") }
        guard let data = Self.object(response.body) else {
            throw .badResponse("unreadable answer (HTTP \(response.status))")
        }
        if let raw = data["error"] {
            guard let code = Self.int(raw) else { throw .badResponse("unreadable error code") }
            if LastfmError.authMessages[code] != nil { throw .authentication(code: code) }
            if code == LastfmError.rateLimitCode { throw .rateLimited }
            throw .api(code: code, message: data["message"] as? String ?? "")
        }
        if response.status != 200 { throw .badResponse("HTTP \(response.status)") }
        return data
    }

    /// Only failures that happen before anything is sent count as not delivered. Everything else, including
    /// timeouts, dropped connections, cancellation and errors of unknown type, may have reached Last.fm.
    static func transportError(_ error: any Error) -> LastfmError {
        if let refused = error as? RequestRefused { return .invalidRequest(refused.reason) }
        // Only the code is kept: the error itself can quote the URL, which holds the API key.
        guard let code = (error as? URLError)?.code else {
            return .outcomeUnknown("request failed (\(type(of: error)))")
        }
        let why = "request failed (URLError \(code.rawValue))"
        switch code {
        case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed,
             .internationalRoamingOff, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return .notDelivered(why)
        default:
            return .outcomeUnknown(why)
        }
    }

    private static func object(_ body: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// Last.fm writes numbers both as numbers and as strings.
    private static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return Int(exactly: n.doubleValue.rounded(.towardZero)) }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    /// Last.fm sends a single item as an object instead of a list.
    private static func list(_ value: Any?) -> [[String: Any]]? {
        if let one = value as? [String: Any] { return [one] }
        return value as? [[String: Any]]
    }
}
