import AppKit
import UserNotifications
import ViewerCore

/// What the app does only when it scrobbles by itself: pausing, signing in, the first run and the move.
extension AppModel {
    func setPaused(_ on: Bool) { change(\.actionMessage) { try await $0.setPaused(on) } }

    func act(on problem: Problem) {
        switch problem.action {
        case .openAccount: openAccount()
        case .allowMusic: Self.openAutomationSettings()
        case .openMusic: Self.openMusic(inFront: true)
        case .dismissUnknown: change(\.actionMessage) { try await $0.dismissUnknown() }
        case .chooseOldFolder: chooseOldFolder(\.actionMessage)
        case nil: break
        }
    }

    // MARK: Account

    func openAccount() {
        settingsPart = .account
        openSettings()
    }

    func setSending(_ on: Bool) { change(\.accountMessage) { try await $0.setSending(on) } }

    func confirmAccount(isSame: Bool) {
        change(\.accountMessage) { try await $0.confirmAccount(isSame: isSame) } then: { [weak self] in self?.runtime?.check() }
    }

    func signOut() {
        cancelSignIn()
        change(\.accountMessage) { try await $0.signOut() }
    }

    func removeOwnKey() {
        cancelSignIn()
        change(\.accountMessage) { try await $0.removeOwnKey() }
    }

    /// Opens the page where the user allows access. With an own key this also checks that key.
    func connectAccount(ownKey: ApiKey? = nil) {
        guard let engine, signIn != .opening else { return }
        signIn = .opening
        signInMessage = nil
        Task {
            let result = await Self.attempt { try await engine.beginSignIn(ownKey: ownKey) }
            guard signIn == .opening else { return }  // cancelled
            switch result {
            case .success(let page):
                signIn = .waiting(page)
                openPage(page)
            case .failure(let error):
                signIn = .idle
                signInMessage = Self.text(error)
            }
        }
    }

    func cancelSignIn() {
        signIn = .idle
        signInMessage = nil
    }

    /// - quietly: when the user only came back to the app, "not yet" is no news.
    func finishSignIn(quietly: Bool = false) {
        guard let engine, case .waiting(let page) = signIn else { return }
        signIn = .checking(page)
        if !quietly { signInMessage = nil }
        Task {
            let result = await Self.attempt { try await engine.finishSignIn() }
            guard signIn == .checking(page) else { return refresh() }
            switch result {
            case .success(true):
                signIn = .idle
                signInMessage = nil
                accountMessage = nil
                closeOwnKeyOffer()
                refresh()
                runtime?.check()
                offerOwnKeyIfNeeded()
            case .success(false):
                signIn = .waiting(page)
                if !quietly { signInMessage = "Last.fm has not seen your approval yet. Allow access on the page in your browser first." }
            case .failure(let error):
                // Without a connection the approval is still good
                signIn = error as? EngineError == .approvalExpired ? .idle : .waiting(page)
                signInMessage = Self.text(error)
            }
        }
    }

    func offerOwnKeyIfNeeded() {
        guard mode == .native, let engine else { return }
        Task {
            guard await engine.shouldOfferOwnKey() else { return }
            offersOwnKey = true
            // During the first run its own window shows the question, afterwards Settings does
            // At launch the answer can be there before the first status is
            var needsSetup = native?.needsSetup
            if needsSetup == nil { needsSetup = try? await engine.status().native?.needsSetup }
            if needsSetup != true { openAccount() }
        }
    }

    /// Every way out counts as an answer: the question is asked once.
    func closeOwnKeyOffer() {
        guard offersOwnKey else { return }
        offersOwnKey = false
        guard let engine else { return }
        Task { await engine.ownKeyWasOffered() }
    }

    // MARK: First run

    func start() {
        guard let engine else { return }
        accountMessage = nil
        needsOldFolder = false
        Task {
            if case .failure(let error) = await Self.attempt({ try await engine.start() }) {
                accountMessage = Self.text(error)
                if case .oldFolderNeeded = error as? EngineError { needsOldFolder = true }
                return
            }
            if remembers { Preferences.mode = .native }
            runtime?.check()
            refresh()
            closeSetup()
        }
    }

    /// macOS only asks when Music is open, so this opens it.
    func askForMusic() {
        guard !askingMusic else { return }
        askingMusic = true
        Task {
            Self.openMusic(inFront: false)
            var answer: Bool?
            for _ in 0..<20 where answer == nil {
                answer = await MusicApp().askToRead()
                if answer == nil { try? await Task.sleep(for: .seconds(0.5)) }
            }
            mayReadMusic = answer
            askingMusic = false
        }
    }

    /// Asks the user nothing. For somebody who comes back from System Settings.
    func checkMusicPermission() async {
        guard remembers else { return }
        if let answer = await MusicApp().mayRead() { mayReadMusic = answer }
    }

    private static func openMusic(inFront: Bool) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") else { return }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = inFront
        NSWorkspace.shared.openApplication(at: url, configuration: options)
    }

    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(url) }
    }

    // MARK: Moving from the Python version

    static func askForFolder(_ message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseOldFolder(_ message: ReferenceWritableKeyPath<AppModel, String?>) {
        guard let folder = Self.askForFolder("Choose the folder of the Python version") else { return }
        useOldFolder(folder, message)
    }

    func useOldFolder(_ folder: URL, _ message: ReferenceWritableKeyPath<AppModel, String?>) {
        change(message) { try await $0.useOldFolder(folder) } then: { [weak self] in
            self?.needsOldFolder = false
            self?.runtime?.check()
        }
    }

    private var move: PythonMove? {
        guard mode == .python, let dataFolder else { return nil }
        return PythonMove(from: URL(fileURLWithPath: dataFolder), to: Preferences.nativeFolder)
    }

    var moveStopCommands: String { move?.stopCommands ?? "" }

    func checkMove() {
        guard let move, !moving else { return }
        moving = true
        moveMessage = nil
        Task {
            switch await Self.attempt({ try await move.check() }) {
            case .success(let check): moveCheck = check
            case .failure(let error):
                moveCheck = nil
                moveMessage = Self.text(error)
            }
            moving = false
        }
    }

    /// The only way from python to native mode.
    func finishMove() {
        guard let move, let check = moveCheck, check.obstacles.isEmpty, !moving, remembers else { return }
        moving = true
        moveMessage = nil
        Task {
            if case .failure(let error) = await Self.attempt({ try await move.finish(check) }) {
                moveMessage = Self.text(error)
                moveCheck = nil
            } else {
                Preferences.mode = .native
                switchToNative()
            }
            moving = false
        }
    }
}

/// Notifications for what cannot wait until somebody opens the popover. macOS asks for permission at the first one.
enum Banner {
    @Sendable static func show(_ text: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }  // elsewhere this call would crash
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Lastest.fm"
            content.body = text
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
