import AppKit
import SwiftUI
import Testing
import ViewerCore
@testable import LastestApp

/// Answers what the test says. Sends and reads nothing.
private actor FakeEngine: Engine {
    var native = NativeState(needsSetup: true, isSending: false, hasSharedKey: true)
    var approved = false
    var offers = false
    var answered = false
    private(set) var keys: [ApiKey?] = []

    private(set) var confirmed: Bool?
    private(set) var folder: URL?
    var refusesStart = false

    func set(approved: Bool? = nil, offers: Bool? = nil, needsSetup: Bool? = nil, refusesStart: Bool? = nil) {
        if let needsSetup { native.needsSetup = needsSetup }
        if let refusesStart { self.refusesStart = refusesStart }
        if let approved { self.approved = approved }
        if let offers { self.offers = offers }
    }

    func status() -> ViewerCore.Status { Status(generatedAt: 1_800_000_000, native: native) }
    func approve(_ ids: [Int64]) -> Int { 0 }
    func skip(_ ids: [Int64]) -> Int { 0 }
    func checkNow() -> Bool { true }
    func setPaused(_ on: Bool) { native.isPaused = on }
    func beginSignIn(ownKey: ApiKey?) throws -> URL {
        keys.append(ownKey)
        if ownKey?.key == "bad" { throw EngineError.command("Last.fm does not accept this API key and shared secret.") }
        return URL(string: "https://example.com/approve")!
    }
    func finishSignIn() -> Bool {
        if approved { native.username = "someone" }
        return approved
    }
    func shouldOfferOwnKey() -> Bool { offers && !answered }
    func ownKeyWasOffered() { answered = true }
    func confirmAccount(isSame: Bool) { confirmed = isSame }
    func useOldFolder(_ folder: URL) { self.folder = folder; refusesStart = false }
    func start() throws {
        if refusesStart { throw EngineError.oldFolderNeeded("Choose it again.") }
        native.needsSetup = false
        native.isSending = true
    }
}

@MainActor @Suite struct NativeFlowTests {
    private func until(_ what: () -> Bool) async throws {
        for _ in 0..<200 where !what() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(what())
    }

    private func model(_ engine: FakeEngine) -> AppModel {
        let model = AppModel(status: nil, mode: .native, engine: engine)
        model.refresh()
        return model
    }

    @Test func signInAndStart() async throws {
        let engine = FakeEngine(), model = model(engine)
        var opened: [URL] = [], closed = false
        model.openPage = { opened.append($0) }
        model.closeSetup = { closed = true }
        model.connectAccount()
        let page = URL(string: "https://example.com/approve")!
        try await until { model.signIn == .waiting(page) }
        #expect(opened == [page])

        model.finishSignIn(quietly: true)  // only came back to the app
        try await until { model.signIn == .waiting(page) }
        #expect(model.signInMessage == nil)
        model.finishSignIn()
        try await until { model.signInMessage != nil }

        await engine.set(approved: true, offers: true)
        model.finishSignIn()
        try await until { model.native?.username == "someone" && model.offersOwnKey }
        #expect(model.signIn == .idle && model.signInMessage == nil && model.profileName == "someone")
        model.closeOwnKeyOffer()
        #expect(!model.offersOwnKey)

        model.start()
        try await until { closed && model.native?.needsSetup == false }
        #expect(await engine.answered)
    }

    @Test func aRefusedKeyIsSaidAndNothingOpens() async throws {
        let model = model(FakeEngine())
        model.openPage = { _ in Issue.record("no page should open") }
        model.connectAccount(ownKey: ApiKey(key: "bad", secret: "s"))
        try await until { model.signInMessage != nil }
        #expect(model.signIn == .idle)
    }

    /// The answer about the subscription can be stored, and then it is there before the first status.
    @Test(arguments: [true, false]) func theOwnKeyQuestionShowsAlsoBeforeTheFirstStatus(needsSetup: Bool) async throws {
        let engine = FakeEngine()
        await engine.set(offers: true, needsSetup: needsSetup)
        let model = AppModel(status: nil, mode: .native, engine: engine)
        var opened = false
        model.openSettings = { opened = true }
        model.offerOwnKeyIfNeeded()
        try await until { model.offersOwnKey }
        if needsSetup { try await Task.sleep(for: .milliseconds(100)) } else { try await until { opened } }
        #expect(opened == !needsSetup)  // the window of the first run shows the question itself
    }

    @Test func theOldFolderCanBeChosenWhenStartNeedsIt() async throws {
        let engine = FakeEngine()
        await engine.set(refusesStart: true)
        let model = model(engine)
        model.start()
        try await until { model.needsOldFolder }
        #expect(model.accountMessage == "Choose it again.")
        model.useOldFolder(URL(fileURLWithPath: "/somewhere"), \.accountMessage)
        try await until { !model.needsOldFolder }
        #expect(await engine.folder?.path == "/somewhere" && model.accountMessage == nil)
        model.start()
        try await until { model.native?.needsSetup == false }
        model.confirmAccount(isSame: false)
        for _ in 0..<200 where await engine.confirmed == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await engine.confirmed == false)
    }

    @Test func pauseFromThePopover() async throws {
        let model = model(FakeEngine())
        model.setPaused(true)
        try await until { model.native?.isPaused == true }
    }

    /// The viewer never offers native actions, and a chosen data folder never changes the mode.
    @Test func thePythonModeStaysWhatItIs() async throws {
        let engine = PythonLedgerEngine(folder: URL(fileURLWithPath: "/nowhere")) { _, _ in (0, "") }
        let model = AppModel(status: nil, dataFolder: "/nowhere", engine: engine)
        model.start()
        try await until { model.accountMessage != nil }
        #expect(model.mode == .python)
        #expect(model.runtime == nil)
    }
}

/// Lays out the screens of native mode. With LASTEST_RENDER=<folder> it also saves pictures to look at.
@MainActor @Suite struct NativeRenderTests {
    private static let now = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 15 * 3600

    private static func status(_ native: NativeState, _ problems: [Problem] = [], _ verdict: NowPlaying.Verdict = .willScrobble) -> ViewerCore.Status {
        let songs = [("Paper Lanterns", "The Quiet Hours"), ("Northbound", "Mara Veld"), ("Glass Harbour", "Tin Orchard"), ("Salt", "Low Meridian")]
        return Status(generatedAt: now, sentToday: 23, sentThisWeek: 141, lastSnapshot: now - 3300,
                      nowPlaying: NowPlaying(title: "Harvest Moonlight", artist: "The Quiet Hours", listened: 60, duration: 240, verdict: verdict),
                      problems: problems,
                      recent: songs.enumerated().map { i, s in
                          RecentPlay(id: Int64(i), source: i == 1 ? "counts" : "mac", ts: now - Double(i) * 900 - 600, exact: true,
                                     title: s.0, artist: s.1, outcome: i == 0 ? .waiting : .sent)
                      }, native: native)
    }

    @Test func screens() throws {
        _ = NSApplication.shared
        let page = URL(string: "https://example.com")!
        for dark in [false, true] {
            func model(_ native: NativeState, _ problems: [Problem] = [], _ verdict: NowPlaying.Verdict = .willScrobble) -> AppModel {
                AppModel(status: Self.status(native, problems, verdict), mode: .native)
            }
            let new = NativeState(needsSetup: true, isSending: false, hasSharedKey: true)
            var signedIn = new
            signedIn.username = "someone"
            var keyless = new
            keyless.hasSharedKey = false
            try draw(FirstRunView(model: model(new)), "first-1-welcome", dark)
            try draw(FirstRunView(model: model(new), step: .account), "first-2-connect", dark)
            try draw(FirstRunView(model: model(keyless), step: .account), "first-2-own-key", dark)
            let waiting = model(new)
            waiting.signIn = .waiting(page)
            waiting.signInMessage = "Last.fm has not seen your approval yet. Allow access on the page in your browser first."
            try draw(FirstRunView(model: waiting, step: .account), "first-2-waiting", dark)
            try draw(FirstRunView(model: model(signedIn), step: .account), "first-2-done", dark)
            try draw(FirstRunView(model: model(signedIn), step: .music), "first-3-music", dark)
            let denied = model(signedIn)
            denied.mayReadMusic = false
            try draw(FirstRunView(model: denied, step: .music), "first-3-denied", dark)
            try draw(FirstRunView(model: model(signedIn), step: .start), "first-4-start", dark)
            try draw(OwnKeyOffer(model: model(signedIn)), "own-key-offer", dark)

            let running = NativeState(username: "someone", hasSharedKey: true, requests: 1840)
            var paused = running
            paused.isPaused = true
            var off = running
            off.isSending = false
            try draw(PopoverView(model: model(new)), "popover-setup", dark)
            try draw(PopoverView(model: model(running)), "popover", dark)
            try draw(PopoverView(model: model(paused, [], .paused)), "popover-paused", dark)
            try draw(PopoverView(model: model(off, [], .notSent)), "popover-off", dark)
            let problem = Problem(kind: .musicClosed, text: "Music has been closed for more than a day. Open it to pick up iPhone and iPad plays.",
                                  action: .openMusic)
            try draw(PopoverView(model: model(running, [problem])), "popover-problem", dark)

            var unconfirmed = running
            unconfirmed.accountToConfirm = "someone"
            let folderGone = Problem(kind: .sender, text: "The Python version can still send. Until it is stopped, this app sends nothing. Did you move its folder? Then choose it again.",
                                     action: .chooseOldFolder)
            try draw(PopoverView(model: model(running, [folderGone], .notSent)), "popover-old-folder", dark)
            for (name, native) in [("shared", running), ("confirm", unconfirmed), ("own", NativeState(username: "someone", hasOwnKey: true, requests: 1840)),
                                   ("signed-out", NativeState(isSending: false))] {
                let m = model(native)
                m.settingsPart = .account
                try draw(SettingsView(model: m), "account-\(name)", dark)
            }
            try draw(SettingsView(model: model(running)), "settings-general", dark)

            let move = AppModel(status: nil, dataFolder: "/data/scrobbler")
            try draw(MoveView(model: move), "move", dark)
            move.moveCheck = PythonMove.Check(plays: Self.status(running).recent, pending: 1, sends: true,
                                              obstacles: ["The Python version is not stopped yet."])
            try draw(MoveView(model: move), "move-checked", dark)
            try draw(SettingsView(model: move), "settings-python", dark)
        }
    }

    private func draw(_ view: some View, _ name: String, _ dark: Bool) throws {
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(host.fittingSize.width > 100 && host.fittingSize.height > 30)
        guard let folder = ProcessInfo.processInfo.environment["LASTEST_RENDER"] else { return }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: "\(folder)/native-\(name)\(dark ? "-dark" : "").png"))
    }
}
