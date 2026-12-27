import Foundation
import Testing
@testable import LastfmClient

private func client(_ answers: [FakeTransport.Answer], sessionKey: String? = "sk") -> (LastfmClient, FakeTransport) {
    let t = FakeTransport(answers)
    return (LastfmClient(apiKey: "key", secret: "secret", sessionKey: sessionKey, transport: t), t)
}

private let one = Scrobble(artist: "Band", track: "Song", timestamp: 1_800_000_000)

private func page(_ tracks: String, _ pages: Int) -> FakeTransport.Answer {
    reply(#"{"recenttracks":{"track":\#(tracks),"@attr":{"totalPages":"\#(pages)"}}}"#)
}

private func dated(_ title: String, _ ts: Int) -> String {
    ##"{"name":"\##(title)","artist":{"#text":"Band"},"date":{"uts":"\##(ts)"}}"##
}

private func scrobbleError(_ answer: @escaping FakeTransport.Answer) async -> LastfmError? {
    do throws(LastfmError) {
        _ = try await client([answer]).0.scrobble([one])
        return nil
    } catch { return error }
}

struct ScrobbleTests {
    @Test(arguments: [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost])
    func failureBeforeSending(_ code: URLError.Code) async {
        let e = await scrobbleError(fail(code))
        guard case .notDelivered = e else { Issue.record("\(String(describing: e))"); return }
        #expect(e?.nothingStored == true)
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse,
                      .secureConnectionFailed, .unknown])
    func failureAfterSending(_ code: URLError.Code) async {
        let e = await scrobbleError(fail(code))
        guard case .outcomeUnknown = e else { Issue.record("\(String(describing: e))"); return }
        #expect(e?.nothingStored == false)
    }

    @Test func aRefusedRequestWasNeverPosted() async {
        let error = await scrobbleError { _ in throw RequestRefused("no more today") }
        #expect(error == .invalidRequest("no more today"))
        #expect(error?.nothingStored == true)
    }

    @Test func foreignErrorIsUnknown() {
        struct Odd: Error {}
        #expect(LastfmClient.transportError(Odd()) == .outcomeUnknown("request failed (Odd)"))
        #expect(LastfmClient.transportError(CancellationError()).nothingStored == false)
    }

    @Test(arguments: [
        #"{"scrobbles":{"scrobble":{"ignoredMessage":{"code":"0"},"timestamp":"1"},"@attr":{"accepted":1,"ignored":0}}}"#,
        #"{"scrobbles":{"scrobble":{"ignoredMessage":{"code":"1"}},"@attr":{"accepted":1,"ignored":0}}}"#,
        #"{"scrobbles":{"scrobble":{},"@attr":{"accepted":1,"ignored":0}}}"#,
        #"{"error":"nonsense"}"#, "[]", "",
    ])
    func doubtfulAnswers(_ json: String) async {
        let e = await scrobbleError(reply(json))
        guard case .outcomeUnknown = e else { Issue.record("\(json): \(String(describing: e))"); return }
    }

    /// "The owner of this API key must have an active Pro subscription to call this method"
    @Test func aKeyWithoutProRefusesTheWholeRequest() async {
        let error = await scrobbleError(reply(#"{"error":33,"message":"x"}"#, status: 403))
        #expect(error == .authentication(code: 33) && error?.nothingStored == true)
        #expect(error?.description.contains("Pro subscription") == true)
    }

    @Test func batchLimitsAndSessionKeySendNothing() async {
        for (batch, key) in [([], "sk"), (Array(repeating: one, count: 51), "sk"), ([one], nil)] as [([Scrobble], String?)] {
            let (c, t) = client([acceptAll], sessionKey: key)
            await #expect(throws: LastfmError.self) { try await c.scrobble(batch) }
            #expect(t.requests.isEmpty)
        }
    }

    @Test func oneRequestOnlyAfterAFailure() async {
        let (c, t) = client([fail(.timedOut), acceptAll])
        await #expect(throws: LastfmError.self) { try await c.scrobble([one]) }
        #expect(t.requests.count == 1)
    }

    @Test func formEncodingRoundTrips() async throws {
        let odd = Scrobble(artist: "Beyoncé & Jay=Z + 100%", track: "a b;c?#\n日本", timestamp: 1, album: "", duration: 0)
        let (c, t) = client([acceptAll])
        _ = try await c.scrobble([odd])
        let body = String(decoding: t.requests[0].body!, as: UTF8.self)
        let params = decodeForm(body)
        #expect(params["artist[0]"] == odd.artist)
        #expect(params["track[0]"] == odd.track)
        #expect(params["album[0]"] == nil)
        #expect(params["duration[0]"] == nil)
        #expect(params["api_sig"] == Signing.apiSig(params, secret: "secret"))
    }
}

struct HistoryTests {
    @Test func readsEveryPageAndSkipsNowPlaying() async throws {
        let playing = ##"{"name":"Now","artist":{"#text":"Band"},"@attr":{"nowplaying":"true"}}"##
        let (c, t) = client([page("[\(playing),\(dated("A", 20))]", 2), page(dated("B", 10), 2)])
        let got = try await c.recentTracks(user: "someone", from: 5, to: 30)
        #expect(got == [HistoryTrack(timestamp: 20, title: "A", artist: "Band"),
                        HistoryTrack(timestamp: 10, title: "B", artist: "Band")])
        let queries = t.requests.map { decodeForm($0.url.query(percentEncoded: true)!) }
        #expect(queries.map { $0["page"] } == ["1", "2"])
        #expect(queries[0] == ["method": "user.getrecenttracks", "user": "someone", "api_key": "key",
                               "format": "json", "limit": "200", "page": "1", "from": "5", "to": "30"])
        #expect(t.requests.allSatisfy { $0.method == "GET" && $0.body == nil })
    }

    @Test func emptyHistory() async throws {
        let (c, t) = client([page("[]", 0)])
        #expect(try await c.recentTracks(user: "u", from: 0).isEmpty)
        #expect(t.requests.count == 1)
    }

    @Test func aFailedPageFailsTheWholeCall() async {
        for bad in [fail(.timedOut), reply("{}"), reply(#"{"error":8,"message":"x"}"#), reply("<html>", status: 503),
                    reply(#"{"recenttracks":{}}"#)] {
            let (c, _) = client([page(dated("A", 1), 2), bad])
            await #expect(throws: LastfmError.self) { try await c.recentTracks(user: "u", from: 0) }
        }
    }
}

struct LoginTests {
    @Test func tokenURLAndSession() async throws {
        let (c, t) = client([reply(#"{"token":"tok"}"#), reply(#"{"session":{"name":"n","key":"k"}}"#)],
                            sessionKey: nil)
        let token = try await c.getToken()
        #expect(c.authorizationURL(token: token).absoluteString
                == "https://www.last.fm/api/auth/?api_key=key&token=tok")
        let session = try await c.getSession(token: token)
        #expect(session == Session(name: "n", key: "k"))
        #expect(!session.description.contains("key: k"))
        let sent = t.requests.map { decodeForm(String(decoding: $0.body!, as: UTF8.self)) }
        #expect(sent.map { $0["method"] } == ["auth.getToken", "auth.getSession"])
        for p in sent {
            #expect(p["api_sig"] == Signing.apiSig(p, secret: "secret"))
            #expect(p["format"] == "json")
        }
    }

    @Test func notApprovedAndFatal() async {
        let (c, _) = client([reply(#"{"error":14,"message":"not authorized"}"#, status: 403),
                             reply(#"{"error":9,"message":"x"}"#, status: 403)])
        do throws(LastfmError) {
            _ = try await c.getSession(token: "t")
            Issue.record("expected an error")
        } catch {
            #expect(error.isTokenNotApproved)
        }
        await #expect(throws: LastfmError.authentication(code: 9)) { try await c.getSession(token: "t") }
    }
}

struct SubscriberTests {
    @Test(arguments: [(#""1""#, true), ("1", true), (#""0""#, false), ("0", false)] as [(String, Bool)])
    func readsTheField(_ value: String, _ expected: Bool) async throws {
        let (c, t) = client([reply(#"{"user":{"name":"RJ","subscriber":\#(value)}}"#)])
        #expect(try await c.isSubscriber(user: "RJ") == expected)
        #expect(decodeForm(t.requests[0].url.query()!)["method"] == "user.getinfo")
    }

    @Test(arguments: [#"{"user":{"name":"RJ"}}"#, #"{"user":{"subscriber":"maybe"}}"#, "{}"])
    func anUnclearAnswerIsNil(_ body: String) async throws {
        #expect(try await client([reply(body)]).0.isSubscriber(user: "RJ") == nil)
    }
}
