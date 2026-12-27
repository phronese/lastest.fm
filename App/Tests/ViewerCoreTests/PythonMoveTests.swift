import Foundation
import Testing
@testable import LastestEngine
@testable import ViewerCore

private let T = 1_800_000_000.0

/// A made-up folder of the Python version. Nothing here comes near a real one.
private final class OldFolder {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-move-\(UUID().uuidString)")
    var old: URL { root.appendingPathComponent("it's old") }
    var state: URL { old.appendingPathComponent("state") }
    var target: URL { root.appendingPathComponent("new") }
    var db: URL { state.appendingPathComponent("lastest.db") }

    init(config: String = #"{"sending_enabled": true, "send_from": {"mac": 1799990000, "counts": 1799995000}, "promote_limit": null}"#) throws {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: old.appendingPathComponent("config.json"))
        let ledger = try Database(path: db.path)
        try Schema.create(in: ledger)
        try ledger.execute("DROP TABLE lf_account; DROP TABLE api_usage; CREATE TABLE events(id INTEGER)")  // as Python leaves it
        for (ts, title, status) in [(T - 50_000, "Before", "would_send"), (T - 3000, "New", "would_send"), (T - 2000, "On its way", "pending"),
                                    (T - 9000, "Done", "sent")] {
            try ledger.run("INSERT INTO scrobbles VALUES('mac',?,?,'Band','',200,NULL,1,?,NULL,?,NULL)", [Int(ts), title, status, ts])
        }
        try Data(#"{"at":1,"event":"start"}"#.utf8 + [0x0A]).write(to: state.appendingPathComponent("mac-events.jsonl"))
        try Data().write(to: state.appendingPathComponent("listener.alive"))
        for (name, ago) in [("lastest.db", 700.0), ("mac-events.jsonl", 600), ("listener.alive", 20)] { try date(name, T - ago) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func date(_ name: String, _ at: Double, in folder: URL? = nil) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: at)],
                                              ofItemAtPath: (folder ?? state).appendingPathComponent(name).path)
    }

    func modified(_ name: String, in folder: URL) throws -> Double {
        let date = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)[.modificationDate] as? Date
        return try #require(date).timeIntervalSince1970
    }

    func stop() throws { try Data("stopped by hand".utf8).write(to: state.appendingPathComponent("STOPPED")) }
    var move: PythonMove { PythonMove(from: old, to: target, lastfmAppRunning: { false }, now: { T }) }
    var settings: NativeSettings { .load(from: target) }
}

struct PythonMoveTests {
    @Test func theCheckShowsWhatWouldGoOutAndLeavesNothingBehind() async throws {
        let f = try OldFolder()
        let bytes = try Data(contentsOf: f.db)
        let check = try await f.move.check()
        #expect(check.plays.map(\.title) == ["New"])
        #expect(check.pending == 1 && check.sends)
        #expect(check.obstacles == ["The Python version is not stopped yet."])
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.path).isEmpty)
        #expect(try Data(contentsOf: f.db) == bytes)
        #expect(try f.modified("lastest.db", in: f.state) == T - 700)
        #expect(Words.move(check) == "1 play would be released for Last.fm, and 1 play was already on the way.")
    }

    @Test func refusesWhilePythonIsNotStopped() async throws {
        let f = try OldFolder()
        let check = try await f.move.check()
        await #expect(throws: EngineError.command("The Python version is not stopped yet.")) { try await f.move.finish(check) }
        #expect(!f.settings.setupDone && !f.settings.sendingEnabled)
        #expect(!FileManager.default.fileExists(atPath: f.target.appendingPathComponent("lastest.db").path))
    }

    @Test func refusesWhilePythonIsStillSending() async throws {
        let f = try OldFolder()
        try f.stop()
        let good = try await f.move.check()
        #expect(good.obstacles.isEmpty)
        let lock = try #require(SenderLock(f.state.appendingPathComponent("send.lock")))
        #expect(try await f.move.check().obstacles == ["The Python version is still sending. Wait a minute and check again."])
        await #expect(throws: EngineError.self) { try await f.move.finish(good) }
        #expect(!f.settings.setupDone)
        withExtendedLifetime(lock) {}
    }

    @Test func refusesWhenTheLedgerChangedAfterTheCheck() async throws {
        let f = try OldFolder()
        try f.stop()
        let check = try await f.move.check()
        try Database(path: f.db.path).run("UPDATE scrobbles SET status='sent' WHERE title='New'")
        await #expect(throws: EngineError.self) { try await f.move.finish(check) }
        #expect(!f.settings.setupDone)
    }

    @Test func refusesIncompleteSettings() async throws {
        let f = try OldFolder(config: #"{"sending_enabled": true, "send_from": {"mac": 1799990000}}"#)
        try f.stop()
        let check = try await f.move.check()
        #expect(check.obstacles.count == 1)
        await #expect(throws: EngineError.self) { try await f.move.finish(check) }
    }

    @Test func refusesToReplaceARunningNativeSetup() async throws {
        let f = try OldFolder()
        try f.stop()
        var settings = NativeSettings()
        settings.setupDone = true
        try settings.save(in: f.target)
        await #expect(throws: EngineError.self) { _ = try await f.move.check() }
    }

    @Test func movesEverythingWithItsTimes() async throws {
        let f = try OldFolder()
        try f.stop()
        try await f.move.finish(try await f.move.check())
        #expect(f.settings.setupDone && f.settings.sendingEnabled)
        #expect(f.settings.sendMacFrom == 1_799_990_000 && f.settings.sendCountsFrom == 1_799_995_000)
        #expect(f.settings.importedFrom == f.old.path)
        for (name, ago) in [("lastest.db", 700.0), ("mac-events.jsonl", 600), ("listener.alive", 20)] {
            #expect(try f.modified(name, in: f.target) == T - ago)
        }
        #expect(try Database(path: f.target.appendingPathComponent("lastest.db").path).rows("SELECT count(*) FROM scrobbles") { $0.int(0) } == [4])

        // Signed in, the app goes on where Python stopped. When Python is started again, it sends nothing.
        let lastfm = FakeLastfm(), keychain = MemoryKeychain()
        let engine = NativeEngine(folder: f.target, sharedKey: ApiKey(key: "k", secret: "s"), keychain: .init(service: "test", backend: keychain),
                                  transport: lastfm, library: FakeLibrary(), lastfmAppRunning: { false }, pythonJobLoaded: { true }, clock: { T },
                                  adjust: { $0.allowSendingFromDebugBuild = true })
        await engine.check()
        #expect(lastfm.calls.value.isEmpty)
        _ = try await engine.beginSignIn(ownKey: nil)
        #expect(try await engine.finishSignIn())
        try await engine.confirmAccount(isSame: true)
        let stopFile = f.state.appendingPathComponent("STOPPED")
        try FileManager.default.removeItem(at: stopFile)
        await engine.check()
        #expect(lastfm.scrobbled.isEmpty)
        #expect(try await engine.status().problems.contains { $0.text.contains("Python version can still send") })
        try f.stop()
        await engine.check()
        #expect(lastfm.scrobbled == ["New", "On its way"])
    }

    private func moved(_ f: OldFolder, _ lastfm: FakeLastfm, _ keychain: MemoryKeychain = .init()) -> NativeEngine {
        NativeEngine(folder: f.target, sharedKey: ApiKey(key: "k", secret: "s"), keychain: .init(service: "test", backend: keychain),
                     transport: lastfm, library: FakeLibrary(), lastfmAppRunning: { false }, pythonJobLoaded: { false }, clock: { T },
                     adjust: { $0.allowSendingFromDebugBuild = true })
    }

    /// The browser can be signed in to another account than the one Python used.
    @Test(arguments: [true, false]) func afterAMoveTheAccountIsConfirmedFirst(isSame: Bool) async throws {
        let f = try OldFolder()
        try f.stop()
        try await f.move.finish(try await f.move.check())
        let lastfm = FakeLastfm(), engine = moved(f, lastfm)
        for _ in 0..<2 {  // signing out and in again does not count as an answer
            _ = try await engine.beginSignIn(ownKey: nil)
            #expect(try await engine.finishSignIn())
            await engine.check()
            let status = try await engine.status()
            #expect(lastfm.scrobbled.isEmpty && status.native?.accountToConfirm == "somebody")
            #expect(status.problems.first { $0.kind == .confirmAccount }?.action == .openAccount)
            try await engine.signOut()
        }
        _ = try await engine.beginSignIn(ownKey: nil)
        #expect(try await engine.finishSignIn())
        try await engine.confirmAccount(isSame: isSame)
        await engine.check()
        #expect(lastfm.scrobbled == (isSame ? ["New", "On its way"] : []))
        let status = try await engine.status()
        #expect(status.native?.accountToConfirm == nil && status.native?.isSending == true)
        #expect(!status.problems.contains { $0.kind == .confirmAccount })
        #expect(f.settings.lastAccount == "somebody")
    }

    @Test func aMovedOldFolderCanBeChosenAgain() async throws {
        let f = try OldFolder()
        try f.stop()
        try await f.move.finish(try await f.move.check())
        let lastfm = FakeLastfm(), engine = moved(f, lastfm)
        _ = try await engine.beginSignIn(ownKey: nil)
        #expect(try await engine.finishSignIn())
        try await engine.confirmAccount(isSame: true)
        let archive = f.root.appendingPathComponent("archive")
        try FileManager.default.moveItem(at: f.old, to: archive)
        await engine.check()
        #expect(lastfm.scrobbled.isEmpty)
        #expect(try await engine.status().problems.first { $0.kind == .sender }?.action == .chooseOldFolder)
        await #expect(throws: EngineError.self) { try await engine.useOldFolder(f.root) }
        try await engine.useOldFolder(archive)
        await engine.check()
        #expect(lastfm.scrobbled == ["New", "On its way"])
        #expect(try await !engine.status().problems.contains { $0.kind == .sender })
    }

    /// Without settings.json the first run comes again, on a ledger that is known to come from Python.
    @Test func afterLosingTheSettingsStartAsksForTheOldFolder() async throws {
        let f = try OldFolder()
        try f.stop()
        try await f.move.finish(try await f.move.check())
        try FileManager.default.removeItem(at: NativeSettings.file(in: f.target))
        let lastfm = FakeLastfm(), engine = moved(f, lastfm)
        _ = try await engine.beginSignIn(ownKey: nil)
        #expect(try await engine.finishSignIn())
        do {
            try await engine.start()
            Issue.record("must be refused")
        } catch { #expect({ if case .oldFolderNeeded = error as? EngineError { true } else { false } }()) }
        try await engine.useOldFolder(f.old)
        try await engine.start()
        await engine.check()
        let status = try await engine.status()
        #expect(lastfm.scrobbled.isEmpty && status.native?.isSending == true && status.native?.accountToConfirm == nil)
    }

    @Test func theStopCommandsQuoteTheFolder() throws {
        let commands = try OldFolder().move.stopCommands
        #expect(commands.contains(#"it'\''s old/state/STOPPED'"#))
        #expect(commands.contains("bootout gui/$(id -u)/fm.lastest.scrobbler.shadow"))
    }
}
