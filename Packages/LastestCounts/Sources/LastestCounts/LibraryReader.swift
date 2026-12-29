import Foundation

/// One track as the Music library has it.
public struct LibraryTrack: Hashable, Codable, Sendable {
    public var pid: String
    public var name: String?
    public var artist: String?
    public var album: String?
    public var dur: Double?
    public var count: Int
    public var played: Double?
    public var cloud: String?

    public init(pid: String, name: String?, artist: String?, album: String?, dur: Double?, count: Int, played: Double?,
                cloud: String?) {
        self.pid = pid
        self.name = name
        self.artist = artist
        self.album = album
        self.dur = dur
        self.count = count
        self.played = played
        self.cloud = cloud
    }
}

public enum LibraryReadError: Error, Equatable, CustomStringConvertible {
    case musicNotOpen
    case libraryChanged
    case scriptFailed(String)
    case unreadable(String)
    case timedOut(seconds: Double)

    public var description: String {
        switch self {
        case .musicNotOpen: "Music is not open"
        case .libraryChanged: "library changed during the read, trying again next run"
        case .scriptFailed(let message): message
        case .unreadable(let detail): "could not read the answer from Music: \(detail)"
        case .timedOut(let seconds): "Music did not answer within \(Int(seconds)) seconds"
        }
    }
}

public protocol LibraryReading: Sendable {
    func read() async throws -> [LibraryTrack]
}

/// Reads the whole library through osascript. The first read makes macOS ask for permission to control Music.
public struct LibraryReader: LibraryReading {
    private let runner: any CommandRunning
    private let timeout: Double

    public init(timeout: Double = 180) {
        self.init(timeout: timeout, runner: SystemCommandRunner())
    }

    init(timeout: Double = 180, runner: any CommandRunning) {
        self.timeout = timeout
        self.runner = runner
    }

    public func read() async throws -> [LibraryTrack] {
        // Checked outside the script, because the script would open Music. Music in another account does not count.
        guard try await runner.run("/usr/bin/pgrep", ["-U", String(getuid()), "-x", "Music"], timeout: 10).status == 0 else {
            throw LibraryReadError.musicNotOpen
        }
        let result = try await runner.run("/usr/bin/osascript", ["-l", "JavaScript", "-e", LibraryScript.source],
                                          timeout: timeout)
        guard result.status == 0 else {
            let message = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LibraryReadError.scriptFailed(String(message.prefix(200)))
        }
        return try Self.parse(result.stdout)
    }

    /// The script answers with one list per field.
    private struct Columns: Decodable {
        let same: Bool
        let pid: [String]
        let name, artist, album, cloud: [String?]
        let dur, played: [Double?]
        let count: [Int?]
    }

    static func parse(_ data: Data) throws -> [LibraryTrack] {
        let columns: Columns
        do {
            columns = try JSONDecoder().decode(Columns.self, from: data)
        } catch {
            throw LibraryReadError.unreadable("\(error)".prefix(200).description)
        }
        // The lists come from separate calls: if a track was added or removed in between, they no longer line up,
        // and one track would get the count of another
        let lengths = Set([columns.pid.count, columns.name.count, columns.artist.count, columns.album.count,
                           columns.dur.count, columns.count.count, columns.played.count, columns.cloud.count])
        guard columns.same, lengths.count == 1 else { throw LibraryReadError.libraryChanged }
        return columns.pid.indices.map { i in
            LibraryTrack(pid: columns.pid[i], name: columns.name[i], artist: columns.artist[i], album: columns.album[i],
                         dur: columns.dur[i], count: columns.count[i] ?? 0, played: columns.played[i],
                         cloud: columns.cloud[i])
        }
    }
}
