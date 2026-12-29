import CryptoKit
import Foundation
import Testing
@testable import LastestCounts

struct LibraryReaderTests {
    let good = #"""
    {"pid":["A","B"],"name":["Séance","Two"],"artist":["Band",null],"album":["LP",""],"dur":[200.5,null],
     "count":[3,null],"played":[1000.25,null],"cloud":["matched",null],"same":true}

    """#

    @Test func parsesColumnsIntoTracks() throws {
        #expect(try LibraryReader.parse(Data(good.utf8)) == [
            LibraryTrack(pid: "A", name: "Séance", artist: "Band", album: "LP", dur: 200.5, count: 3, played: 1000.25,
                         cloud: "matched"),
            LibraryTrack(pid: "B", name: "Two", artist: nil, album: "", dur: nil, count: 0, played: nil, cloud: nil),
        ])
    }

    @Test func columnsThatDoNotLineUpAreRefused() {
        for (from, to) in [(#""same":true"#, #""same":false"#), (#""count":[3,null]"#, #""count":[3]"#)] {
            #expect(throws: LibraryReadError.libraryChanged) {
                try LibraryReader.parse(Data(good.replacingOccurrences(of: from, with: to).utf8))
            }
        }
    }

    @Test func garbageIsAnError() {
        for text in ["", "null", "{}", "[1", good.replacingOccurrences(of: #"["A","B"]"#, with: #"["A",null]"#)] {
            #expect(throws: LibraryReadError.self) { try LibraryReader.parse(Data(text.utf8)) }
        }
    }

    @Test func runsTheScriptOnlyWhenMusicIsOpen() async throws {
        let closed = FakeRunner(musicRunning: false)
        await #expect(throws: LibraryReadError.musicNotOpen) { try await LibraryReader(runner: closed).read() }
        #expect(closed.calls == [["/usr/bin/pgrep", "-U", String(getuid()), "-x", "Music"]])

        let open = FakeRunner(output: Data(good.utf8))
        #expect(try await LibraryReader(runner: open).read().count == 2)
        #expect(open.calls.last == ["/usr/bin/osascript", "-l", "JavaScript", "-e", LibraryScript.source])
    }

    @Test func scriptErrorIsTrimmedAndCut() async {
        let failing = FakeRunner(error: " boom " + String(repeating: "x", count: 300) + "\n")
        await #expect(throws: LibraryReadError.scriptFailed("boom " + String(repeating: "x", count: 195))) {
            try await LibraryReader(runner: failing).read()
        }
    }

    /// Byte for byte the script of the Python original. Change it only on purpose.
    @Test func scriptIsUnchanged() {
        let hash = SHA256.hash(data: Data(LibraryScript.source.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(hash == "110d973e583fdeaf7e7838445a143c8dff5206e6f064cabcb3545c0ea76c3fed")
    }

    @Test func realProcessWithMoreOutputThanAPipeHolds() async throws {
        let result = try await SystemCommandRunner().run("/usr/bin/seq", ["1", "200000"], timeout: 30)
        #expect(result.status == 0)
        #expect(result.stdout.count > 1_000_000)
        #expect(String(decoding: result.stdout.suffix(7), as: UTF8.self) == "200000\n")
    }

    @Test func realProcessFailure() async throws {
        let result = try await SystemCommandRunner().run("/bin/sh", ["-c", "echo no >&2; exit 3"], timeout: 30)
        #expect(result.status == 3)
        #expect(result.stderr == Data("no\n".utf8))
        await #expect(throws: (any Error).self) {
            try await SystemCommandRunner().run("/nonexistent/program", [], timeout: 30)
        }
    }

    @Test func processThatHangsIsKilled() async {
        let began = Date()
        await #expect(throws: LibraryReadError.timedOut(seconds: 0.3)) {
            try await SystemCommandRunner().run("/usr/bin/tail", ["-f", "/dev/null"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(began) < 10)
    }
}
