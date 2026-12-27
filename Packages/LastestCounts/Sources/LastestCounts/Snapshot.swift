import Foundation

/// What is remembered of the library between snapshots.
///
/// Save it in the same transaction as the changes that came out of it. If only the changes are saved, the next
/// snapshot reports the same rise again, which means double scrobbles.
public struct LibraryState: Equatable, Codable, Sendable {
    /// Last known values per pid. A track that disappears stays, so that it is compared with its old count when it
    /// returns instead of being treated as new.
    public var tracks: [String: LibraryTrack]
    /// Time of the last good snapshot. nil until the first one.
    public var lastSnapshotAt: Double?
    /// Every last-played date a track moved to, per pid. A merge can put a date back and restore it later: a date
    /// that was seen before is not a new play. When taking over from an existing database, fill this too.
    public var seenDates: [String: Set<Double>]

    public init(tracks: [String: LibraryTrack] = [:], lastSnapshotAt: Double? = nil,
                seenDates: [String: Set<Double>] = [:]) {
        self.tracks = tracks
        self.lastSnapshotAt = lastSnapshotAt
        self.seenDates = seenDates
    }
}

/// The difference between a good snapshot and the one before it.
public struct SnapshotDiff: Equatable, Sendable {
    /// Tracks in the library.
    public var tracks: Int
    /// Tracks whose last-played date moved forward, also to a date that was seen before.
    public var changed: Int
    /// The first snapshot only records.
    public var baseline: Bool
    /// Tracks whose play count rose, sorted by pid, with `moved` filled in.
    public var countChanges: [CountChange]
    /// Tracks whose last-played date moved to one not seen before.
    public var movedPids: Set<String>
}

public enum SnapshotOutcome: Equatable, Sendable {
    /// Less than the minimum gap since the last good snapshot.
    case tooSoon
    case musicNotOpen
    /// The state is unchanged, so the next good snapshot covers this period too.
    case failed(String)
    case taken(SnapshotDiff)
}

extension LibraryState {
    /// Read the library and compare it with this state. Only `.taken` changes the state.
    public func snapshot(now: Double, reader: some LibraryReading,
                         minGap: Double = 3600) async -> (outcome: SnapshotOutcome, state: LibraryState) {
        if let last = lastSnapshotAt, now - last < minGap { return (.tooSoon, self) }
        let library: [LibraryTrack]
        do {
            library = try await reader.read()
        } catch LibraryReadError.musicNotOpen {
            return (.musicNotOpen, self)
        } catch {
            return (.failed("\(error)"), self)
        }
        // Two values for one id: one of them would look like a rise in every snapshot, forever
        guard Set(library.map(\.pid)).count == library.count else {
            return (.failed("the library has the same track id twice"), self)
        }
        var next = self
        let diff = next.record(library, at: now)
        return (.taken(diff), next)
    }

    /// Compare with the previous snapshot, then remember the new values.
    mutating func record(_ library: [LibraryTrack], at now: Double) -> SnapshotDiff {
        var diff = SnapshotDiff(tracks: library.count, changed: 0, baseline: lastSnapshotAt == nil, countChanges: [],
                                movedPids: [])
        for track in library {
            let before = tracks[track.pid]
            if let last = lastSnapshotAt {
                if let played = track.played, played != 0, before == nil || (before?.played ?? 0) < played - 1 {
                    diff.changed += 1
                    if seenDates[track.pid, default: []].insert(played).inserted { diff.movedPids.insert(track.pid) }
                }
                if track.count > (before?.count ?? 0) {
                    diff.countChanges.append(CountChange(
                        pid: track.pid, snapAt: now, prevSnapAt: last, name: track.name, artist: track.artist,
                        album: track.album, dur: track.dur, cloud: track.cloud, countBefore: before?.count,
                        countAfter: track.count, played: track.played, moved: diff.movedPids.contains(track.pid)))
                }
            }
            tracks[track.pid] = track
        }
        diff.countChanges = stableSorted(diff.countChanges) { codePointsPrecede($0.pid, $1.pid) }
        lastSnapshotAt = now
        return diff
    }
}
