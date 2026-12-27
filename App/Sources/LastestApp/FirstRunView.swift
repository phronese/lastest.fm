import SwiftUI
import ViewerCore

/// Four screens before the app starts to scrobble. Nothing is read from Music or sent to Last.fm until Start.
struct FirstRunView: View {
    enum Step: Int, CaseIterable { case welcome, account, music, start }

    @ObservedObject var model: AppModel
    @State private var step: Step
    @State private var launchAtLogin = true
    @State private var showsOwnKey = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, step: Step = .welcome) {
        self.model = model
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Group {
                    if step == .welcome {
                        Record().frame(width: 72, height: 72)
                    } else {
                        Image(systemName: symbol).font(.system(size: 34, weight: .light)).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Color.accentRedText).frame(height: 48).accessibilityHidden(true)
                    }
                }
                .padding(.bottom, 12)
                Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(subtitle).foregroundStyle(.secondary).padding(.top, 4)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 24)
            Spacer(minLength: 16)
            footer
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
        .padding(.bottom, 24)
        .frame(width: 460, height: 500)
        .ownKeyOffer(model)
        .task { await model.checkMusicPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.checkMusicPermission() }  // back from System Settings
        }
    }

    private var native: NativeState { model.native ?? NativeState(needsSetup: true, isSending: false) }

    private var symbol: String {
        switch step {
        case .welcome, .start: "play.circle"
        case .account: "person.crop.circle"
        case .music: "music.note.list"
        }
    }

    private var title: String {
        switch step {
        case .welcome: "Welcome to Lastest.fm"
        case .account: "Connect to Last.fm"
        case .music: "Allow reading Music"
        case .start: "Ready to start"
        }
    }

    private var subtitle: String {
        switch step {
        case .welcome: "It scrobbles what you play in Apple Music to Last.fm."
        case .account: "Last.fm asks you in your browser whether this app may scrobble for you."
        case .music: "Play counts and dates in your Music library show what you played on your iPhone and iPad."
        case .start: "Scrobbling starts now. Nothing you played before this is sent."
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: welcome
        case .account: account
        case .music: music
        case .start: start
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            point("laptopcomputer", "Plays on this Mac", "Scrobbled within about ten minutes.")
            point("iphone", "Plays on your iPhone and iPad", "Found through your Music library, usually within a day.")
            point("checkmark.circle", "Guards against doubles", "It compares plays with your Last.fm history. Plays that it is not sure about wait until you decide.")
            VStack(alignment: .leading, spacing: 4) {
                Label("Turn off other scrobblers first", systemImage: "exclamationmark.triangle.fill").fontWeight(.medium)
                    .foregroundStyle(Color.accentRedText)
                Text("That means the Last.fm desktop app, and scanning in the Last.fm app on your iPhone. Use Lastest.fm on one Mac per account.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentRed.opacity(0.1), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        }
    }

    private func point(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).font(.title3).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var account: some View {
        if let name = native.username {
            done("Connected as \(name)")
        } else if model.signIn != .idle {
            SignInProgress(model: model)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                let hasKey = native.hasSharedKey || native.hasOwnKey
                if hasKey { MainButton(title: "Connect to Last.fm") { model.connectAccount() }.controlSize(.large).frame(maxWidth: .infinity) }
                if !hasKey {
                    Text("This copy of the app has no API key of its own, so it needs yours. Last.fm gives keys to Pro subscribers: create one on the page below and paste both values here.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    OwnKeyFields(model: model, button: "Connect")
                } else {
                    DisclosureGroup("Use my own API key", isExpanded: $showsOwnKey) {
                        OwnKeyFields(model: model, button: "Connect").padding(.top, 8)
                    }
                }
                SignInProgress(model: model)
            }
        }
    }

    private var music: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.mayReadMusic {
            case true?: done("Lastest.fm may read Music")
            case false?:
                VStack(alignment: .leading, spacing: 8) {
                    Note(text: "macOS does not let Lastest.fm read Music. Plays on this Mac still count, but plays on your iPhone and iPad are missing.", warns: true)
                    Button("Open System Settings", action: AppModel.openAutomationSettings)
                }
            case nil:
                VStack(spacing: 8) {
                    MainButton(title: "Allow", action: model.askForMusic).controlSize(.large).disabled(model.askingMusic)
                    Text("macOS asks you to confirm. Music opens for this if it is closed.").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            Divider()
            point("arrow.triangle.2.circlepath", "For iPhone and iPad plays",
                  "Turn on Sync Library on all your devices, and keep Music open on this Mac.")
            Note(text: "Lastest.fm only reads. It changes nothing in Music.")
        }
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle("Launch at login", isOn: $launchAtLogin)
            Note(text: "The app can only see what you play on this Mac while it is running.")
            Divider()
            point("menubar.rectangle", "It lives in the menu bar", "Click the record to see what was scrobbled, or to pause.")
            if let message = model.accountMessage { Note(text: message, warns: true) }
            if model.needsOldFolder { Button("Choose the old folder") { model.chooseOldFolder(\.accountMessage) } }
        }
    }

    private func done(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentRedText) }.font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }

    private var footer: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { one in
                    Circle().fill(one == step ? AnyShapeStyle(Color.accentRed) : AnyShapeStyle(.quaternary)).frame(width: 6, height: 6)
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
            HStack {
                if step != .welcome { Button("Back") { go(-1) } }
                Spacer()
                if step == .start {
                    MainButton(title: "Start") {
                        if launchAtLogin != model.launchesAtLogin { model.setLaunchAtLogin(launchAtLogin) }
                        model.start()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(native.username == nil)
                } else if step == .music, model.mayReadMusic != true {
                    Button("Skip for now") { go(1) }
                } else {
                    MainButton(title: "Continue") { go(1) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(step == .account && native.username == nil)
                }
            }
        }
        .controlSize(.large)
    }

    private func go(_ by: Int) {
        guard let next = Step(rawValue: step.rawValue + by) else { return }
        withAnimation(Motion.content(reduced: reduceMotion)) { step = next }
    }
}
