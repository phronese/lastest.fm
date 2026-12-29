import AppKit
import SwiftUI
import Testing
import ViewerCore
@testable import LastestApp

/// Lays out every view with made-up plays. With LASTEST_RENDER=<folder> it also saves pictures to look at.
@MainActor @Suite struct RenderTests {
    private static let now = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 15 * 3600

    private static func status(quiet: Bool) -> ViewerCore.Status {
        let songs = [("Paper Lanterns", "The Quiet Hours"), ("Northbound", "Mara Veld"), ("Glass Harbour", "Tin Orchard"),
                     ("A Very Long Song Title That Does Not Fit in the Popover", "An Orchestra With an Equally Long Name"),
                     ("Salt", "Low Meridian"), ("Second Window", "Mara Veld"), ("Kites", "Tin Orchard"), ("Undertow", "Low Meridian")]
        let outcomes: [RecentPlay.Outcome] = quiet ? [.waiting, .sent, .sent, .sent, .sent, .skipped, .sent, .sent]
            : [.waiting, .review, .sent, .onLastfm, .sent, .skipped, .unknown, .sent]
        let recent = songs.enumerated().map { i, song in
            RecentPlay(id: Int64(i), source: i % 3 == 1 ? "counts" : "mac", ts: now - Double(i * i) * 1400 - 180, exact: i != 1 && i != 7,
                       title: song.0, artist: song.1, outcome: outcomes[i])
        }
        let reasons = ["listener was not running, cannot subtract Mac plays", "listener was not running, cannot subtract Mac plays",
                       "new track with an existing count", "already on Last.fm", "already on Last.fm"]
        let held = quiet ? [] : reasons.enumerated().map { i, reason in
            HeldPlay(id: Int64(i), source: "counts", ts: now - Double(i) * 200_000 - 5000, exact: i != 1,
                     title: songs[i].0, artist: songs[i].1, reason: reason)
        }
        return Status(generatedAt: now, counts: ["sent": 23], sentToday: 23, sentThisWeek: 141, lastSnapshot: now - 3300, lastRun: now - 300,
                      listenerAlive: now - 10,
                      nowPlaying: NowPlaying(title: quiet ? songs[3].0 : "Harvest Moonlight", artist: quiet ? songs[3].1 : "The Quiet Hours", listened: 130, duration: 240,
                                             verdict: quiet ? .counted : .willScrobble),
                      problems: quiet ? [] : [Problem(kind: .listenerSilent, text: "Plays on this Mac are not being recorded right now.")],
                      held: held, recent: recent)
    }

    @Test func everyView() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            let end = dark ? "-dark" : ""
            for quiet in [true, false] {
                let model = AppModel(status: Self.status(quiet: quiet), username: "someone", dataFolder: "/data")
                try draw(PopoverView(model: model), "popover-\(quiet ? "quiet" : "busy")" + end, dark)
                try draw(ReviewView(model: model).frame(width: 560, height: 480), "review-\(quiet ? "quiet" : "busy")" + end, dark)
                try draw(SettingsView(model: model), "settings" + end, dark)
            }
            try draw(PopoverView(model: AppModel(status: nil, failure: EngineError.noFolder.localizedDescription)), "popover-setup" + end, dark)
            try draw(PopoverView(model: AppModel(status: Status(generatedAt: Self.now))), "popover-empty" + end, dark)
            let outdated = AppModel(status: Self.status(quiet: true), username: "someone", dataFolder: "/data")
            outdated.newVersion = NewVersion(number: "0.2.0", page: NewVersion.latest)
            try draw(PopoverView(model: outdated), "popover-new-version" + end, dark)
            try draw(AboutView(), "about" + end, dark)
            try draw(Footer(model: AppModel(status: Self.status(quiet: true), username: "someone", dataFolder: "/data"), showsMenu: true).frame(width: Metrics.width), "footer-menu" + end, dark)
            var left = Self.status(quiet: true)
            left.problems = [Problem(kind: .lastfmApp, text: "The Last.fm app is running, so plays on this Mac are left to it. "
                + "To let Lastest.fm scrobble them, quit the Last.fm app. iPhone and iPad plays are still scrobbled.")]
            left.nowPlaying?.verdict = .leftToLastfmApp
            for i in left.recent.indices where left.recent[i].source == "mac" && i < 4 { left.recent[i].outcome = .leftToLastfmApp }
            try draw(PopoverView(model: AppModel(status: left, username: "someone", dataFolder: "/data")), "popover-lastfm-app" + end, dark)
            let row = Self.status(quiet: true).recent[1]
            try draw(RecentRow(play: row, now: Self.now, hovering: true).frame(width: 320).padding(.vertical, 8), "row-hover" + end, dark)
            let glyphs = HStack(spacing: 14) {
                ForEach(IconState.allCases, id: \.self) { state in
                    Image(nsImage: Glyph.menuBar(state)).foregroundStyle(.primary)
                    Image(nsImage: Glyph.menuBar(state)).resizable().frame(width: 72, height: 72).foregroundStyle(.primary)
                }
            }.padding()
            try draw(glyphs, "glyphs" + end, dark)
        }
    }

    @Test func gearMenu() throws {
        let model = AppModel(status: Self.status(quiet: true), dataFolder: "/data")
        var opened: [String] = []
        model.openSettings = { opened.append("settings") }
        model.openAbout = { opened.append("about") }
        let choices = GearMenu.choices(model)
        #expect(choices.map(\.title) == ["Check now", "Settings", "About Lastest.fm", "Quit"])
        #expect(choices.filter { !$0.isEnabled }.isEmpty)
        choices[1].act()
        choices[2].act()
        #expect(opened == ["settings", "about"])
        #expect(GearMenu.choices(AppModel(status: nil))[0].isEnabled == false)
    }

    /// Through a real window: one click opens the choices, they stay open, and a click on one works.
    @Test func gearMenuStaysOpenAfterOneClick() throws {
        _ = NSApplication.shared
        let model = AppModel(status: Self.status(quiet: true), dataFolder: "/data")
        var opened = 0
        model.openSettings = { opened += 1 }
        let host = NSHostingView(rootView: Footer(model: model).frame(width: Metrics.width))
        let closed = host.fittingSize.height
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.close() }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        func click(_ x: CGFloat, fromTop y: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: host.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)))
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            settle()
        }
        settle()
        let gear = Metrics.width - 24
        try click(gear, fromTop: 20)
        let open = host.fittingSize.height
        #expect(open > closed + 80)
        // This is what closed the macOS menu
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        settle()
        #expect(host.fittingSize.height == open)
        try click(60, fromTop: 72)  // Settings
        #expect(opened == 1 && host.fittingSize.height == closed)
        try click(gear, fromTop: 20)
        #expect(host.fittingSize.height == open)
        try click(gear, fromTop: 20)
        #expect(host.fittingSize.height == closed)
    }

    /// The artist is a button on top of a row that is a button too. Each must get its own clicks.
    @Test func clicksReachTheRightPage() throws {
        _ = NSApplication.shared
        final class Opened { var urls: [String] = [] }
        let opened = Opened()
        let play = RecentPlay(id: 1, source: "mac", ts: Self.now - 200, exact: true, title: "Northbound", artist: "Mara Veld", outcome: .sent)
        let row = RecentRow(play: play, now: Self.now).frame(width: 320).environment(\.openURL, OpenURLAction { url in
            opened.urls.append(url.absoluteString)
            return .handled
        })
        let host = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        // Clicks only arrive in a window that is open. This one is far outside every screen.
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func click(_ x: CGFloat, fromTop y: CGFloat) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: host.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1) else { return }
                window.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
        let track = "https://www.last.fm/music/Mara+Veld/_/Northbound", artist = "https://www.last.fm/music/Mara+Veld"
        click(75, fromTop: 13)   // the title
        click(75, fromTop: 30)   // the artist
        click(200, fromTop: 20)  // the empty middle
        click(32, fromTop: 20)   // the tile
        #expect(opened.urls == [track, artist, track, track])
    }

    /// Made-up covers: gradients, one of them nearly white to see its edge. One track has none.
    @Test func covers() throws {
        _ = NSApplication.shared
        for dark in [false, true] {
            for quiet in [true, false] {
                var status = Self.status(quiet: quiet)
                status.nowPlaying?.album = "Now"
                for i in status.recent.indices { status.recent[i].album = "Album \(i)" }
                for i in status.held.indices { status.held[i].album = "Album \(i)" }
                var images: [String: NSImage] = [:]
                for (i, cover) in ([status.nowPlaying?.cover] + status.recent.map(\.cover) + status.held.map(\.cover)).enumerated() where i != 5 {
                    if let cover, images[cover.key] == nil { images[cover.key] = Self.gradient(i) }
                }
                let model = AppModel(status: status, username: "someone", dataFolder: "/data", artwork: ArtworkStore(images: images, musicDenied: true))
                let end = (quiet ? "" : "-busy") + (dark ? "-dark" : "")
                try draw(PopoverView(model: model), "popover-covers" + end, dark)
                try draw(ReviewView(model: model).frame(width: 560, height: 480), "review-covers" + end, dark)
                try draw(SettingsView(model: model), "settings-denied" + end, dark)
                let row = RecentRow(play: status.recent[1], now: Self.now, hovering: true).environment(\.artwork, model.artwork)
                try draw(row.frame(width: 320).padding(.vertical, 8), "row-hover-cover" + end, dark)
            }
        }
    }

    private static func gradient(_ i: Int) -> NSImage {
        NSImage(size: NSSize(width: 128, height: 128), flipped: false) { rect in
            let light = i == 3, hue = CGFloat(i * 3 % 10) / 10
            NSGradient(starting: NSColor(hue: hue, saturation: light ? 0.02 : 0.7, brightness: light ? 1 : 0.9, alpha: 1),
                       ending: NSColor(hue: hue + 0.08, saturation: light ? 0.04 : 0.8, brightness: light ? 0.97 : 0.45, alpha: 1))?
                .draw(in: rect, angle: -60)
            return true
        }
    }

    /// Only rows that are on screen ask for a cover, and nobody asks while the window is closed.
    @Test func onlyVisibleRowsAskForACover() async throws {
        _ = NSApplication.shared
        let held = (0..<60).map { i in
            HeldPlay(id: Int64(i), source: "counts", ts: Self.now - Double(i) * 1000, exact: true, title: "Song \(i)", artist: "Mara Veld",
                     reason: "new track with an existing count", album: "Album \(i)", pid: String(format: "%016X", i))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lastest-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let music = EmptyMusic()
        let store = ArtworkStore(provider: ArtworkProvider(folder: folder, looksUp: false, music: music))
        let model = AppModel(status: ViewerCore.Status(generatedAt: Self.now, held: held), artwork: store)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 560, height: 480), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReviewView(model: model))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await music.asked == 0)
        model.reviewIsVisible = true
        try await Task.sleep(for: .milliseconds(800))
        let asked = await music.asked
        #expect(asked > 3 && asked < 30)
    }

    private actor EmptyMusic: MusicSource {
        var asked = 0
        func artwork(pid: String) -> MusicAnswer { asked += 1; return .none }
        func mayRead() -> Bool? { true }
    }

    private func draw(_ view: some View, _ name: String, _ dark: Bool) throws {
        let host = NSHostingView(rootView: view.environment(\.controlActiveState, .key)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(host.fittingSize.width > 100 && host.fittingSize.height > 30)
        guard let folder = ProcessInfo.processInfo.environment["LASTEST_RENDER"] else { return }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
    }
}
