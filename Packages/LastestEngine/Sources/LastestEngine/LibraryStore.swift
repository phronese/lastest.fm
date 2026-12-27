import Foundation
import LastestCounts

/// Keeps the library snapshots in the tables of the Python version.
struct LibraryStore {
    let db: Database

    struct ChangedMeanwhile: Error, CustomStringConvertible {
        var description: String { "another program recorded the library at the same time" }
    }

    func lastGoodSnapshot() throws -> Double? {
        try db.rows("SELECT max(at) FROM lib_snap WHERE error IS NULL") { $0.double(0) }.first ?? nil
    }

    func load() throws -> LibraryState {
        var state = LibraryState(lastSnapshotAt: try lastGoodSnapshot())
        for track in try db.rows("SELECT pid,name,artist,album,dur,count,played,cloud FROM lib", [], {
            LibraryTrack(pid: $0.text(0) ?? "", name: $0.text(1), artist: $0.text(2), album: $0.text(3),
                         dur: $0.double(4), count: $0.int(5) ?? 0, played: $0.double(6), cloud: $0.text(7))
        }) { state.tracks[track.pid] = track }
        for (pid, played) in try db.rows("SELECT pid,played FROM lib_change", [], { ($0.text(0) ?? "", $0.double(1)) }) {
            if let played { state.seenDates[pid, default: []].insert(played) }
        }
        return state
    }

    /// The new counts and the changes that came out of them are saved together. Otherwise the next snapshot would
    /// report the same rise again.
    func save(_ diff: SnapshotDiff, at now: Double, from old: LibraryState, to new: LibraryState) throws {
        try db.transaction {
            // The library was read outside this transaction. Two snapshots compared with the same old counts would
            // both report the same rise.
            guard try lastGoodSnapshot() == old.lastSnapshotAt else { throw ChangedMeanwhile() }
            for pid in diff.movedPids {
                guard let track = new.tracks[pid] else { continue }
                try db.run("INSERT OR IGNORE INTO lib_change VALUES(?,?,?,?,?,?,?,?,NULL,NULL)",
                           [pid, track.played, now, track.name, track.artist, track.cloud, old.tracks[pid]?.count, track.count])
            }
            for c in diff.countChanges {
                try db.run("INSERT INTO count_change VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                           [c.pid, c.snapAt, c.prevSnapAt, c.name, c.artist, c.album, c.dur, c.cloud, c.countBefore,
                            c.countAfter, c.played])
            }
            for (pid, t) in new.tracks where old.tracks[pid] != t {
                try db.run("INSERT INTO lib(pid,name,artist,album,dur,count,played,cloud) VALUES(?,?,?,?,?,?,?,?) "
                           + "ON CONFLICT(pid) DO UPDATE SET name=excluded.name, artist=excluded.artist, "
                           + "album=excluded.album, dur=excluded.dur, count=excluded.count, played=excluded.played, "
                           + "cloud=excluded.cloud", [pid, t.name, t.artist, t.album, t.dur, t.count, t.played, t.cloud])
            }
            try db.run("INSERT INTO lib_snap VALUES(?,?,?,NULL)", [now, diff.tracks, diff.changed])
        }
    }

    func saveFailure(_ why: String, at now: Double) throws {
        try db.run("INSERT INTO lib_snap VALUES(?,0,0,?)", [now, why])
    }
}
