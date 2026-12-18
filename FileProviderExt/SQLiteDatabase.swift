import Foundation
import SQLite3

/// A minimal SQLite connection. Not thread safe; its owner serialises access.
final class SQLiteDatabase {
    enum Value {
        case text(String)
        case int(Int64)
        case blob(Data)
        case null

        init(_ text: String?) { self = text.map(Value.text) ?? .null }
        init(_ blob: Data?) { self = blob.map(Value.blob) ?? .null }
    }

    struct DatabaseError: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { "Finder metadata database error \(code): \(message)" }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func blob(_ column: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard code == SQLITE_OK else {
            let error = lastError(code)
            sqlite3_close_v2(handle)
            handle = nil
            throw error
        }
        // A replaced extension process may briefly overlap its successor.
        sqlite3_busy_timeout(handle, 10_000)
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close_v2(handle)
    }

    func execute(_ script: String) throws {
        let code = sqlite3_exec(handle, script, nil, nil, nil)
        guard code == SQLITE_OK else { throw lastError(code) }
    }

    /// Number of rows changed by the statement.
    @discardableResult
    func run(_ sql: String, _ values: [Value] = []) throws -> Int {
        try query(sql, values) { _ in }
        return Int(sqlite3_changes(handle))
    }

    func query<T>(_ sql: String, _ values: [Value] = [], _ map: (Row) throws -> T) throws -> [T] {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (offset, value) in values.enumerated() {
            try bind(value, at: Int32(offset + 1), in: statement)
        }
        var result: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW else { throw lastError(code) }
            result.append(try map(Row(statement: statement)))
        }
    }

    func first<T>(_ sql: String, _ values: [Value] = [], _ map: (Row) throws -> T) throws -> T? {
        try query(sql, values, map).first
    }

    /// Commits when the body returns and leaves nothing behind when it throws.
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

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw lastError(code) }
        statements[sql] = statement
        return statement
    }

    private func bind(_ value: Value, at index: Int32, in statement: OpaquePointer) throws {
        let code: Int32
        switch value {
        case .text(let text):
            code = sqlite3_bind_text(statement, index, text, -1, Self.transient)
        case .int(let number):
            code = sqlite3_bind_int64(statement, index, number)
        case .blob(let data):
            code = data.withUnsafeBytes {
                sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
            }
        case .null:
            code = sqlite3_bind_null(statement, index)
        }
        guard code == SQLITE_OK else { throw lastError(code) }
    }

    private func lastError(_ code: Int32) -> DatabaseError {
        DatabaseError(code: code, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unavailable")
    }
}
