import Foundation

/// Finds the cover of a play: first on disk, then in the Music app, and then, for a track without a cover in the
/// library, at Apple. Each source gets one question at a time.
public actor ArtworkProvider {
    /// After a source did not answer it is left alone for this long.
    static let pause = 300.0

    /// The user does not let this app read Music. It is not asked again until the permission changes.
    public private(set) var musicDenied = false

    private let cache: ArtworkCache
    private let music: any MusicSource
    private let apple: AppleSearch
    private let lookupInterval: Duration
    private let now: @Sendable () -> Date
    private var looksUp: Bool
    private let musicTurn = Turn(), appleTurn = Turn()
    private var musicPausedUntil = Date.distantPast, applePausedUntil = Date.distantPast
    private var lastLookup: ContinuousClock.Instant?

    public init(folder: URL, looksUp: Bool, music: any MusicSource = MusicApp(), transport: any CoverTransport = WebTransport()) {
        self.init(cache: ArtworkCache(folder: folder), looksUp: looksUp, music: music, transport: transport)
    }

    init(cache: ArtworkCache, looksUp: Bool, music: any MusicSource, transport: any CoverTransport,
         lookupInterval: Duration = .seconds(1), now: @escaping @Sendable () -> Date = { Date() }) {
        self.cache = cache
        self.looksUp = looksUp
        self.music = music
        self.apple = AppleSearch(transport: transport)
        self.lookupInterval = lookupInterval
        self.now = now
    }

    public func setLooksUp(_ on: Bool) { looksUp = on }

    /// Looks whether the permission was given in the meantime.
    public func checkPermission() async {
        if let allowed = await music.mayRead() { musicDenied = !allowed }
    }

    /// A small JPEG, or nil when there is no cover (yet). Cancel the task when the tile is no longer on screen: a
    /// question that still waits for its turn is then not asked.
    public func thumbnail(for cover: Cover) async -> Data? {
        if let data = cache.data(cover.key) { return data }
        if cover.pid != nil {
            await musicTurn.take()
            let data = await askMusic(cover)
            await musicTurn.pass()
            if let data { return data }
        }
        guard mayLookUp(cover) else { return nil }
        await appleTurn.take()
        let data = await askApple(cover)
        await appleTurn.pass()
        return data
    }

    private func askMusic(_ cover: Cover) async -> Data? {
        // While this waited for its turn, another track of the album may have brought the cover.
        if let data = cache.data(cover.key) { return data }
        guard let pid = cover.pid, !Task.isCancelled, !musicDenied, now() >= musicPausedUntil,
              !cache.isMissing(Self.musicMiss(pid), now: now()) else { return nil }
        switch await music.artwork(pid: pid) {
        case .image(let image):
            if let data = keep(image, cover) { return data }
            cache.storeMiss(Self.musicMiss(pid), now: now())
        case .none: cache.storeMiss(Self.musicMiss(pid), now: now())
        case .denied: musicDenied = true
        case .failed: musicPausedUntil = now().addingTimeInterval(Self.pause)
        case .notRunning: break
        }
        return nil
    }

    /// Only for a track that is known to have no cover in the library. When Music could not be asked, the cover may
    /// well be there, and then nothing is sent to Apple.
    private func mayLookUp(_ cover: Cover) -> Bool {
        looksUp && !Task.isCancelled && now() >= applePausedUntil && !cache.isMissing(Self.appleMiss(cover), now: now())
            && (cover.pid.map { cache.isMissing(Self.musicMiss($0), now: now()) } ?? true)
    }

    private func askApple(_ cover: Cover) async -> Data? {
        if let data = cache.data(cover.key) { return data }
        guard mayLookUp(cover) else { return nil }
        if let lastLookup { try? await Task.sleep(until: lastLookup + lookupInterval, clock: .continuous) }
        guard mayLookUp(cover) else { return nil }
        lastLookup = .now
        do {
            if let image = try await apple.artwork(for: cover), let data = keep(image, cover) { return data }
            cache.storeMiss(Self.appleMiss(cover), now: now())
        } catch {
            // A tile that went away also ends here, and that says nothing about Apple.
            if !Task.isCancelled { applePausedUntil = now().addingTimeInterval(Self.pause) }
        }
        return nil
    }

    private func keep(_ image: Data, _ cover: Cover) -> Data? {
        guard let data = Thumbnail.jpeg(image) else { return nil }
        cache.store(data, cover.key)
        return data
    }

    private static func musicMiss(_ pid: String) -> String { "music-" + pid }
    private static func appleMiss(_ cover: Cover) -> String { "apple-" + cover.key }
}

/// Lets one task through at a time, in order of arrival.
private actor Turn {
    private var taken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        guard taken else { return taken = true }
        await withCheckedContinuation { waiting.append($0) }
    }

    func pass() {
        if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() }
    }
}
