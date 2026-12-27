/// When the listener was running, and when it may have missed something. A Mac play can only be ruled out in a
/// period in which the listener was watching.
public enum ListenerPeriods {
    public struct Span: Equatable, Sendable {
        public let from: Double
        public let to: Double

        public init(from: Double, to: Double) {
            self.from = from
            self.to = to
        }
    }

    /// Periods in which the listener was running. alive: time of its last heartbeat, or nil.
    public static func periods(_ events: [MusicEvent], alive: Double?) -> [Span] {
        var out: [Span] = []
        var start: Double?
        var last = 0.0
        for e in events {
            if e.kind == "start" {
                if let start { out.append(Span(from: start, to: max(last, min(e.lastAlive ?? 0, e.at)))) }
                start = e.at
            }
            last = e.at
        }
        if let start { out.append(Span(from: start, to: max(last, alive ?? 0))) }
        return out
    }

    /// Periods in which the listener missed what Music did: it was not running, or an event was damaged. Time in
    /// which the Mac was off is not a gap, because nothing played on it.
    public static func gaps(_ events: [MusicEvent]) -> [Span] {
        var out: [Span] = []
        var last: Double?
        var damaged: Double?
        for e in events {
            if e.kind == "damaged" {
                damaged = damaged ?? e.at
            } else {
                if let from = damaged { out.append(Span(from: from, to: e.at)) }
                damaged = nil
                if e.kind == "start", let last {
                    let alive = max(last, min(e.lastAlive ?? 0, e.at))
                    let boot = e.boot ?? 0
                    out.append(Span(from: boot > alive ? min(boot, e.at) : alive, to: e.at))
                }
            }
            last = e.at
        }
        return out
    }
}
