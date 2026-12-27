import AppKit
import SwiftUI
import ViewerCore

/// The covers the views can show at once. Everything slow happens in the provider, away from the main thread.
@MainActor
final class ArtworkStore: ObservableObject {
    /// The user does not let the app read Music.
    @Published private(set) var musicDenied = false

    private let provider: ArtworkProvider?
    private let images = NSCache<NSString, NSImage>()

    init(provider: ArtworkProvider) {
        self.provider = provider
        images.countLimit = 300
    }

    convenience init(looksUp: Bool) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let folder = caches.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "fm.lastest.viewer")/artwork")
        self.init(provider: ArtworkProvider(folder: folder, looksUp: looksUp))
    }

    /// For tests and pictures: only these covers, by the key of the album, and nothing is looked for.
    init(images fixed: [String: NSImage], musicDenied: Bool = false) {
        provider = nil
        self.musicDenied = musicDenied
        for (key, image) in fixed { images.setObject(image, forKey: key as NSString) }
    }

    func cached(_ cover: Cover) -> NSImage? { images.object(forKey: cover.key as NSString) }

    func image(for cover: Cover) async -> NSImage? {
        if let image = cached(cover) { return image }
        guard let provider else { return nil }
        let data = await provider.thumbnail(for: cover)
        await readPermission(provider)
        guard let image = data.flatMap(NSImage.init(data:)) else { return nil }
        images.setObject(image, forKey: cover.key as NSString)
        return image
    }

    func setLooksUp(_ on: Bool) {
        guard let provider else { return }
        Task { await provider.setLooksUp(on) }
    }

    /// For Settings: whether the permission was given in the meantime. Shows no question.
    func checkPermission() async {
        guard let provider else { return }
        await provider.checkPermission()
        await readPermission(provider)
    }

    private func readPermission(_ provider: ArtworkProvider) async {
        let denied = await provider.musicDenied
        if denied != musicDenied { musicDenied = denied }
    }
}

extension EnvironmentValues {
    /// Without a store every tile stays a placeholder.
    @Entry var artwork: ArtworkStore?
    /// Whether somebody can see the tiles. Covers are only looked for then.
    @Entry var artworkVisible = true
}
