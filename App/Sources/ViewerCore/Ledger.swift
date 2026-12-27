import Foundation
import SQLite3

/// A short read-only look at the ledger. The engine writes to the same file, and in this journal mode a reader blocks
/// its commit. So: open, run a few small queries that each finish at once, close. No transaction, no writes.
final class Ledger {
    private var db: OpaquePointer?

    init(path: String, busyMilliseconds: Int32 = 2000) throws {
        guard FileManager.default.fileExists(atPath: path) else { throw EngineError.noLedger }
        let code = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK else {
            let error = Self.error(db, code)
            sqlite3_close(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, busyMilliseconds)
    }

    deinit { sqlite3_close(db) }

    /// Runs one query to its end and copies the rows out, so that the read lock is gone when this returns.
    func rows<T>(_ sql: String, _ values: [Double] = [], _ read: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK else { throw Self.error(db, code) }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() { sqlite3_bind_double(statement, Int32(i + 1), value) }
        var out: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return out }
            guard step == SQLITE_ROW else { throw Self.error(db, step) }
            out.append(read(Row(statement: statement)))
        }
    }

    func hasTable(_ name: String) throws -> Bool {
        try !rows("SELECT 1 FROM sqlite_master WHERE type='table' AND name='\(name)'") { _ in true }.isEmpty
    }

    struct Row {
        fileprivate let statement: OpaquePointer?
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func double(_ i: Int32) -> Double? {
            sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : sqlite3_column_double(statement, i)
        }
        func text(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
        func optionalText(_ i: Int32) -> String? { text(i).isEmpty ? nil : text(i) }
    }

    private static func error(_ db: OpaquePointer?, _ code: Int32) -> EngineError {
        if code & 0xff == SQLITE_BUSY || code & 0xff == SQLITE_LOCKED { return .busy }
        return .database(db.map { String(cString: sqlite3_errmsg($0)) } ?? "error \(code)")
    }
}
