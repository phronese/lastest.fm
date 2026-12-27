import Foundation
@testable import LastfmClient

/// Answers from a script; never touches the network.
final class FakeTransport: Transport, @unchecked Sendable {
    typealias Answer = @Sendable (HTTPRequest) throws -> HTTPResponse
    private let lock = NSLock()
    private var answers: [Answer]
    private var seen: [HTTPRequest] = []

    init(_ answers: [Answer]) { self.answers = answers }
    var requests: [HTTPRequest] { lock.withLock { seen } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try next(request)(request)
    }

    private func next(_ request: HTTPRequest) -> Answer {
        lock.lock()
        defer { lock.unlock() }
        seen.append(request)
        if answers.isEmpty { return fail(.unknown) }
        return answers.removeFirst()
    }
}

func reply(_ json: String, status: Int = 200) -> FakeTransport.Answer {
    { _ in HTTPResponse(status: status, body: Data(json.utf8)) }
}

func fail(_ code: URLError.Code) -> FakeTransport.Answer {
    { _ in throw URLError(code) }
}

func decodeForm(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding! }
        out[parts[0]] = parts[1]
    }
    return out
}

let acceptAll: FakeTransport.Answer = { request in
    let params = decodeForm(String(decoding: request.body!, as: UTF8.self))
    let count = params.keys.filter { $0.hasPrefix("track[") }.count
    let item = ##"{"ignoredMessage":{"code":"0","#text":""}}"##
    let items = Array(repeating: item, count: count).joined(separator: ",")
    let json = #"{"scrobbles":{"scrobble":[\#(items)],"@attr":{"accepted":\#(count),"ignored":0}}}"#
    return HTTPResponse(status: 200, body: Data(json.utf8))
}
