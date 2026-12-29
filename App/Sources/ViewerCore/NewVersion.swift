import Foundation

/// Asks GitHub whether there is a newer release. It downloads and installs nothing.
public struct NewVersion: Equatable, Sendable {
    public var number: String
    /// The page of the release, where the download is.
    public var page: URL

    public init(number: String, page: URL) {
        self.number = number
        self.page = page
    }

    public static let latest = URL(string: "https://api.github.com/repos/phronese/lastest.fm/releases/latest")!
    static let releases = "https://github.com/phronese/lastest.fm/releases/"

    /// The release in GitHub's answer, if it is newer than `current`. Anything unexpected counts as nothing new.
    public static func read(_ answer: Data, current: String) -> NewVersion? {
        struct Release: Decodable {
            var tag_name: String
            var html_url: String
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: answer) else { return nil }
        let number = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        // Only a page of this project is ever opened, whatever the answer says
        guard release.html_url.hasPrefix(releases), let page = URL(string: release.html_url),
              let new = parts(number), let old = parts(current), old.lexicographicallyPrecedes(new) else { return nil }
        return NewVersion(number: number, page: page)
    }

    /// "0.1.0" as numbers, always four, because a small fix can add one: "0.1.3.1". nil for anything else.
    private static func parts(_ version: String) -> [Int]? {
        let texts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = texts.compactMap { UInt32($0).map(Int.init) }
        guard numbers.count == texts.count, (1...4).contains(numbers.count) else { return nil }
        return numbers + Array(repeating: 0, count: 4 - numbers.count)
    }

    public static func fetch(current: String) async -> NewVersion? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(from: latest),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return read(data, current: current)
    }
}
