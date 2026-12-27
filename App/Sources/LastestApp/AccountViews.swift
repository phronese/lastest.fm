import SwiftUI
import ViewerCore

enum LastfmPage {
    /// Linked from Last.fm's own API documentation as "Get an API account".
    static let createKey = URL(string: "https://www.last.fm/api/account/create")!
}

/// A small text under something else, with a warning sign when it matters.
struct Note: View {
    let text: String
    var warns = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if warns {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.accentRedText).accessibilityHidden(true)
            }
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
}

struct MainButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action).buttonStyle(.borderedProminent).tint(.accentRed)
    }
}

/// Fields for an API key of the user, and the button that uses it.
struct OwnKeyFields: View {
    @ObservedObject var model: AppModel
    var button = "Use my key"
    @State private var key = ""
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("API key")
                    TextField("API key", text: $key, prompt: Text("32 letters and numbers")).labelsHidden()
                }
                GridRow {
                    Text("Shared secret")
                    SecureField("Shared secret", text: $secret, prompt: Text("Also 32 letters and numbers")).labelsHidden()
                }
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            HStack {
                Link("Get an API key", destination: LastfmPage.createKey).foregroundStyle(Color.accentRedText)
                Spacer()
                Button(button) { ApiKey(key: key, secret: secret).map { model.connectAccount(ownKey: $0) } }
                    .disabled(ApiKey(key: key, secret: secret) == nil || model.signIn != .idle)
            }
        }
    }
}

/// What to do while Last.fm waits for approval in the browser. Shows nothing when no sign-in is under way.
struct SignInProgress: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.signIn {
            case .idle: EmptyView()
            case .opening: busy("Asking Last.fm")
            case .checking: busy("Checking with Last.fm")
            case .waiting(let page):
                Text("Allow access on the Last.fm page in your browser, then come back here.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    MainButton(title: "I approved it") { model.finishSignIn() }
                    Button("Open the page again") { model.openPage(page) }
                    Button("Cancel", action: model.cancelSignIn)
                }
            }
            if let message = model.signInMessage { Note(text: message, warns: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

/// Asked once, after a Last.fm Pro subscriber has signed in with the key that all users share.
struct OwnKeyOffer: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("You have Last.fm Pro. Please use your own API key.").font(.title3.weight(.semibold))
                Text("This app shares one key between all its users, and that key has a monthly limit. With your own key you do not depend on it.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            OwnKeyFields(model: model)
            if model.signIn == .idle, model.signInMessage == nil {
                Note(text: "Last.fm then asks you to allow access once more, because a sign-in belongs to one key.")
            }
            SignInProgress(model: model)
            Divider()
            HStack {
                Text("You can also do this later in Settings.").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Not now") {
                    model.cancelSignIn()
                    model.closeOwnKeyOffer()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}

extension View {
    /// Closing it in any way is an answer too.
    func ownKeyOffer(_ model: AppModel) -> some View {
        sheet(isPresented: Binding(get: { model.offersOwnKey }, set: { if !$0 { model.closeOwnKeyOffer() } })) { OwnKeyOffer(model: model) }
    }
}

/// The Account part of Settings, in native mode.
struct AccountSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let native = model.native ?? NativeState()
        Section {
            if let name = native.username {
                LabeledContent("Signed in as") {
                    HStack(spacing: 8) {
                        Text(name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Sign out", action: model.signOut)
                    }
                }
                if model.status?.problems.contains(where: { $0.kind == .stopped }) == true, model.signIn == .idle {
                    LabeledContent("Last.fm refused this sign-in") { Button("Sign in again") { model.connectAccount() } }
                }
            } else if native.hasOwnKey || native.hasSharedKey, model.signIn == .idle {
                LabeledContent("Not signed in") { Button("Connect to Last.fm") { model.connectAccount() } }
            } else if model.signIn == .idle {
                Text("Enter an API key below to connect.").foregroundStyle(.secondary)
            }
            if model.signIn != .idle || model.signInMessage != nil { SignInProgress(model: model) }
            if let name = native.accountToConfirm { confirmation(name) }
        } header: {
            Text("Last.fm")
        }
        Section {
            Toggle("Send to Last.fm", isOn: Binding(get: { native.isSending }, set: model.setSending))
                .disabled(native.username == nil || native.needsSetup)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Note(text: "While this is off, plays are still recorded. They are sent when you turn it on again, unless they are older than 13 days.")
                if let message = model.accountMessage { Note(text: message, warns: true) }
            }
        }
        Section {
            if native.hasOwnKey {
                LabeledContent("Your own key is in use") { Button("Remove", action: model.removeOwnKey) }
            } else {
                OwnKeyFields(model: model)
            }
        } header: {
            Text("Your own API key")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Note(text: native.hasOwnKey ? "Removing the key also signs you out, because a sign-in belongs to one key."
                    : native.hasSharedKey ? "Optional. With your own key you do not depend on the key that all users of this app share. Last.fm gives keys to Pro subscribers."
                    : "This copy of the app has no key of its own. Last.fm gives keys to Pro subscribers.")
                Text("\(native.requests.formatted()) of \(native.requestAllowance.formatted()) requests to Last.fm used with this key on this Mac this month.")
                    .font(.caption).foregroundStyle(.tertiary).monospacedDigit()
            }
        }
    }

    private func confirmation(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Did the Python version scrobble to \(name)?").fontWeight(.medium)
            Note(text: "If so, plays it had not sent yet still go out. If not, they stay unsent and only new plays are scrobbled. Nothing is sent until you answer.")
            HStack(spacing: 8) {
                MainButton(title: "Yes, same account") { model.confirmAccount(isSame: true) }
                Button("No, only new plays") { model.confirmAccount(isSame: false) }
            }
        }
    }
}
