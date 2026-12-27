import Foundation

public struct HTTPRequest: Sendable {
    public var url: URL
    public var method: String
    /// Form encoded, nil for GET.
    public var body: Data?
    public var timeout: TimeInterval

    public init(url: URL, method: String, body: Data? = nil, timeout: TimeInterval) {
        self.url = url
        self.method = method
        self.body = body
        self.timeout = timeout
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// One request, one answer. Implementations must never retry or follow redirects: a second POST can scrobble twice.
/// Any HTTP status is an answer, not an error. Throw `URLError` for network failures.
public protocol Transport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// Thrown by a transport that refuses a request before any of it leaves. A scrobble is then certainly not stored.
public struct RequestRefused: Error, Equatable, Sendable {
    /// Shown to the user and stored, so never put a URL or a key in it.
    public var reason: String

    public init(_ reason: String) {
        self.reason = reason
    }
}

public struct URLSessionTransport: Transport {
    private let session: URLSession

    /// `timeout` bounds the whole exchange, not only the time between two packets.
    public init(configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = LastfmClient.timeout) {
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var r = URLRequest(url: request.url, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        if let body = request.body {
            r.httpBody = body
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return HTTPResponse(status: http.statusCode, body: data)
    }

    /// A followed redirect could fail with "cannot connect" after the first server already took the scrobbles.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
