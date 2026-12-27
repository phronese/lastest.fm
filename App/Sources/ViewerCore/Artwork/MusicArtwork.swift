import CoreServices
import Foundation

public enum MusicAnswer: Equatable, Sendable {
    case image(Data)
    case none        // Music does not have this track, or it has no cover
    case notRunning
    case denied      // the user does not let this app read Music
    case failed      // no answer in time, or one that makes no sense
}

public protocol MusicSource: Sendable {
    func artwork(pid: String) async -> MusicAnswer
    /// Whether the app may read Music. Never shows a question. nil when it cannot be known now.
    func mayRead() async -> Bool?
}

/// Reads covers from the Music app. It only ever asks; nothing in Music changes, and Music is never opened for it.
///
/// The question goes through osascript: NSAppleScript only works on the main thread, and a script that hangs can be
/// stopped from outside when it is a program of its own. osascript prints the image as hexadecimal text, so no
/// temporary file is needed.
public struct MusicApp: MusicSource {
    static let timeout = 10.0

    static let script = """
    on run argv
      if application "Music" is not running then return "not running"
      with timeout of 8 seconds
        tell application "Music"
          set found to (every track of library playlist 1 whose persistent ID is (item 1 of argv))
          if found is {} then return "none"
          if (count of artworks of item 1 of found) is 0 then return "none"
          return raw data of artwork 1 of item 1 of found
        end tell
      end timeout
    end run
    """

    public init() {}

    public func mayRead() async -> Bool? {
        await background { Self.permission(ask: false) }
    }

    /// Lets macOS ask the user, if it has not done so before. nil when Music is not open.
    public func askToRead() async -> Bool? {
        await background { Self.permission(ask: true) }
    }

    public func artwork(pid: String) async -> MusicAnswer {
        await background {
            // The first time, macOS asks the user here, and this waits for the answer. The script has a time limit,
            // so the question must not come from there.
            switch Self.permission(ask: true) {
            case true?: Self.run(pid)
            case false?: .denied
            case nil: .notRunning
            }
        }
    }

    /// These calls block, so they stay away from the threads that Swift concurrency shares.
    private func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: work()) }
        }
    }

    private static func permission(ask: Bool) -> Bool? {
        var target = AEAddressDesc()
        let id = Data("com.apple.Music".utf8)
        let made = id.withUnsafeBytes { AECreateDesc(typeApplicationBundleID, $0.baseAddress, $0.count, &target) }
        guard made == noErr else { return nil }
        defer { AEDisposeDesc(&target) }
        switch AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask) {
        case noErr: return true
        case OSStatus(errAEEventNotPermitted): return false
        default: return nil  // Music is not running, or the user has not been asked yet
        }
    }

    private static func run(_ pid: String) -> MusicAnswer {
        let process = Process(), out = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, pid]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = errors
        do { try process.run() } catch { return .failed }
        let stop = DispatchWorkItem { process.terminate() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: stop)
        // The image is larger than a pipe holds, so read first and wait afterwards. An error is one short line.
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let error = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        stop.cancel()
        return answer(code: process.terminationStatus, output: output, error: String(decoding: error, as: UTF8.self))
    }

    static func answer(code: Int32, output: Data, error: String) -> MusicAnswer {
        guard code == 0 else {
            if error.contains("(-1743)") { return .denied }
            if error.contains("(-600)") { return .notRunning }
            return error.contains("(-1728)") ? .none : .failed  // -1728: the track or its cover is gone
        }
        if let image = hexData(output) { return .image(image) }
        switch String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "none", "missing value": return .none
        case "not running": return .notRunning
        default: return .failed
        }
    }

    /// AppleScript writes data as «data tdtaFFD8…»: a type of four characters and then the bytes.
    static func hexData(_ output: Data) -> Data? {
        guard let mark = output.range(of: Data("data ".utf8)), mark.lowerBound <= 2 else { return nil }
        var bytes = Data(capacity: output.count / 2), high: UInt8?
        for character in output[mark.upperBound...].dropFirst(4) {
            let digit: UInt8
            switch character {
            case 0x30...0x39: digit = character - 0x30
            case 0x41...0x46: digit = character - 0x37
            default: return bytes.isEmpty || high != nil ? nil : bytes
            }
            if let first = high {
                bytes.append(first << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return nil  // no closing mark: the text was cut off
    }
}
