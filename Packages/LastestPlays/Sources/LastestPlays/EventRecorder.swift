import AppKit

/// Writes down what Music says it plays, one JSON line per event. No network code, no decisions.
///
/// Every event is stamped the moment it arrives, on a serial queue that does nothing else. Files are written on a
/// second queue. So a slow disk, or a main thread busy with a library snapshot, cannot shift the time of a play. A
/// shifted time would make the same play look like two different ones.
public final class EventRecorder: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        /// Another recorder uses the same files. Two of them would write every event twice.
        case alreadyRunning
    }

    private let log: EventLog
    private let notificationName: Notification.Name
    private let heartbeat: TimeInterval
    private let arrivals = DispatchQueue(label: "lastest.recorder.arrivals", qos: .userInitiated)
    let writes = DispatchQueue(label: "lastest.recorder.writes", qos: .utility)

    // An own instance, on purpose. AppKit suspends the default one when the app stops being active, and an observer
    // on a background queue then gets nothing at all. A menu bar app is almost never active.
    private let center = DistributedNotificationCenter()

    /// When this Mac last went to sleep. Only tests need another source. Set it before start.
    var lastSleep: @Sendable () -> Double? = { EventRecorder.kernelTime("kern.sleeptime") }
    private var sleeps = SleepWatch()  // only touched on the arrivals queue

    // Only touched by start and stop, which must be called on the main thread.
    private var trackObserver: NSObjectProtocol?
    private var powerObservers: [NSObjectProtocol] = []
    private var timer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    /// - Parameters:
    ///   - events: the JSONL file to append to (mac-events.jsonl).
    ///   - alive: the heartbeat file (listener.alive). Its modification time says until when the recorder ran.
    ///   - notificationName: only tests need another name.
    ///   - complain: called on a background queue when something could not be written.
    public init(events: URL, alive: URL, heartbeat: TimeInterval = 30,
                notificationName: String = "com.apple.Music.playerInfo",
                complain: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) {
        log = EventLog(events: events.path, alive: alive.path, complain: complain)
        self.heartbeat = heartbeat
        self.notificationName = Notification.Name(notificationName)
    }

    @MainActor
    public func start() throws {
        guard trackObserver == nil else { return }
        // Read the old time before anything can change it.
        let lastAlive = log.lastAlive()
        guard log.lock() else { throw Failure.alreadyRunning }

        // Keep App Nap from delaying events. The Mac can still go to sleep.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Recording what Music plays")
        let queue = OperationQueue()
        queue.underlyingQueue = arrivals
        queue.maxConcurrentOperationCount = 1

        // The handlers below are @Sendable so that they do not count as main thread code: they run on the queues.
        // Subscribe before queueing the start line, while holding the queue: nothing is missed, and the start line
        // still comes first.
        arrivals.sync {
            sleeps = SleepWatch(known: lastSleep())
            trackObserver = center.addObserver(forName: notificationName, object: nil, queue: queue) { @Sendable [self] note in
                let at = Self.now()
                let line = EventLog.track(at: at, note.userInfo)
                let missed = sleeps.missed(lastSleep()).map { EventLog.system(at: $0, "sleep") }
                writes.async { @Sendable in
                    if let missed { self.log.write(missed) }
                    self.log.write(line)
                }
            }
            let line = EventLog.start(at: Self.now(), lastAlive: lastAlive, boot: Self.kernelTime("kern.boottime"))
            writes.async { @Sendable [self] in log.write(line) }
        }
        writes.sync {}  // wait for the disk here, not above: that would hold up the stamps

        // macOS delivers these two on the main thread only. When that is busy they come late, see SleepWatch.
        let workspace = NSWorkspace.shared.notificationCenter
        powerObservers = [(NSWorkspace.willSleepNotification, "sleep"), (NSWorkspace.didWakeNotification, "wake")]
            .map { name, event in
                workspace.addObserver(forName: name, object: nil, queue: nil) { @Sendable [self] _ in system(event) }
            }

        let timer = DispatchSource.makeTimerSource(queue: writes)
        timer.schedule(deadline: .now() + heartbeat, repeating: heartbeat)
        timer.setEventHandler { @Sendable [log] in log.touchAlive() }
        timer.resume()
        self.timer = timer
    }

    /// Writes what is still waiting and leaves an exact last-alive time. Call it before the app quits.
    @MainActor
    public func stop() {
        guard let observer = trackObserver else { return }
        center.removeObserver(observer)
        trackObserver = nil
        powerObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        powerObservers = []
        timer?.cancel()
        timer = nil
        arrivals.sync { writes.sync { log.touchAlive(); log.unlock() } }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    /// Waits until the line is on disk: after "sleep" the Mac may be gone before a queued write runs.
    func system(_ event: String) {
        arrivals.sync {
            guard let at = sleeps.stamp(event, now: Self.now(), lastSleep: lastSleep()) else { return }
            let line = EventLog.system(at: at, event)
            writes.async { @Sendable [self] in log.write(line) }
        }
        writes.sync {}  // outside the arrivals queue, so a slow disk does not delay the stamp of a track event
    }

    private static func now() -> Double { Date().timeIntervalSince1970 }

    /// kern.boottime is when this Mac was started. If that is after last_alive, the time in between was not a blind spot:
    /// the Mac was off. kern.sleeptime is when it last went to sleep, nil when it has not slept since it started.
    static func kernelTime(_ name: String) -> Double? {
        var time = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname(name, &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Double(time.tv_sec) + Double(time.tv_usec) / 1e6
    }
}

/// Finds the real time of a sleep that is reported late. If the main thread was busy when the Mac went to sleep, "sleep"
/// arrives after waking. Stamped then, the whole sleep would count as listened. The kernel knows when it really was.
struct SleepWatch {
    /// The kernel's last sleep that is dealt with. A later one, with no "sleep" line yet, is news.
    var known: Double?
    private var isWritten = false  // "sleep" is in the file, "wake" is not yet
    private var skipsNext = false  // `missed` wrote the line, the notification for it is still to come

    init(known: Double? = nil) { self.known = known }

    /// For a track event: the time of a sleep that must be written before it, or nil.
    mutating func missed(_ lastSleep: Double?) -> Double? {
        guard !isWritten, let lastSleep, lastSleep > known ?? 0 else { return nil }
        known = lastSleep
        isWritten = true
        skipsNext = true
        return lastSleep
    }

    /// The time to write with "sleep" or "wake", or nil when the line is there already.
    mutating func stamp(_ event: String, now: Double, lastSleep: Double?) -> Double? {
        if event == "sleep" {
            if skipsNext { skipsNext = false; return nil }
            let late = missed(lastSleep)
            skipsNext = false
            isWritten = true
            return late ?? now
        }
        // While asleep the Mac wakes and sleeps by itself, so the kernel's time has moved on
        known = lastSleep ?? known
        isWritten = false
        skipsNext = false
        return now
    }
}
