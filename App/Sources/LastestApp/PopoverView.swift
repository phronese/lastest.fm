import SwiftUI
import ViewerCore

struct PopoverView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.failure == nil, model.native?.needsSetup == true {
                FirstRunNotice(open: model.openSetup)
            } else if let status = model.status, model.failure == nil {
                overview(status)
                RecentList(status: status)
            } else {
                SetupNotice(model: model)
            }
            if let message = model.actionMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Metrics.margin).padding(.bottom, 8)
            }
            if let new = model.newVersion {
                NewVersionRow(number: new.number) { model.openPage(new.page) }
            }
            Divider().padding(.horizontal, Metrics.margin)
            Footer(model: model)
        }
        .environment(\.artwork, model.artwork)
        .environment(\.artworkVisible, model.isVisible)
        .frame(width: Metrics.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Everything that can come and go while the popover is open.
    private func overview(_ status: ViewerCore.Status) -> some View {
        let arrival = Motion.arrival(reduced: reduceMotion), problem = status.problems.first
        return VStack(alignment: .leading, spacing: 8) {
            if let playing = status.nowPlaying {
                NowPlayingRow(playing: playing, moving: model.isVisible).transition(arrival)
            }
            StatsLine(status: status)
            if let native = status.native, native.isPaused || !native.isSending, native.username != nil {
                PausedRow(isPaused: native.isPaused) { native.isPaused ? model.setPaused(false) : model.openAccount() }.transition(arrival)
            }
            if let problem { ProblemBar(problem: problem, act: model.act).transition(arrival) }
            if !status.toReview.isEmpty {
                ReviewRow(count: status.toReview.count, open: model.openReview).transition(arrival)
            }
        }
        .padding(.top, 8)
        .animation(Motion.content(reduced: reduceMotion), value: problem)
        .animation(Motion.content(reduced: reduceMotion), value: status.toReview.isEmpty)
        .animation(Motion.content(reduced: reduceMotion), value: status.nowPlaying == nil)
        .animation(Motion.content(reduced: reduceMotion), value: status.native?.isPaused)
    }
}

private struct NowPlayingRow: View {
    let playing: NowPlaying
    let moving: Bool
    @Environment(\.openURL) private var openURL

    /// A track that will not count is playing, but it is not being scrobbled.
    private var heading: String {
        switch playing.verdict {
        case .willScrobble, .counted: "Scrobbling now"
        case .tooShort, .noLength, .paused, .notSent, .leftToLastfmApp: "Playing now"
        }
    }

    private var symbol: String {
        switch playing.verdict {
        case .willScrobble: "clock"
        case .counted: "checkmark.circle.fill"
        case .tooShort, .noLength, .notSent, .leftToLastfmApp: "minus.circle"
        case .paused: "pause.circle"
        }
    }

    var body: some View {
        let url = LastfmLink.track(title: playing.title, artist: playing.artist)
        LinkRow(label: "\(heading): \(playing.title), \(playing.artist). \(Words.verdict(playing.verdict))",
                help: "\(playing.title), \(playing.artist)", radius: Metrics.cardRadius, resting: 0.045,
                action: url.map { url in { openURL(url) } }) { hovering in
            HStack(spacing: 12) {
                ArtworkTile(cover: playing.cover, size: 64, radius: Metrics.cardRadius - 8, showsLink: hovering).passive()
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        EqualiserBars(moving: moving)
                        Text(heading).font(.caption.weight(.semibold)).foregroundStyle(Color.accentRedText)
                    }
                    .padding(.bottom, 1)
                    .passive()
                    Text(playing.title).font(.headline).lineLimit(1).passive()
                    ArtistLink(artist: playing.artist).font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Image(systemName: symbol).symbolRenderingMode(.hierarchical)
                        Text(Words.verdict(playing.verdict))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
                    .passive()
                }
            }
            .padding(8)
        }
    }
}

/// Small label, large number: the header of a profile.
private struct StatsLine: View {
    let status: ViewerCore.Status

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            stat("Scrobbles today", status.sentToday.formatted())
            stat("This week", status.sentThisWeek.formatted())
            stat("iPhone checked", Words.phoneCheckShort(status)).help(Words.phoneCheck(status))
        }
        .padding(.horizontal, Metrics.margin)
        .padding(.vertical, 4)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ProblemBar: View {
    let problem: Problem
    let act: (Problem) -> Void

    private var button: String? {
        switch problem.action {
        case .openAccount: "Open settings"
        case .allowMusic: "Open System Settings"
        case .openMusic: "Open Music"
        case .dismissUnknown: "Got it"
        case .chooseOldFolder: "Choose the old folder"
        case nil: nil
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.accentRedText)
                .accessibilityLabel("Needs attention")
            VStack(alignment: .leading, spacing: 8) {
                Text(problem.text).fixedSize(horizontal: false, vertical: true)
                if let button { Button(button) { act(problem) }.controlSize(.small) }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(Color.accentRed.opacity(0.1), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .padding(.horizontal, Metrics.gutter)
        .help(problem.detail ?? "")
        .accessibilityElement(children: .contain)
    }
}

private struct ReviewRow: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        LinkRow(label: Words.review(count), help: "Decide which of these to scrobble", resting: 0.045, action: open) { _ in
            HStack(spacing: 8) {
                Circle().fill(Color.accentRed).frame(width: 7, height: 7).frame(width: 16)
                Text(Words.review(count))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(8)
            .passive()
        }
    }
}

private struct RecentList: View {
    let status: ViewerCore.Status

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recent tracks").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, Metrics.margin).padding(.top, 16).padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            if status.recent.isEmpty {
                Text("No scrobbles yet.").font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, Metrics.margin).padding(.vertical, 8)
            }
            ForEach(status.recent) { RecentRow(play: $0, now: status.generatedAt) }
        }
        .padding(.bottom, 8)
    }
}

struct RecentRow: View {
    let play: RecentPlay
    let now: Double
    var hovering = false  // only for pictures
    @Environment(\.openURL) private var openURL

    private var onMac: Bool { play.source == "mac" }

    private var label: String {
        ["\(play.title), \(play.artist)", Words.relative(play.ts, now: now, exact: play.exact),
         onMac ? "Mac" : "iPhone or iPad", Words.note(play.outcome)].compactMap(\.self).joined(separator: ", ")
    }

    var body: some View {
        let url = LastfmLink.track(title: play.title, artist: play.artist)
        LinkRow(label: label, help: "\(play.title), \(play.artist). \(Words.time(play.ts, now: now, exact: play.exact))",
                hovering: hovering, action: url.map { url in { openURL(url) } }) { hovering in
            HStack(spacing: 8) {
                ArtworkTile(cover: play.cover, size: 32, radius: Metrics.rowRadius - 4, showsLink: hovering).passive()
                VStack(alignment: .leading, spacing: 1) {
                    Text(play.title.isEmpty ? "No title" : play.title).lineLimit(1).passive()
                    ArtistLink(artist: play.artist).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(Words.relative(play.ts, now: now, exact: play.exact)).monospacedDigit()
                    HStack(spacing: 4) {
                        if let note = Words.note(play.outcome) { Text(note).fontWeight(.medium) }
                        Image(systemName: onMac ? "laptopcomputer" : "iphone").symbolRenderingMode(.hierarchical)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
                .passive()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }
}

/// Nothing is wrong, but less happens than usual, because somebody wanted it so.
private struct PausedRow: View {
    let isPaused: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isPaused ? "pause.circle.fill" : "minus.circle.fill").symbolRenderingMode(.hierarchical).frame(width: 16)
                .accessibilityHidden(true)
            Text(isPaused ? "Mac plays are paused" : "Sending is off")
            Spacer(minLength: 8)
            Button(isPaused ? "Resume" : "Open settings", action: action).controlSize(.small)
        }
        .font(.callout)
        .padding(8)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .padding(.horizontal, Metrics.gutter)
        .help(isPaused ? PauseText.help : "Plays are recorded, but not sent to Last.fm.")
    }
}

private struct NewVersionRow: View {
    let number: String
    let open: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").symbolRenderingMode(.hierarchical).frame(width: 16)
                .accessibilityHidden(true)
            Text("Version \(number) is available")
            Spacer(minLength: 8)
            Button("View", action: open).controlSize(.small).help("Open the download page on GitHub")
        }
        .font(.callout)
        .padding(8)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .padding(.horizontal, Metrics.gutter)
        .padding(.bottom, 8)
    }
}

enum PauseText {
    static let help = "Plays on this Mac during a pause are recorded, but never sent, including the song that is playing now. "
        + "Plays on your iPhone and iPad go on."
}

private struct FirstRunNotice: View {
    let open: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Record().frame(width: 48, height: 48)
            Text("Set up Lastest.fm to start scrobbling.").multilineTextAlignment(.center)
            MainButton(title: "Set up", action: open).controlSize(.large)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}

private struct SetupNotice: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 12) {
            if let failure = model.failure {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 28)).symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(failure).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Button("Open settings", action: model.openSettings)
                    .buttonStyle(.borderedProminent).tint(.accentRed).controlSize(.large)
            } else {
                ProgressView().controlSize(.small)
                Text("Reading the ledger.").foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}

private struct Footer: View {
    @ObservedObject var model: AppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 4) {
            if let profile = LastfmLink.profile(model.profileName) {
                Button { openURL(profile) } label: { Label("Open profile", systemImage: "person.crop.circle") }
                    .symbolRenderingMode(.hierarchical)
                    .help("Open your profile on Last.fm")
            }
            Button("Data from Last.fm") { openURL(LastfmLink.home) }.foregroundStyle(.secondary)
            Spacer()
            if let native = model.native, !native.needsSetup {
                Button { model.setPaused(!native.isPaused) } label: {
                    Image(systemName: native.isPaused ? "play.fill" : "pause.fill").symbolRenderingMode(.hierarchical)
                }
                .help((native.isPaused ? "Resume. " : "Pause. ") + PauseText.help)
                .accessibilityLabel(native.isPaused ? "Resume Mac plays" : "Pause Mac plays")
                .accessibilityHint(PauseText.help)
            }
            if model.checking { ProgressView().controlSize(.small).help("Checking for new plays") }
            Menu {
                Button("Check now", action: model.checkNow).disabled(model.checking || (model.mode == .python ? model.dataFolder == nil : model.native?.needsSetup != false))
                Divider()
                Button("Settings", action: model.openSettings)
                Button("About Lastest.fm", action: model.openAbout)
                Divider()
                Button("Quit") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape").font(.system(size: 13)).symbolRenderingMode(.hierarchical)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Menu")
        }
        .font(.subheadline)
        .buttonStyle(QuietButtonStyle())
        .padding(8)
    }
}
