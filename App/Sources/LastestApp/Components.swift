import SwiftUI
import ViewerCore

/// The album cover, or a note as long as there is none. The size is fixed, so nothing moves when a cover arrives.
struct ArtworkTile: View {
    let cover: Cover?
    let size: CGFloat
    let radius: CGFloat
    /// Under the pointer an arrow appears: a click leaves the app.
    var showsLink = false

    @Environment(\.artwork) private var store
    @Environment(\.artworkVisible) private var visible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var found: Found?

    private struct Found { let key: String, image: NSImage }
    private struct Request: Equatable { let cover: Cover?, visible: Bool }

    /// Never the cover of the previous track, also not for a moment. A known cover is there at once.
    private var shown: Found? {
        guard let cover else { return nil }
        if let found, found.key == cover.key { return found }
        return store?.cached(cover).map { Found(key: cover.key, image: $0) }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous), shown = shown
        ZStack {
            placeholder(shape)
            if let shown {
                Image(nsImage: shown.image).resizable().interpolation(.high).scaledToFill()
                    .frame(width: size, height: size)
                    .overlay { if showsLink { link } }
                    .clipShape(shape)
                    // A hairline, so that a light cover does not run into the background.
                    .overlay(shape.strokeBorder(.primary.opacity(0.18), lineWidth: 0.5))
                    .id(shown.key)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: shown?.key)
        .accessibilityHidden(true)
        .task(id: Request(cover: cover, visible: visible)) {
            guard visible, let cover, let store, let image = await store.image(for: cover), !Task.isCancelled else { return }
            found = Found(key: cover.key, image: image)
        }
    }

    private var link: some View {
        ZStack {
            Color.black.opacity(0.45)
            Image(systemName: "arrow.up.right").font(.system(size: size * 0.4, weight: .medium)).foregroundStyle(.white)
        }
    }

    private func placeholder(_ shape: RoundedRectangle) -> some View {
        Image(systemName: showsLink ? "arrow.up.right" : "music.note")
            .font(.system(size: size * 0.4, weight: .medium))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(showsLink ? .primary : .secondary)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [.primary.opacity(0.07), .primary.opacity(0.15)], startPoint: .top, endPoint: .bottom),
                        in: shape)
            .overlay(shape.strokeBorder(.primary.opacity(0.06)))
    }
}

/// Three bars that move while a track plays. They stand still with Reduce Motion, and when nobody can see them.
struct EqualiserBars: View {
    let moving: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let resting = [0.55, 1.0, 0.7]
    private static let speeds = [5.3, 6.7, 4.4]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving || reduceMotion)) { timeline in
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<3, id: \.self) { bar in
                    Capsule().frame(width: 2.5, height: 10 * height(bar, at: timeline.date))
                }
            }
            .frame(height: 10, alignment: .bottom)
        }
        .foregroundStyle(Color.accentRed)
        .accessibilityHidden(true)
    }

    private func height(_ bar: Int, at date: Date) -> Double {
        guard moving, !reduceMotion else { return Self.resting[bar] }
        let t = date.timeIntervalSinceReferenceDate * Self.speeds[bar] + Double(bar) * 1.9
        return 0.62 + 0.22 * sin(t) + 0.16 * sin(t * 1.7)
    }
}

/// A row that is one big button, with room for a smaller button on top of it. Parts of the content that are only
/// there to be read are marked with `passive()`, so that a click on them reaches the row.
struct LinkRow<Content: View>: View {
    let label: String
    let help: String
    let radius: CGFloat
    let resting: Double
    let action: (() -> Void)?
    let content: (_ hovering: Bool) -> Content
    @State private var hovering: Bool

    /// `resting` is how visible the row is without the pointer. `hovering` is only for pictures.
    init(label: String, help: String, radius: CGFloat = Metrics.rowRadius, resting: Double = 0, hovering: Bool = false,
         action: (() -> Void)?, @ViewBuilder content: @escaping (_ hovering: Bool) -> Content) {
        self.label = label
        self.help = help
        self.radius = radius
        self.resting = resting
        self.action = action
        self.content = content
        _hovering = State(initialValue: hovering)
    }

    private var active: Bool { hovering && action != nil }

    var body: some View {
        content(active)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                Button { action?() } label: { Color.clear }
                    .buttonStyle(RowStyle(radius: radius, resting: resting, hovering: active))
                    .disabled(action == nil)
                    .help(help)
                    .accessibilityLabel(label)
            }
            .onHover { hovering = $0 }
            .padding(.horizontal, Metrics.gutter)
    }

    private struct RowStyle: ButtonStyle {
        let radius: CGFloat, resting: Double, hovering: Bool

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            shape.fill(.primary.opacity(resting + (configuration.isPressed ? 0.12 : hovering ? 0.06 : 0)))
                .contentShape(shape)
        }
    }
}

extension View {
    /// Only to be read: clicks go to the row behind it, and VoiceOver reads the label of the row.
    func passive() -> some View { allowsHitTesting(false).accessibilityHidden(true) }

    @ViewBuilder func linkPointer() -> some View {
        if #available(macOS 15, *) { pointerStyle(.link) } else { self }
    }
}

/// The name of an artist, which leads to the artist's page.
struct ArtistLink: View {
    let artist: String
    @Environment(\.openURL) private var openURL
    @State private var hovering = false

    var body: some View {
        if let url = LastfmLink.artist(artist) {
            Button { openURL(url) } label: { name.underline(hovering).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .linkPointer()
                .help("Open \(artist) on Last.fm")
        } else {
            name.passive()
        }
    }

    private var name: some View { Text(artist.isEmpty ? "No artist" : artist).lineLimit(1) }
}

/// A quiet button for the footer that lights up under the pointer.
struct QuietButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.08 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }
}
