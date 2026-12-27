import Foundation

/// One line of mac-events.jsonl: either something Music did (`state`) or something the listener noticed (`kind`).
public struct MusicEvent: Equatable, Sendable {
    public var at: Double           // Unix seconds
    public var kind: String?        // start, sleep, wake or damaged
    public var state: String?       // Playing, Paused or Stopped
    public var name: String?
    public var artist: String?
    public var album: String?
    public var totalMs: Double?
    public var pid: String?         // Music's persistent id, 16 hex digits
    public var lastAlive: Double?   // on start: last heartbeat of the previous listener
    public var boot: Double?        // on start: when this Mac was started

    public init(at: Double, kind: String? = nil, state: String? = nil, name: String? = nil, artist: String? = nil,
                album: String? = nil, totalMs: Double? = nil, pid: String? = nil, lastAlive: Double? = nil,
                boot: Double? = nil) {
        self.at = at
        self.kind = kind
        self.state = state
        self.name = name
        self.artist = artist
        self.album = album
        self.totalMs = totalMs
        self.pid = pid
        self.lastAlive = lastAlive
        self.boot = boot
    }

    /// Nil when there is no usable time. Any other value of an unexpected type counts as missing.
    init?(json: Any?) {
        guard let object = json as? [String: Any], let at = (object["at"] as? NSNumber)?.doubleValue else { return nil }
        func text(_ key: String) -> String? { object[key] as? String }
        func number(_ key: String) -> Double? { (object[key] as? NSNumber)?.doubleValue }
        self.init(at: at, kind: text("event"), state: text("state"), name: text("name"), artist: text("artist"),
                  album: text("album"), totalMs: number("total_ms"), pid: text("pid"),
                  lastAlive: number("last_alive"), boot: number("boot"))
    }

    /// Events in file order, from the bytes of mac-events.jsonl.
    ///
    /// A damaged last line is a write in progress and is skipped. A damaged line in the middle is a lost event: it
    /// becomes a "damaged" event at the time of the event before it, so that only what happened around it is in doubt.
    /// After a crash halfway a write, the next start line can be glued to the broken one. It is kept.
    public static func parse(_ data: Data) -> [MusicEvent] {
        // Split on the newline byte only: a title may contain other line separators such as U+2028.
        let blank: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D]
        let lines = data.split(separator: 0x0A).filter { !$0.allSatisfy(blank.contains) }
        var events: [MusicEvent] = []
        for (i, line) in lines.enumerated() {
            if let event = decode(line) ?? gluedStart(line) {
                events.append(event)
            } else if i < lines.count - 1 {
                events.append(MusicEvent(at: events.last?.at ?? 0, kind: "damaged"))
            }
        }
        return events
    }

    private static func decode(_ line: Data) -> MusicEvent? { MusicEvent(json: StrictJSON.parse(line)) }

    /// The listener start event at the end of a damaged line, or nil.
    private static func gluedStart(_ line: Data) -> MusicEvent? {
        guard let found = line.range(of: Data(#"{"at":"#.utf8), options: .backwards), found.lowerBound > line.startIndex,
              let event = decode(line[found.lowerBound...]), event.kind == "start" else { return nil }
        return event
    }
}
