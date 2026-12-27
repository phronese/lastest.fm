import Foundation
import Testing
@testable import LastfmClient

/// The signature and request parts of Fixtures/send, plus how each recorded answer is classified.
struct FixtureTests {
    static let folder = URL(fileURLWithPath: #filePath)
        .appendingPathComponent("../../../../../Fixtures/send").standardizedFileURL

    static func cases(_ kind: String) throws -> [(String, [String: Any], [String: Any])] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }.sorted()
            .compactMap { file in
                let data = try Data(contentsOf: folder.appendingPathComponent(file))
                let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let input = try #require(json["input"] as? [String: Any])
                guard input["kind"] as? String == kind else { return nil }
                return (file, input, try #require(json["expected"] as? [String: Any]))
            }
    }

    @Test func signatures() throws {
        let all = try Self.cases("sign")
        #expect(!all.isEmpty)
        for (file, input, expected) in all {
            let params = try #require(input["params"] as? [String: String])
            let secret = try #require(input["secret"] as? String)
            let base = try #require(expected["signature_base"] as? String)
            #expect(Signing.signatureBase(params) + "{secret}" == base, "\(file)")
            #expect(Signing.apiSig(params, secret: secret) == expected["api_sig"] as? String, "\(file)")
        }
    }

    /// The ledger rows of a case, with `{bulk: n}` entries written out.
    static func rows(_ input: [String: Any]) throws -> [[String: Any]] {
        try (input["ledger_rows"] as! [[String: Any]]).flatMap { row -> [[String: Any]] in
            guard let n = row["bulk"] as? Int else { return [row] }
            let ago = try #require(row["ago"] as? Int)
            return (0..<n).map { i in
                ["ts": 1_800_000_000 - ago - n + i, "title": "\(row["title"]!) \(i)", "artist": "Band",
                 "album": "Record", "dur": 200.4, "status": row["status"]!]
            }
        }
    }

    static func scrobble(_ row: [String: Any]) -> Scrobble {
        Scrobble(artist: row["artist"] as! String, track: row["title"] as! String,
                 timestamp: (row["ts"] as! NSNumber).intValue, album: row["album"] as? String,
                 duration: (row["dur"] as? NSNumber)?.doubleValue)
    }

    @Test func requestsAndAnswers() async throws {
        var requestCount = 0, answerCount = 0
        for (file, input, expected) in try Self.cases("send") {
            let rows = try Self.rows(input)
            let keys = input["keys"] as? [String: String]
            var responses = (input["responses"] as? [[String: Any]]) ?? []
            var compactStart = 0

            for run in expected["runs"] as! [[String: Any]] {
                var sent = 0, rejected = 0, unknown = 0
                var stopped: String?, warning: String?
                var reasons: [String] = []
                let requests = run["requests"] as? [[String: Any]] ?? []
                for request in requests {
                    let keys = try #require(keys)
                    let count = try #require(request["count"] as? Int)
                    let params = request["params"] as? [String: String]
                    let batch: [Scrobble]
                    if let params {
                        batch = try (0..<count).map { i in
                            let row = try #require(rows.first {
                                $0["title"] as? String == params["track[\(i)]"]
                                    && "\(($0["ts"] as! NSNumber).intValue)" == params["timestamp[\(i)]"]
                            }, "\(file)")
                            return Self.scrobble(row)
                        }
                    } else {  // compact case: the pending rows in ledger order
                        batch = rows.filter { $0["status"] as? String == "pending" }
                            .dropFirst(compactStart).prefix(count).map(Self.scrobble)
                        #expect(batch.first?.track == request["first_track"] as? String, "\(file)")
                        #expect(batch.last?.track == request["last_track"] as? String, "\(file)")
                    }

                    let response = responses.isEmpty ? ["type": "accept_all"] : responses.removeFirst()
                    let answer: FakeTransport.Answer
                    switch response["type"] as! String {
                    case "http": answer = reply(response["body"] as! String, status: response["status"] as! Int)
                    case "exception":
                        answer = fail(response["kind"] as? String == "timeout" ? .timedOut : .networkConnectionLost)
                    case "crash": answer = fail(.unknown)
                    default: answer = acceptAll
                    }
                    let transport = FakeTransport([answer])
                    let client = LastfmClient(apiKey: keys["api_key"]!, secret: keys["shared_secret"]!,
                                              sessionKey: keys["session_key"]!, transport: transport)
                    let outcome: Result<ScrobbleResult, LastfmError>
                    do throws(LastfmError) {
                        outcome = .success(try await client.scrobble(batch))
                    } catch {
                        outcome = .failure(error)
                    }

                    let made = try #require(transport.requests.first)
                    requestCount += 1
                    #expect(made.method == "POST")
                    #expect(made.url.absoluteString == request["url"] as? String, "\(file)")
                    #expect(made.timeout == request["timeout"] as? Double, "\(file)")
                    var body = decodeForm(String(decoding: made.body!, as: UTF8.self))
                    #expect(body.removeValue(forKey: "api_key") == keys["api_key"])
                    #expect(body.removeValue(forKey: "sk") == keys["session_key"])
                    let sig = body.removeValue(forKey: "api_sig")
                    #expect(body.keys.filter { $0.hasPrefix("track[") }.count == count, "\(file)")
                    if let params {
                        #expect(body == params, "\(file)")
                        var signed = body
                        signed["api_key"] = keys["api_key"]
                        signed["sk"] = keys["session_key"]
                        #expect(Signing.signatureBase(signed) + "{secret}" == request["signature_base"] as? String,
                                "\(file)")
                        #expect(sig == request["api_sig"] as? String, "\(file)")
                    }

                    // Rows leave "pending" unless the whole request was refused.
                    let refused = switch outcome {
                    case .failure(.authentication), .failure(.rateLimited): true
                    default: false
                    }
                    if params == nil && !refused { compactStart += count }

                    if response["type"] as? String == "crash" { continue }
                    answerCount += 1
                    switch outcome {
                    case .success(let result):
                        sent += result.accepted
                        rejected += result.ignored
                        reasons += result.items.compactMap(\.rejectionReason)
                        if result.dailyLimitReached { warning = "Last.fm daily scrobble limit reached" }
                    case .failure(let error):
                        switch error {
                        case .authentication: stopped = error.description
                        case .rateLimited: warning = "Last.fm rate limit, will try again next run"
                        case .outcomeUnknown(let why):
                            unknown += count
                            warning = "\(count) scrobbles have an unknown outcome: \(why)"
                        default: Issue.record("\(file): unexpected \(error)")
                        }
                    }
                }

                // Compare with what Python did after these answers.
                guard let result = run["result"] as? [String: Any], !requests.isEmpty, result["crashed"] == nil
                else { continue }
                #expect(sent == result["sent"] as? Int, "\(file)")
                #expect(rejected == result["rejected"] as? Int, "\(file)")
                #expect(unknown == result["unknown"] as? Int, "\(file)")
                #expect(stopped == result["stopped"] as? String, "\(file)")
                var expectedWarning = result["warning"] as? String
                if expectedWarning?.hasPrefix("send cap reached") == true { expectedWarning = nil }  // engine's job
                if let w = expectedWarning, w.contains("request failed (") {  // Python type names differ
                    #expect(warning?.contains("request failed (") == true, "\(file)")
                } else {
                    #expect(warning == expectedWarning, "\(file)")
                }
                let expectedReasons = (run["rows"] as? [[String: Any]] ?? [])
                    .filter { $0["status"] as? String == "rejected" }.compactMap { $0["reason"] as? String }
                if rejected > 0, run["rows"] != nil {
                    #expect(Set(reasons).isSubset(of: Set(expectedReasons)) && !reasons.isEmpty, "\(file)")
                }
            }
        }
        // Guards against a silently empty run.
        #expect(requestCount >= 30, "\(requestCount)")
        #expect(answerCount >= 30, "\(answerCount)")
    }
}
