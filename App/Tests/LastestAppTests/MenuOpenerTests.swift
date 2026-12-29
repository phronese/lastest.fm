import AppKit
import Testing
@testable import LastestApp

/// The menu closed at once when macOS made the app active during the first click.
@MainActor @Suite(.serialized) struct MenuOpenerTests {
    @MainActor private final class World { var active = false, opened = 0 }

    private func becomeActive(_ w: World) {
        w.active = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @Test func opensOnceWhenTheAppIsActive() async throws {
        let w = World()
        w.active = true
        let opener = MenuOpener(isActive: { w.active }, activate: { Issue.record("not needed") })
        opener.open { w.opened += 1; return true }
        try await Task.sleep(for: .seconds(0.5))
        #expect(w.opened == 1)
    }

    @Test func waitsUntilTheAppIsActive() async throws {
        let w = World()
        var asked = 0, activeAtOpening = false
        let opener = MenuOpener(isActive: { w.active }, activate: { asked += 1 })
        opener.open { w.opened += 1; activeAtOpening = w.active; return true }
        try await Task.sleep(for: .seconds(0.05))
        #expect(w.opened == 0 && asked == 1)
        becomeActive(w)
        try await Task.sleep(for: .seconds(0.3))
        #expect(w.opened == 1 && activeAtOpening)
    }

    @Test func opensAnywayWhenMacOSRefuses() async throws {
        let w = World()
        let opener = MenuOpener(isActive: { w.active }, activate: {})
        opener.open { w.opened += 1; return true }
        try await Task.sleep(for: .seconds(0.8))
        #expect(w.opened == 1)
    }

    /// `isActive` can already be true before macOS is done. During the menu or just after it, both happen.
    @Test(arguments: [true, false]) func opensAgainWhenBecomingActiveClosedIt(during: Bool) async throws {
        let w = World()
        w.active = true
        let opener = MenuOpener(isActive: { w.active }, activate: {})
        opener.open {
            w.opened += 1
            if w.opened == 1 {
                if during { becomeActive(w) } else {
                    let late = Timer(timeInterval: 0.02, repeats: false) { _ in MainActor.assumeIsolated { becomeActive(w) } }
                    RunLoop.main.add(late, forMode: .common)
                }
            }
            return false
        }
        try await Task.sleep(for: .seconds(0.7))
        #expect(w.opened == 2)
    }

    @Test func staysClosedWhenTheUserClosedIt() async throws {
        let w = World()
        w.active = true
        let opener = MenuOpener(isActive: { w.active }, activate: {})
        opener.open { w.opened += 1; return false }
        try await Task.sleep(for: .seconds(0.5))
        #expect(w.opened == 1)
        opener.open { w.opened += 1; return true }
        try await Task.sleep(for: .seconds(0.3))
        #expect(w.opened == 2)
    }
}
