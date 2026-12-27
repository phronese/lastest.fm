import AppKit
import ServiceManagement
import ViewerCore

/// The state behind all views. The engine always works off the main thread: the ledger can be busy for a moment, and
/// a decision starts a program.
@MainActor
final class AppModel: ObservableObject {
    enum SignIn: Equatable {
        case idle
        /// Asking Last.fm for the approval page.
        case opening
        /// The approval page is open in the browser.
        case waiting(URL)
        /// Asking Last.fm whether the user has approved.
        case checking(URL)
    }

    @Published private(set) var mode: EngineMode
    @Published private(set) var status: Status?
    @Published private(set) var failure: String?
    @Published private(set) var checking = false
    /// Plays with a decision on its way. Their buttons are off, so no play is decided on twice.
    @Published private(set) var deciding: Set<Int64> = []
    @Published var reviewMessage: String?
    @Published var actionMessage: String?
    @Published private(set) var dataFolder: String?
    @Published var username: String { didSet { if remembers { Preferences.username = username } } }
    /// Whether Apple may be asked for the covers that Music does not have.
    @Published var looksUpCovers: Bool {
        didSet {
            if remembers { Preferences.looksUpCovers = looksUpCovers }
            artwork.setLooksUp(looksUpCovers)
        }
    }
    /// Whether GitHub may be asked once a day for a newer version.
    @Published var looksForNewVersion: Bool {
        didSet {
            if remembers { Preferences.looksForNewVersion = looksForNewVersion }
            if looksForNewVersion { lookForNewVersion() } else { newVersion = nil }
        }
    }
    @Published var newVersion: NewVersion?
    private var lookedForVersion: Date?
    @Published private(set) var loginError: String?
    /// Whether somebody can see the popover. Nothing moves while it is closed.
    @Published var isVisible = false
    @Published var reviewIsVisible = false

    // Only used in native mode and for the move to it, see AppModel+Native.swift
    @Published var signIn = SignIn.idle
    @Published var signInMessage: String?
    /// The question to a Last.fm Pro subscriber to use an API key of their own.
    @Published var offersOwnKey = false
    @Published var accountMessage: String?
    /// Start was refused because the folder of the Python version cannot be found.
    @Published var needsOldFolder = false
    /// Whether the app may read Music. nil when that is not known.
    @Published var mayReadMusic: Bool?
    @Published var askingMusic = false
    @Published var moveCheck: PythonMove.Check?
    @Published var moveMessage: String?
    @Published var moving = false
    @Published private(set) var moved = false
    @Published var settingsPart = SettingsView.Part.general

    let artwork: ArtworkStore

    var onChange: (() -> Void)?
    var openReview: () -> Void = {}
    var openSettings: () -> Void = {}
    var openAbout: () -> Void = {}
    var openSetup: () -> Void = {}
    var closeSetup: () -> Void = {}
    var openMove: () -> Void = {}
    /// Opens a page in the browser.
    var openPage: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private(set) var engine: (any Engine)?
    private(set) var runtime: NativeRuntime?
    private var refreshing = false
    private var again = false
    let remembers: Bool
    private let tryFolder: URL?

    /// - tryFolder: native mode in this folder without consequences, see `NativeEngine.tryOut`.
    init(tryFolder: URL? = nil) {
        self.tryFolder = tryFolder
        remembers = tryFolder == nil
        mode = tryFolder == nil ? Preferences.mode : .native
        dataFolder = tryFolder == nil ? Preferences.dataFolder : nil
        username = Preferences.username
        looksUpCovers = Preferences.looksUpCovers
        looksForNewVersion = Preferences.looksForNewVersion
        artwork = ArtworkStore(looksUp: tryFolder == nil && Preferences.looksUpCovers)
        connect()
    }

    /// For tests and pictures: a fixed status or a given engine, and nothing is remembered.
    init(status: Status?, failure: String? = nil, username: String = "", dataFolder: String? = nil,
         artwork: ArtworkStore? = nil, mode: EngineMode = .python, engine: (any Engine)? = nil) {
        remembers = false
        tryFolder = nil
        self.mode = mode
        self.engine = engine
        self.status = status
        self.failure = failure
        self.username = username
        self.dataFolder = dataFolder
        looksUpCovers = true
        looksForNewVersion = true
        self.artwork = artwork ?? ArtworkStore(images: [:])
    }

    var icon: IconState { failure != nil ? .needsAction : status?.icon ?? .normal }

    var native: NativeState? { status?.native }
    /// Whose profile the popover links to.
    var profileName: String { mode == .native ? native?.username ?? "" : username }

    private func connect() {
        failure = nil
        switch mode {
        case .python:
            engine = dataFolder.map { PythonLedgerEngine(folder: URL(fileURLWithPath: $0)) }
            if engine == nil { failure = EngineError.noFolder.localizedDescription }
        case .native:
            let native = tryFolder.map(NativeEngine.tryOut)
                ?? NativeEngine(folder: Preferences.nativeFolder, keychainService: Preferences.identity, notify: Banner.show)
            engine = native
            runtime = NativeRuntime(engine: native) { [weak self] in self?.refresh() }
        }
    }

    /// Starts recording and checking in native mode. In python mode there is only something to show.
    func launch() {
        runtime?.start()
        refresh()
        offerOwnKeyIfNeeded()
        lookForNewVersion()
    }

    /// At most once a day. Never while trying things out or in a build without a version.
    func lookForNewVersion() {
        guard remembers, looksForNewVersion, lookedForVersion.map({ -$0.timeIntervalSinceNow > 86400 }) ?? true,
              let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              Bundle.main.bundleIdentifier == "fm.lastest.app" else { return }
        lookedForVersion = Date()
        Task {
            let found = await NewVersion.fetch(current: current)
            if looksForNewVersion, let found { newVersion = found }
        }
    }

    /// Before the app quits.
    func shutDown() async { await runtime?.stop() }

    /// After a move has succeeded.
    func switchToNative() {
        mode = .native
        moved = true
        status = nil
        connect()
        launch()
    }

    func setDataFolder(_ path: String) {
        guard mode == .python else { return }
        dataFolder = path
        if remembers { Preferences.dataFolder = path }
        status = nil
        moveCheck = nil
        connect()
        refresh()
    }

    func refresh() {
        guard let engine else { onChange?(); return }
        guard !refreshing else { again = true; return }
        refreshing = true
        let folder = dataFolder, mode = mode
        Task {
            let result = await Self.attempt { try await engine.status() }
            refreshing = false
            // An answer about a folder that is no longer chosen is thrown away.
            if folder == dataFolder, mode == self.mode {
                switch result {
                case .success(let new):
                    status = new
                    failure = nil
                case .failure(EngineError.busy) where status != nil:
                    break  // the scrobbler is writing: keep what is shown and read again next time
                case .failure(let error):
                    failure = Self.text(error)
                }
                onChange?()
            }
            if again {
                again = false
                refresh()
            }
        }
    }

    /// Away from the main thread.
    static func attempt<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async -> Result<T, any Error> {
        await Task.detached {
            do { return .success(try await work()) } catch { return .failure(error) }
        }.value
    }

    /// Other errors are not written for people.
    static func text(_ error: any Error) -> String {
        (error as? EngineError)?.localizedDescription ?? "Something went wrong. Try again in a moment."
    }

    /// One small change to the engine. An error ends up in `message`, and `then` only follows success.
    func change(_ message: ReferenceWritableKeyPath<AppModel, String?>,
                _ work: @escaping @Sendable (any Engine) async throws -> Void, then: @escaping @MainActor () -> Void = {}) {
        guard let engine else { return }
        self[keyPath: message] = nil
        Task {
            switch await Self.attempt({ try await work(engine) }) {
            case .success: then()
            case .failure(let error): self[keyPath: message] = Self.text(error)
            }
            refresh()
        }
    }

    func approve(_ ids: [Int64]) {
        decide(ids, { try await $0.approve($1) }) { left in
            left == 1 ? "1 play was not scrobbled, because it is on Last.fm or in the ledger already. You can skip it."
                : "\(left) plays were not scrobbled, because they are on Last.fm or in the ledger already. You can skip them."
        }
    }

    func skip(_ ids: [Int64]) {
        decide(ids, { try await $0.skip($1) }) { left in left == 1 ? "1 play had changed already." : "\(left) plays had changed already." }
    }

    private func decide(_ ids: [Int64], _ action: @escaping @Sendable (any Engine, [Int64]) async throws -> Int,
                        refused: @escaping (Int) -> String) {
        let ids = ids.filter { !deciding.contains($0) }
        guard let engine, !ids.isEmpty else { return }
        deciding.formUnion(ids)
        reviewMessage = nil
        Task {
            let result = await Self.attempt { try await action(engine, ids) }
            deciding.subtract(ids)
            switch result {
            case .success(let n): if n < ids.count { reviewMessage = refused(ids.count - n) }
            case .failure(let error): reviewMessage = Self.text(error)
            }
            refresh()
        }
    }

    func checkNow() {
        guard let engine, !checking else { return }
        checking = true
        actionMessage = nil
        Task {
            switch await Self.attempt({ try await engine.checkNow() }) {
            case .failure(let error): actionMessage = Self.text(error)
            case .success(true): break
            // Only started. It takes some seconds, so look at the result then instead of right away.
            case .success(false): try? await Task.sleep(for: .seconds(8))
            }
            checking = false
            refresh()
        }
    }

    // Launch at login. macOS keeps the setting, so it is read from there every time.

    var launchesAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = SMAppService.mainApp.status == .requiresApproval
                ? "Allow Lastest.fm in System Settings, General, Login Items." : nil
        } catch {
            loginError = "macOS did not accept this change."
        }
        objectWillChange.send()
    }
}
