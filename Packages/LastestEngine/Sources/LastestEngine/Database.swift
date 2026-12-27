import Foundation
import SQLite3

public struct DatabaseError: Error, Equatable, CustomStringConvertible {
    public var code: Int32
    public var description: String
}

protocol Bindable {}
extension Int: Bindable {}
extension Int64: Bindable {}
extension Double: Bindable {}
extension String: Bindable {}

/// A thin layer over the system SQLite. One connection, used from one queue only.
///
/// The journal mode stays SQLite's default, because the Python version may open the same file again.
final class Database {
    private var handle: OpaquePointer?

    init(path: String) throws {
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let error = failure(code)
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 10_000)
    }

    deinit { sqlite3_close(handle) }

    private func failure(_ code: Int32) -> DatabaseError {
        DatabaseError(code: code, description: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "error \(code)")
    }

    /// One or more statements without values.
    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// One statement that changes rows. Returns how many.
    @discardableResult
    func run(_ sql: String, _ values: [(any Bindable)?] = []) throws -> Int {
        _ = try rows(sql, values) { _ in }
        return Int(sqlite3_changes(handle))
    }

    func rows<T>(_ sql: String, _ values: [(any Bindable)?] = [], _ read: (Row) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else { throw failure(prepared) }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            let code = Self.bind(statement, Int32(i + 1), value)
            guard code == SQLITE_OK else { throw failure(code) }
        }
        var out: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return out }
            guard step == SQLITE_ROW else { throw failure(step) }
            out.append(try read(Row(statement: statement)))
        }
    }

    private static func bind(_ statement: OpaquePointer?, _ i: Int32, _ value: (any Bindable)?) -> Int32 {
        switch value {
        case let v as Int: return sqlite3_bind_int64(statement, i, Int64(v))
        case let v as Int64: return sqlite3_bind_int64(statement, i, v)
        case let v as Double: return sqlite3_bind_double(statement, i, v)
        case let v as String:
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bytes = Array(v.utf8)
            return bytes.withUnsafeBufferPointer {
                $0.isEmpty ? sqlite3_bind_text(statement, i, "", 0, copy)
                    : $0.withMemoryRebound(to: CChar.self) {
                        sqlite3_bind_text(statement, i, $0.baseAddress, Int32($0.count), copy)
                    }
            }
        default: return sqlite3_bind_null(statement, i)
        }
    }

    /// All or nothing. Takes the write lock at once, so what is read inside cannot be changed by another process.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    struct Row {
        fileprivate let statement: OpaquePointer?

        private func isNull(_ i: Int32) -> Bool { sqlite3_column_type(statement, i) == SQLITE_NULL }
        func int64(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func int(_ i: Int32) -> Int? { isNull(i) ? nil : Int(sqlite3_column_int64(statement, i)) }
        func double(_ i: Int32) -> Double? { isNull(i) ? nil : sqlite3_column_double(statement, i) }
        func text(_ i: Int32) -> String? {
            guard !isNull(i), let bytes = sqlite3_column_text(statement, i) else { return nil }
            let count = Int(sqlite3_column_bytes(statement, i))
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }
    }
}
