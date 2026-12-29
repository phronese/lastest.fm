import Foundation
import Testing
@testable import ViewerCore

private let T = 1_800_000_000.0

@MainActor
struct ReconnectTests {
    private let w = NativeWorld()

    /// Signed in and started, with a check that found no connection.
    private func goOffline() async throws {
        try await w.signIn()
        try await w.engine.start()
        w.lastfm.isOffline.value = true
        try await w.check(at: T + 5)
        #expect(try await kinds() == [.offline])
    }

    private func kinds() async throws -> [ViewerCore.Problem.Kind] { try await w.engine.status().problems.map(\.kind) }

    /// Checks like `NativeRuntime` does, and counts.
    private func reconnect(settle: Duration = .milliseconds(1), first: Duration = .milliseconds(1), longest: Duration = .milliseconds(5),
                           checks: Box<Int>) -> Reconnect {
        let engine = w.engine!
        let made = Box<Reconnect?>(nil)
        let new = Reconnect(settle: settle, first: first, longest: longest, isOffline: { await engine.isOffline() }) {
            checks.value += 1
            Task {
                await engine.check()
                await made.value?.checked()
            }
        }
        made.value = new
        return new
    }

    private func eventually(_ condition: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func theErrorGoesAwayWhenTheNetworkComesBack() async throws {
        try await goOffline()
        let checks = Box(0)
        let reconnect = reconnect(first: .seconds(3600), longest: .seconds(3600), checks: checks)
        reconnect.networkChanged(isUp: false)
        await reconnect.checked()
        w.lastfm.isOffline.value = false
        reconnect.networkChanged(isUp: true)
        #expect(try await eventually { try await kinds().isEmpty })
        #expect(checks.value == 1)
        reconnect.stop()
    }

    /// Wi-Fi stays up while the router has no internet, so macOS reports no change.
    @Test func theErrorGoesAwayWithoutANetworkChange() async throws {
        try await goOffline()
        let checks = Box(0)
        let reconnect = reconnect(checks: checks)
        await reconnect.checked()
        #expect(try await eventually { checks.value >= 3 })
        #expect(try await kinds() == [.offline])
        w.lastfm.isOffline.value = false
        #expect(try await eventually { try await kinds().isEmpty })
        reconnect.stop()
    }

    @Test func withoutANetworkNothingIsTried() async throws {
        try await goOffline()
        let checks = Box(0)
        let reconnect = reconnect(checks: checks)
        reconnect.networkChanged(isUp: false)
        await reconnect.checked()
        try await Task.sleep(for: .milliseconds(100))
        #expect(checks.value == 0)
    }

    @Test func aNetworkChangeWithoutTheErrorAsksNothing() async throws {
        try await w.signIn()
        try await w.engine.start()
        try await w.check(at: T + 5)
        let checks = Box(0)
        let reconnect = reconnect(checks: checks)
        reconnect.networkChanged(isUp: true)
        await reconnect.checked()
        try await Task.sleep(for: .milliseconds(100))
        #expect(checks.value == 0)
    }

    @Test func theWaitGrowsToALimit() {
        let reconnect = Reconnect(isOffline: { true }, check: {})
        #expect((0..<7).map { reconnect.wait(after: $0) } == [15, 30, 60, 120, 240, 300, 300].map { .seconds($0) })
    }
}
