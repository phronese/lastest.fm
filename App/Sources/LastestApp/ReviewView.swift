import SwiftUI
import ViewerCore

struct ReviewView: View {
    @ObservedObject var model: AppModel
    @State private var showOnLastfm = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let groups = groupHeld(model.status?.held ?? [])
        let open = groups.filter { $0.reason != .onLastfm }
        VStack(spacing: 0) {
            if let message = model.reviewMessage {
                Label(message, systemImage: "info.circle.fill")
                    .symbolRenderingMode(.hierarchical)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
                    .padding(.horizontal, 24).padding(.top, 16)
                    .transition(Motion.arrival(reduced: reduceMotion))
            }
            if let failure = model.failure {
                notice("exclamationmark.triangle", failure, nil)
            } else if groups.isEmpty {
                notice("checkmark.circle", "Nothing to review", "Plays that the scrobbler is not sure about appear here.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Text(open.isEmpty ? "Nothing to decide. These plays are on Last.fm already."
                            : "You do not have to decide. A play that you leave alone lapses after 13 days and is never scrobbled.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(open) { GroupView(group: $0, model: model) }
                        if let done = groups.first(where: { $0.reason == .onLastfm }) {
                            DisclosureGroup(isExpanded: $showOnLastfm) {
                                GroupView(group: done, model: model).padding(.top, 8)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(done.reason.title).font(.headline)
                                    Text(done.plays.count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(Motion.content(reduced: reduceMotion), value: model.status?.held)
                }
            }
        }
        .animation(Motion.content(reduced: reduceMotion), value: model.reviewMessage)
        .environment(\.artwork, model.artwork)
        .environment(\.artworkVisible, model.reviewIsVisible)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 320, idealHeight: 480)
    }

    private func notice(_ symbol: String, _ title: String, _ text: String?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 36, weight: .light)).symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary).padding(.bottom, 4).accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            if let text { Text(text).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct GroupView: View {
    let group: HeldGroup
    @ObservedObject var model: AppModel
    @State private var confirms = false
    /// The plays that were on screen at the click. A play that arrives while the question is open is not approved unseen.
    @State private var asked: [HeldPlay] = []

    private var decidable: Bool { group.reason != .onLastfm }
    private var ids: [Int64] { group.plays.map(\.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    if decidable { Text(group.reason.title).font(.headline).accessibilityAddTraits(.isHeader) }
                    Text(group.reason.explanation).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                // For a single play the button in its row is enough.
                if !decidable || group.plays.count > 1 {
                    Button("Skip all") { model.skip(ids) }
                        .buttonStyle(QuietButtonStyle())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .disabled(ids.allSatisfy(model.deciding.contains))
                        .help(decidable ? "Never scrobble these plays" : "Remove these plays from the list")
                }
                if group.canScrobbleAll {
                    Button("Scrobble all") {
                        asked = group.plays
                        confirms = true
                    }
                    .fixedSize()
                    .disabled(ids.allSatisfy(model.deciding.contains))
                    .help("Scrobble these \(group.plays.count) plays")
                    .padding(.trailing, 12)
                    .confirmationDialog("Scrobble these \(asked.count) plays?", isPresented: $confirms) {
                        Button("Scrobble \(asked.count) plays") { model.approve(asked.map(\.id)) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(scrobbleAllWarning(asked))
                    }
                }
            }
            // Lazy, so that covers are only looked for in rows that are on screen.
            LazyVStack(spacing: 0) {
                ForEach(Array(group.plays.enumerated()), id: \.element.id) { index, play in
                    if index > 0 { Divider().padding(.leading, 48).padding(.trailing, 12) }
                    row(play)
                }
            }
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        }
    }

    private func row(_ play: HeldPlay) -> some View {
        let now = model.status?.generatedAt ?? play.ts
        return HStack(spacing: 8) {
            ArtworkTile(cover: play.cover, size: 32, radius: Metrics.cardRadius - 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(play.title.isEmpty ? "No title" : play.title).lineLimit(1)
                Text(play.artist.isEmpty ? "No artist" : play.artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Words.time(play.ts, now: now, exact: play.exact)).monospacedDigit()
                if decidable { Text(Words.daysLeft(play.daysLeft(now: now))) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize()
            .padding(.trailing, 4)
            if decidable {
                Button("Skip") { model.skip([play.id]) }.help("Never scrobble this play")
                Button("Scrobble") { model.approve([play.id]) }.buttonStyle(.borderedProminent).tint(.accentRed)
            }
        }
        .disabled(model.deciding.contains(play.id))
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .padding(.vertical, 8)
        .help(play.reason)
    }
}
