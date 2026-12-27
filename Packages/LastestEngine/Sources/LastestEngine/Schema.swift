/// The same tables as the Python version, column for column. Python inserts rows by position, so an extra column would
/// make it impossible to go back. Only lf_account and api_usage are new: Python ignores a table it does not
/// know.
enum Schema {
    static let all = """
    CREATE TABLE IF NOT EXISTS scrobbles(
      source TEXT, ts INTEGER, title TEXT, artist TEXT, album TEXT, dur INTEGER, pid TEXT, exact INTEGER,
      status TEXT, reason TEXT, first_seen REAL, sent_at REAL, PRIMARY KEY(source, ts, title, artist));
    CREATE TABLE IF NOT EXISTS lf(ts INTEGER, title TEXT, artist TEXT, first_seen REAL, baseline INTEGER,
      late INTEGER, PRIMARY KEY(ts, title, artist));
    CREATE TABLE IF NOT EXISTS lf_fetch(at REAL PRIMARY KEY, rows INTEGER, new INTEGER, late INTEGER, error TEXT);
    CREATE TABLE IF NOT EXISTS lf_account(name TEXT);
    CREATE TABLE IF NOT EXISTS lib(pid TEXT PRIMARY KEY, name TEXT, artist TEXT, cloud TEXT, count INTEGER, played REAL,
      album TEXT, dur REAL);
    CREATE TABLE IF NOT EXISTS lib_snap(at REAL PRIMARY KEY, tracks INTEGER, changed INTEGER, error TEXT);
    CREATE TABLE IF NOT EXISTS lib_change(pid TEXT, played REAL, seen_at REAL, name TEXT, artist TEXT, cloud TEXT,
      count_before INTEGER, count_after INTEGER, verdict TEXT, detail TEXT, PRIMARY KEY(pid, played));
    CREATE TABLE IF NOT EXISTS count_change(pid TEXT, snap_at REAL, prev_snap_at REAL, name TEXT, artist TEXT, album TEXT,
      dur REAL, cloud TEXT, count_before INTEGER, count_after INTEGER, played REAL, PRIMARY KEY(pid, snap_at));
    CREATE TABLE IF NOT EXISTS snap_done(snap_at REAL PRIMARY KEY, prev_snap_at REAL, done_at REAL, basis TEXT,
      added INTEGER, note TEXT);
    CREATE TABLE IF NOT EXISTS mac_spent(start REAL PRIMARY KEY, pid TEXT, snap_at REAL);
    CREATE TABLE IF NOT EXISTS notified(kind TEXT PRIMARY KEY, at REAL);
    CREATE TABLE IF NOT EXISTS api_usage(month TEXT, key TEXT, requests INTEGER NOT NULL,
      announced INTEGER NOT NULL, PRIMARY KEY(month, key));
    """

    static func create(in db: Database) throws {
        // Early builds counted all keys together. Those counts belong to no key.
        let usage = try db.rows("PRAGMA table_info(api_usage)") { $0.text(1) }
        if !usage.isEmpty, !usage.contains("key") { try db.execute("DROP TABLE api_usage") }
        try db.execute(all)
        // An older lib table gets the new columns; its counts stay, so nothing looks increased
        let have = Set(try db.rows("PRAGMA table_info(lib)") { $0.text(1) })
        for (column, type) in [("album", "TEXT"), ("dur", "REAL")] where !have.contains(column) {
            try db.execute("ALTER TABLE lib ADD COLUMN \(column) \(type)")
        }
    }
}
