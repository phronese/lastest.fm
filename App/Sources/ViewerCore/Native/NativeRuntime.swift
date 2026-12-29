import AppKit
import LastestPlays
import Network

/// Keeps native mode going while the app is open: the recorder, and a check at launch, after waking, when a lost
/// connection comes back and every ten minutes. The main thread only starts things. The recorder stamps on its own queue
/// and the engine works on another, so nothing here can shift the time of a play.
@MainActor
public final class NativeRuntime {
    private let engine: NativeEngine
    private let recorder: EventRecorder
    private let interval: TimeInterval
    private let onCheck: @MainActor () -> Void
    private var timer: Timer?
    private var wake: NSObjectProtocol?
    private let network = NWPathMonitor()
    private var reconnect: Reconnect!

    /// - onCheck: called after every check.
    public init(engine: NativeEngine, interval: TimeInterval = 600, onCheck: @escaping @MainActor () -> Void) {
        self.engine = engine
        self.interval = interval
        self.onCheck = onCheck
        recorder = EventRecorder(events: engine.eventFile, alive: engine.heartbeatFile)
        reconnect = Reconnect(isOffline: { await engine.isOffline() }) { [weak self] in self?.check() }
    }

    public func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
        timer.tolerance = interval / 20
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAfterWaking() }
        }
        network.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            MainActor.assumeIsolated { self?.reconnect.networkChanged(isUp: isUp) }
        }
        network.start(queue: .main)
        check()
    }

    public func check() {
        record()
        Task {
            await engine.check()
            onCheck()
            await reconnect.checked()
        }
    }

    /// Records also before the first run is done and while the engine sends nothing: plays in between must be known, or
    /// they would later pass for iPhone plays. Tried again with every check, because another copy of the app can quit.
    private func record() {
        let otherCopyRuns: Bool
        do { try recorder.start(); otherCopyRuns = false } catch { otherCopyRuns = true }
        Task { await engine.setOtherCopyRuns(otherCopyRuns) }
    }

    /// The network needs a moment to come back.
    private func checkAfterWaking() {
        Task {
            try? await Task.sleep(for: .seconds(15))
            check()
        }
    }

    /// Before the app quits. A send that is under way gets a few seconds, because plays that were being sent when the app
    /// ended count as "may or may not have arrived".
    public func stop() async {
        timer?.invalidate()
        timer = nil
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        network.cancel()
        reconnect.stop()
        recorder.stop()
        let engine = engine
        let (done, finish) = AsyncStream.makeStream(of: Void.self)
        Task { await engine.close(); finish.yield() }
        Task { try? await Task.sleep(for: .seconds(8)); finish.yield() }
        for await _ in done { break }
    }
}
