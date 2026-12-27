import Foundation
import SQLite3

struct ReadError: Error, CustomStringConvertible { var description: String }

/// One value of a row.
enum Value: Hashable {
    case null, number(Double), text(String)

    var double: Double? { if case .number(let n) = self { n } else { nil } }
    var string: String? { if case .text(let s) = self { s } else { nil } }
}

/// Reads a SQLite file and cannot write to it.
final class ReadOnlyDatabase {
    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw ReadError(description: "cannot open \(url.path)")
        }
    }

    deinit { sqlite3_close(handle) }

    func rows(_ sql: String) throws -> [[Value]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(statement) }
        var out: [[Value]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: out.append((0..<sqlite3_column_count(statement)).map { value(statement, $0) })
            case SQLITE_DONE: return out
            default: throw failure()
            }
        }
    }

    func numbers(_ sql: String) throws -> [Double] { try rows(sql).compactMap { $0[0].double } }

    private func failure() -> ReadError { ReadError(description: String(cString: sqlite3_errmsg(handle))) }

    private func value(_ statement: OpaquePointer?, _ i: Int32) -> Value {
        switch sqlite3_column_type(statement, i) {
        case SQLITE_NULL: .null
        case SQLITE_INTEGER, SQLITE_FLOAT: .number(sqlite3_column_double(statement, i))
        default: .text(String(cString: sqlite3_column_text(statement, i)))
        }
    }
}
