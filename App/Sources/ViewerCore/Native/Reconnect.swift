import Foundation

/// Checks again soon after a check that could not reach Last.fm, so that the message about it goes away by itself.
///
/// Right after the network comes back, and also at growing intervals while there is a network: when only the internet
/// behind the router was gone, macOS reports no change. Every try counts toward the monthly requests, hence the growing.
@MainActor
final class Reconnect {
    private let settle: Duration
    private let first: Duration
    private let longest: Duration
    private let isOffline: @MainActor () async -> Bool
    private let check: @MainActor () -> Void
    private var isUp = true
    private var failures = 0
    private var next: Task<Void, Never>?

    /// - settle: how long a network that just came up gets before it is used.
    /// - first, longest: the wait after the first failed check, and what it doubles up to.
    /// - check: must lead to a call of `checked()`.
    init(settle: Duration = .seconds(2), first: Duration = .seconds(15), longest: Duration = .seconds(300),
         isOffline: @escaping @MainActor () async -> Bool, check: @escaping @MainActor () -> Void) {
        self.settle = settle
        self.first = first
        self.longest = longest
        self.isOffline = isOffline
        self.check = check
    }

    /// Call this at every change, also from one network to another.
    func networkChanged(isUp: Bool) {
        self.isUp = isUp
        failures = 0
        if isUp { plan(after: settle) } else { next?.cancel() }
    }

    /// Call this after every check.
    func checked() async {
        guard await isOffline() else {
            failures = 0
            next?.cancel()
            return
        }
        guard isUp else { return }
        plan(after: wait(after: failures))
        failures += 1
    }

    func stop() { networkChanged(isUp: false) }

    func wait(after failures: Int) -> Duration { min(first * (1 << min(failures, 10)), longest) }

    /// Replaces an earlier plan. By the time it is due another check can have succeeded.
    private func plan(after wait: Duration) {
        next?.cancel()
        next = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, await self.isOffline(), !Task.isCancelled else { return }
            self.check()
        }
    }
}
