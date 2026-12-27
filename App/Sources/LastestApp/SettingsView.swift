import SwiftUI
import ViewerCore

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var artwork: ArtworkStore

    init(model: AppModel) {
        self.model = model
        artwork = model.artwork
    }

    enum Part: String, CaseIterable { case general = "General", account = "Account" }

    var body: some View {
        Form {
            if model.mode == .native {
                Picker("Part of the settings", selection: $model.settingsPart) {
                    ForEach(Part.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } else {
                python
            }
            if model.mode == .native, model.settingsPart == .account {
                AccountSettings(model: model)
            } else {
                general
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .ownKeyOffer(model)
        .task { await artwork.checkPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await artwork.checkPermission() }  // back from System Settings
        }
    }

    @ViewBuilder private var python: some View {
        Section {
            LabeledContent("Data folder") {
                HStack(spacing: 8) {
                    Text(model.dataFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Not chosen")
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(model.dataFolder ?? "")
                    Button("Choose", action: choose)
                }
            }
            if model.dataFolder != nil {
                LabeledContent("Scrobble without Python") { Button("Move from the Python version", action: model.openMove) }
            }
        } header: {
            Text("Scrobbler")
        } footer: {
            if let failure = model.failure {
                note(failure, symbol: "exclamationmark.triangle.fill")
            } else {
                note("The folder of the scrobbler, with run.py and the folder state in it.")
            }
        }
        Section {
            TextField("Username", text: $model.username, prompt: Text("Your username"))
        } header: {
            Text("Last.fm")
        } footer: {
            note("Only for the link to your profile. The app does not sign in.")
        }
    }

    @ViewBuilder private var general: some View {
        Section {
            Toggle("Look up missing covers at Apple", isOn: $model.looksUpCovers)
        } header: {
            Text("Cover art")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                note("Covers come from Music. For a track without one, this sends the artist and the album or title to Apple.")
                if artwork.musicDenied {
                    note("Allow Lastest.fm to read Music in System Settings > Privacy & Security > Automation.",
                         symbol: "exclamationmark.triangle.fill")
                }
            }
        }
        Section {
            Toggle("Launch at login", isOn: Binding(get: { model.launchesAtLogin }, set: model.setLaunchAtLogin))
            Toggle("Look for new versions", isOn: $model.looksForNewVersion)
        } header: {
            Text("General")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                note("Once a day this asks GitHub for the newest version. Nothing is installed by itself.")
                if let error = model.loginError { note(error, symbol: "exclamationmark.triangle.fill") }
            }
        }
    }

    private func note(_ text: String, symbol: String? = nil) -> some View { Note(text: text, warns: symbol != nil) }

    private func choose() {
        if let url = AppModel.askForFolder("Choose the folder of the scrobbler") { model.setDataFolder(url.path) }
    }
}

struct AboutView: View {
    var body: some View {
        VStack(spacing: 0) {
            Record().frame(width: 88, height: 88).padding(.bottom, 16)
            Text("Lastest.fm").font(.title2.weight(.semibold))
            Text("An Apple Music scrobbler for Last.fm.").padding(.top, 2)
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text("Version \(version)").font(.subheadline).foregroundStyle(.secondary).padding(.top, 4)
            }
            Text("Independent project, not affiliated with or endorsed by Last.fm. Last.fm is a trademark of Last.fm Limited.")
                .font(.subheadline).foregroundStyle(.secondary).padding(.top, 16)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 32)
        .padding(.top, 16)
        .padding(.bottom, 32)
        .frame(width: 320)
    }
}

/// The menu bar mark in full: a black record with a red label.
struct Record: View {
    var body: some View {
        GeometryReader { space in
            let size = space.size.width
            ZStack {
                Circle().fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.08)], startPoint: .top, endPoint: .bottom))
                ForEach([0.86, 0.72, 0.58], id: \.self) { part in
                    Circle().stroke(.white.opacity(0.08), lineWidth: 1).frame(width: size * part)
                }
                ForEach([200.0, 20.0], id: \.self) { angle in
                    Circle().trim(from: 0, to: 0.15)
                        .stroke(.white.opacity(0.35), style: StrokeStyle(lineWidth: size * 0.035, lineCap: .round))
                        .frame(width: size * 0.72)
                        .rotationEffect(.degrees(angle))
                }
                Circle().fill(Color.accentRed).frame(width: size * 0.36)
                Circle().fill(Color(white: 0.96)).frame(width: size * 0.08)
            }
            .overlay(Circle().strokeBorder(.white.opacity(0.14)))
        }
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
        .accessibilityHidden(true)
    }
}
