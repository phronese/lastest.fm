import AppKit
import Foundation
import Testing
@testable import ViewerCore

private func cover(_ title: String = "Song", _ artist: String = "Band", _ album: String? = "Album", pid: String? = "00000000000000AA") throws -> Cover {
    try #require(Cover(title: title, artist: artist, album: album, pid: pid))
}

private func picture(_ width: Int = 300, _ height: Int = 300) throws -> Data {
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    return try #require(rep.representation(using: .png, properties: [:]))
}

/// A cache folder that disappears after the test.
private final class Folder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-tests-\(UUID().uuidString)")
    deinit { try? FileManager.default.removeItem(at: url) }
    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
}

private actor FakeMusic: MusicSource {
    var answer: MusicAnswer
    var allowed: Bool? = true
    private(set) var asked: [String] = []
    private var busy = false
    private(set) var overlapped = false

    init(_ answer: MusicAnswer) { self.answer = answer }
    func set(_ answer: MusicAnswer) { self.answer = answer }
    func mayRead() -> Bool? { allowed }

    func artwork(pid: String) async -> MusicAnswer {
        if busy { overlapped = true }
        busy = true
        asked.append(pid)
        try? await Task.sleep(for: .milliseconds(10))
        busy = false
        return answer
    }
}

/// Answers a search with one song, and any other address with an image.
private actor FakeWeb: CoverTransport {
    let song: String, image: Data
    var broken = false
    private(set) var searches: [(url: URL, at: ContinuousClock.Instant)] = []
    private(set) var downloads: [URL] = []

    init(artist: String = "Band", album: String = "Album", image: Data) {
        song = #"{"resultCount":1,"results":[{"artistName":"\#(artist)","collectionName":"\#(album)","trackName":"Song","#
            + #""artworkUrl100":"https://example.com/a/100x100bb.jpg"}]}"#
        self.image = image
    }

    func setBroken(_ on: Bool) { broken = on }

    func data(from url: URL) throws -> Data {
        if url.host == "itunes.apple.com" {
            searches.append((url, .now))
            if broken { throw URLError(.badServerResponse) }
            return Data(song.utf8)
        }
        downloads.append(url)
        return image
    }
}

private final class Clock: @unchecked Sendable {  // only used by one test at a time, between awaits
    var now = Date(timeIntervalSince1970: 1_800_000_000)
}

@Suite struct CoverTests {
    @Test func oneKeyForAnAlbum() throws {
        #expect(try cover("One").key == cover("Two", pid: nil).key)
        #expect(try cover("One", "BAND ", " album").key == cover("Two").key)
        #expect(try cover("One", "Other").key != cover("One").key)
        #expect(try cover("One", "Band", "Other").key != cover("One").key)
        #expect(try cover().key.wholeMatch(of: /[0-9a-f]{64}/) != nil)
    }

    @Test func withoutAlbumTheTitleCounts() throws {
        #expect(try cover("One", "Band", nil).key != cover("Two", "Band", nil).key)
        #expect(try cover("One", "Band", "").key == cover("One", "Band", nil).key)
        // A song called like an album is not that album.
        #expect(try cover("Album", "Band", nil).key != cover("Song", "Band", "Album").key)
        #expect(Cover(title: "", artist: "Band", album: "", pid: nil) == nil)
    }

    @Test func albumsNamedWithASign() throws {
        #expect(try cover("Song", "Band", "+").key != cover("Song", "Band", "=").key)
    }

    @Test func onlyARealPersistentID() throws {
        #expect(try cover(pid: "00000000000000ab").pid == "00000000000000AB")
        #expect(try cover(pid: "AB").pid == nil)
        #expect(try cover(pid: "\" & quit & \"0000").pid == nil)
    }
}

@Suite struct ArtworkCacheTests {
    private let folder = Folder()

    private func age(_ name: String, _ seconds: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)],
                                              ofItemAtPath: folder.url.appendingPathComponent(name).path)
    }

    @Test func oldestFilesGoFirst() throws {
        let cache = ArtworkCache(folder: folder.url, maxFiles: 3)
        for (i, key) in ["a", "b", "c"].enumerated() {
            cache.store(Data([1]), key)
            try age(key + ".jpg", Double(100 - i))
        }
        cache.store(Data([2]), "d")
        #expect(folder.files == ["b.jpg", "c.jpg", "d.jpg"])
        #expect(cache.data("a") == nil)
        #expect(cache.data("d") == Data([2]))
    }

    @Test func sizeIsLimitedToo() throws {
        let cache = ArtworkCache(folder: folder.url, maxBytes: 250)
        for (i, key) in ["a", "b", "c"].enumerated() {
            cache.store(Data(count: 100), key)
            try age(key + ".jpg", Double(100 - i))
        }
        cache.store(Data(count: 100), "d")
        #expect(folder.files == ["c.jpg", "d.jpg"])
    }

    @Test func aMissCountsForSevenDays() {
        let cache = ArtworkCache(folder: folder.url), day = 86400.0, start = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(!cache.isMissing("x", now: start))
        cache.storeMiss("x", now: start)
        #expect(cache.isMissing("x", now: start.addingTimeInterval(6.9 * day)))
        #expect(!cache.isMissing("x", now: start.addingTimeInterval(7.1 * day)))
        #expect(!cache.isMissing("y", now: start))
    }

    @Test func thumbnailsAreSmall() throws {
        let small = try #require(Thumbnail.jpeg(try picture(600, 300)))
        let rep = try #require(NSBitmapImageRep(data: small))
        #expect(rep.pixelsWide == 128 && rep.pixelsHigh == 64)
        #expect(small.starts(with: [0xFF, 0xD8]))
        #expect(Thumbnail.jpeg(Data("not an image".utf8)) == nil)
    }
}

@Suite struct AppleSearchTests {
    private func song(_ artist: String, _ album: String, _ title: String = "Song", art: String? = "https://example.com/100x100bb.jpg") -> AppleSearch.Song {
        AppleSearch.Song(artistName: artist, collectionName: album, trackName: title, artworkUrl100: art)
    }

    @Test(arguments: [
        ("Band", "Album", true), ("BÄND", "The album!", false), ("bånd", "ALBUM", true), ("Band feat. Guest", "Album", true),
        ("Band", "Album - Single", true), ("Band", "Album (Deluxe Edition)", true), ("Band", "Album [2011 Remaster]", true),
        ("Band", "Album (Live)", false), ("Bandits", "Album", false), ("Tribute to Band", "Album", false), ("Band", "Other", false),
    ])
    func matching(artist: String, album: String, matches: Bool) throws {
        #expect(try (AppleSearch.bestMatch([song(artist, album)], cover()) != nil) == matches)
    }

    @Test func exactAlbumGoesFirst() throws {
        let songs = [song("Band", "Album (Deluxe Edition)", "Deluxe"), song("Band", "Album", "Plain")]
        #expect(try AppleSearch.bestMatch(songs, cover())?.trackName == "Plain")
    }

    @Test func titleCountsWithoutAnAlbum() throws {
        let wanted = try cover("Song", "Band", nil)
        #expect(AppleSearch.bestMatch([song("Band", "Anything", "Song")], wanted) != nil)
        #expect(AppleSearch.bestMatch([song("Band", "Anything", "Another")], wanted) == nil)
    }

    @Test func andIsTheSameAsAnAmpersand() {
        #expect(AppleSearch.artist("Salt and Tin") == AppleSearch.artist("Salt & Tin"))
        #expect(AppleSearch.artist("Daft Fields") == "daftfields")  // "ft" inside a word is not a guest
    }

    @Test func aSongWithoutArtworkIsNoMatch() throws {
        #expect(try AppleSearch.bestMatch([song("Band", "Album", art: nil), song("Band", "Album", art: "http://example.com/a.jpg")], cover()) == nil)
    }

    @Test func query() throws {
        let url = try #require(AppleSearch.query(try cover("Song", "Salt & Tin", "A+B")))
        #expect(url.absoluteString == "https://itunes.apple.com/search?term=Salt%20%26%20Tin%20A%2BB&entity=song&limit=10")
        #expect(try AppleSearch.query(cover("Song", "", "Album")) == nil)
    }
}

@Suite struct MusicAnswerTests {
    private func answer(_ output: String, code: Int32 = 0, error: String = "") -> MusicAnswer {
        MusicApp.answer(code: code, output: Data(output.utf8), error: error)
    }

    @Test func output() {
        #expect(answer("«data tdtaFFD8FF00»\n") == .image(Data([0xFF, 0xD8, 0xFF, 0])))
        #expect(answer("«data tdtaFFD8FF") == .failed)
        #expect(answer("«data tdtaFFD8F»") == .failed)
        #expect(answer("none\n") == .none)
        #expect(answer("missing value\n") == .none)
        #expect(answer("not running\n") == .notRunning)
        #expect(answer("") == .failed)
    }

    @Test func errors() {
        #expect(answer("", code: 1, error: "Not authorized to send Apple events to Music. (-1743)") == .denied)
        #expect(answer("", code: 1, error: "Application isn’t running. (-600)") == .notRunning)
        #expect(answer("", code: 1, error: "Can’t get artwork 1. (-1728)") == .none)
        #expect(answer("", code: 1, error: "AppleEvent timed out. (-1712)") == .failed)
        #expect(answer("", code: 15) == .failed)
    }
}

@Suite struct ArtworkProviderTests {
    private let folder = Folder()
    private let clock = Clock()

    private func provider(_ music: FakeMusic, _ web: FakeWeb, looksUp: Bool = true, interval: Duration = .zero) -> ArtworkProvider {
        ArtworkProvider(cache: ArtworkCache(folder: folder.url), looksUp: looksUp, music: music, transport: web,
                        lookupInterval: interval, now: { [clock] in clock.now })
    }

    @Test func musicGoesFirstAndTheDiskRemembers() async throws {
        let music = FakeMusic(.image(try picture())), web = FakeWeb(image: try picture())
        let first = await provider(music, web).thumbnail(for: try cover("One"))
        #expect(first != nil)
        // After a restart, and for another track of the album, nobody is asked.
        #expect(await provider(music, web).thumbnail(for: try cover("Two", pid: "00000000000000BB")) == first)
        #expect(await music.asked == ["00000000000000AA"])
        #expect(await web.searches.isEmpty)
    }

    @Test func appleIsAskedWhenMusicHasNone() async throws {
        let music = FakeMusic(.none), web = FakeWeb(image: try picture())
        #expect(await provider(music, web).thumbnail(for: try cover()) != nil)
        #expect(await music.asked.count == 1)
        #expect(await web.searches.count == 1)
        #expect(await web.downloads == [URL(string: "https://example.com/a/200x200bb.jpg")])
    }

    @Test func aTrackWithoutAnIDGoesStraightToApple() async throws {
        let music = FakeMusic(.image(try picture())), web = FakeWeb(image: try picture())
        #expect(await provider(music, web).thumbnail(for: try cover(pid: nil)) != nil)
        #expect(await music.asked.isEmpty)
    }

    @Test func nothingIsSentWhenTheSettingIsOff() async throws {
        let music = FakeMusic(.none), web = FakeWeb(image: try picture())
        let provider = provider(music, web, looksUp: false)
        #expect(await provider.thumbnail(for: try cover()) == nil)
        #expect(await web.searches.isEmpty)
        await provider.setLooksUp(true)
        #expect(await provider.thumbnail(for: try cover()) != nil)
    }

    @Test func aMissingCoverIsNotAskedForAgainForAWeek() async throws {
        let music = FakeMusic(.none), web = FakeWeb(album: "Something else", image: try picture())
        let provider = provider(music, web)
        for _ in 0..<3 { #expect(await provider.thumbnail(for: try cover()) == nil) }
        #expect(await music.asked.count == 1)
        #expect(await web.searches.count == 1)
        clock.now += 8 * 86400
        _ = await provider.thumbnail(for: try cover())
        #expect(await music.asked.count == 2)
        #expect(await web.searches.count == 2)
    }

    @Test func deniedIsRememberedUntilItChanges() async throws {
        let music = FakeMusic(.denied), web = FakeWeb(image: try picture())
        let provider = provider(music, web)
        #expect(await !provider.musicDenied)
        #expect(await provider.thumbnail(for: try cover()) == nil)
        #expect(await provider.thumbnail(for: try cover("Other", "Band", "Other", pid: "00000000000000BB")) == nil)
        #expect(await provider.musicDenied)
        #expect(await music.asked.count == 1)
        #expect(await web.searches.isEmpty)
        await music.set(.image(try picture()))
        await provider.checkPermission()
        #expect(await provider.thumbnail(for: try cover()) != nil)
    }

    @Test func musicThatIsNotRunningIsNoMiss() async throws {
        let music = FakeMusic(.notRunning), web = FakeWeb(image: try picture())
        let provider = provider(music, web)
        #expect(await provider.thumbnail(for: try cover()) == nil)
        #expect(await web.searches.isEmpty)
        await music.set(.image(try picture()))
        #expect(await provider.thumbnail(for: try cover()) != nil)
    }

    @Test func aSourceThatFailsGetsAPause() async throws {
        let music = FakeMusic(.failed), web = FakeWeb(image: try picture())
        let provider = provider(music, web)
        for _ in 0..<2 { #expect(await provider.thumbnail(for: try cover()) == nil) }
        #expect(await music.asked.count == 1)
        clock.now += ArtworkProvider.pause + 1
        await music.set(.none)
        await web.setBroken(true)
        for _ in 0..<2 { #expect(await provider.thumbnail(for: try cover()) == nil) }
        #expect(await web.searches.count == 1)
        clock.now += ArtworkProvider.pause + 1
        await web.setBroken(false)
        #expect(await provider.thumbnail(for: try cover()) != nil)  // a failure is no miss
    }

    @Test func oneQuestionAtATimeAndOnePerAlbum() async throws {
        let music = FakeMusic(.image(try picture())), web = FakeWeb(image: try picture())
        let provider = provider(music, web)
        let covers = try (0..<12).map { try cover("Song \($0)", "Band", "Album \($0 % 4)", pid: String(format: "%016X", $0)) }
        await withTaskGroup(of: Bool.self) { group in
            for cover in covers { group.addTask { await provider.thumbnail(for: cover) != nil } }
            for await found in group { #expect(found) }
        }
        #expect(await music.asked.count == 4)
        #expect(await !music.overlapped)
    }

    @Test func lookupsAreSpacedOut() async throws {
        let music = FakeMusic(.none), web = FakeWeb(image: try picture())
        let provider = provider(music, web, interval: .milliseconds(100))
        let covers = try (0..<3).map { try cover("Song", "Band", "Other \($0)", pid: nil) }
        await withTaskGroup(of: Void.self) { group in
            for cover in covers { group.addTask { _ = await provider.thumbnail(for: cover) } }
        }
        let times = await web.searches.map(\.at)
        #expect(times.count == 3)
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= .milliseconds(95)) }
    }

    @Test func aTileThatWentAwayAsksNothing() async throws {
        let music = FakeMusic(.none), web = FakeWeb(image: try picture())
        let provider = provider(music, web), wanted = try cover()
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return await provider.thumbnail(for: wanted)
        }
        task.cancel()
        #expect(await task.value == nil)
        #expect(await music.asked.isEmpty)
    }
}
