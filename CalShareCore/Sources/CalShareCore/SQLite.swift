// MARK: - SQLite.swift
// Copyright © 2026 avenged110.
// SPDX-License-Identifier: GPL-3.0-only
//
// A minimal, serialized wrapper over the system SQLite library. Every call runs under one
// lock, so a connection is safe to share across the server's queues; the workload (one
// household's calendars) never needs more concurrency than that.

import Foundation
import SQLite3

public struct SQLiteError: Error, CustomStringConvertible {
    public let code: Int32
    public let message: String
    public var description: String { "SQLite error \(code): \(message)" }

    /// True for the result codes that mean the file itself is damaged or not a database.
    public var isCorruption: Bool {
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    /// True when the change breaks a rule of the database, such as an item saved into a
    /// collection that was just deleted: a conflict, not a fault in the database.
    public var isConstraint: Bool { code & 0xFF == SQLITE_CONSTRAINT }

    /// True when there's no room left on the disk.
    public var isDiskFull: Bool { code & 0xFF == SQLITE_FULL }

    /// True when the file, or its folder, can't be written to.
    public var isReadOnly: Bool { code & 0xFF == SQLITE_READONLY }

    /// True when the disk couldn't give the file back.
    public var isReadFailure: Bool { code & 0xFF == SQLITE_IOERR }
}

public enum SQLValue: Sendable, Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

public struct SQLRow: Sendable {
    /// Where each column is in `values`; one copy, shared by every row of a result.
    let columns: [String: Int]
    let values: [SQLValue]

    public subscript(_ name: String) -> SQLValue { columns[name].map { values[$0] } ?? .null }

    public func int(_ name: String) -> Int64 {
        if case .int(let value) = self[name] { return value }
        if case .double(let value) = self[name] { return Int64(exactly: value.rounded(.towardZero)) ?? 0 }
        return 0
    }

    public func string(_ name: String) -> String {
        switch self[name] {
        case .text(let value): return value
        case .blob(let data): return String(decoding: data, as: UTF8.self)
        case .int(let value): return String(value)
        default: return ""
        }
    }

    public func data(_ name: String) -> Data {
        switch self[name] {
        case .blob(let data): return data
        case .text(let value): return Data(value.utf8)
        default: return Data()
        }
    }
}

@safe public final class SQLiteConnection: @unchecked Sendable {
    /// Read and written only under `lock`.
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()
    public let url: URL

    private static let transient = unsafe unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL, readOnly: Bool = false) throws {
        self.url = url
        var db: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = unsafe sqlite3_open_v2(url.path, &db, flags, nil)
        guard result == SQLITE_OK, let db = unsafe db else {
            let message = unsafe db.map { unsafe String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db = unsafe db { unsafe sqlite3_close_v2(db) }
            throw SQLiteError(code: result, message: message)
        }
        unsafe self.handle = db
        unsafe sqlite3_busy_timeout(db, 5000)
        unsafe sqlite3_extended_result_codes(db, 1)
    }

    deinit { close() }

    public func close() {
        lock.withLock {
            if let handle = unsafe handle {
                unsafe sqlite3_close_v2(handle)
                unsafe self.handle = nil
            }
        }
    }

    private func error(_ code: Int32) -> SQLiteError {
        let message = unsafe handle.map { unsafe String(cString: sqlite3_errmsg($0)) } ?? "closed"
        return SQLiteError(code: code, message: message)
    }

    /// Runs one or more statements with no parameters and no results.
    public func execute(_ sql: String) throws {
        try lock.withLock {
            guard let handle = unsafe handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
            var errorMessage: UnsafeMutablePointer<CChar>?
            let result = unsafe sqlite3_exec(handle, sql, nil, nil, &errorMessage)
            if result != SQLITE_OK {
                let message = unsafe errorMessage.map { unsafe String(cString: $0) } ?? "exec failed"
                unsafe sqlite3_free(errorMessage)
                throw SQLiteError(code: result, message: message)
            }
        }
    }

    @discardableResult
    public func run(_ sql: String, _ parameters: [SQLValue] = []) throws -> Int {
        try lock.withLock {
            try unsafe withStatement(sql, parameters) { statement in
                let result = unsafe sqlite3_step(statement)
                guard result == SQLITE_DONE || result == SQLITE_ROW else { throw error(result) }
            }
            return Int(unsafe sqlite3_changes(handle))
        }
    }

    public func query(_ sql: String, _ parameters: [SQLValue] = []) throws -> [SQLRow] {
        try lock.withLock {
            try unsafe withStatement(sql, parameters) { statement in
                var rows: [SQLRow] = []
                // Read once per statement rather than once per row.
                let columnCount = unsafe sqlite3_column_count(statement)
                let columns = unsafe columns(of: statement, count: columnCount)
                while true {
                    let result = unsafe sqlite3_step(statement)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW else { throw error(result) }
                    let values = (0..<columnCount).map { unsafe value(statement, $0) }
                    rows.append(SQLRow(columns: columns, values: values))
                }
                return rows
            }
        }
    }

    /// The rows read before the first error, and whether there was none; for damaged files.
    func readUntilError(_ sql: String, _ parameters: [SQLValue] = []) -> (rows: [SQLRow], complete: Bool) {
        var rows: [SQLRow] = []
        let complete = (try? lock.withLock {
            try unsafe withStatement(sql, parameters) { statement in
                let columnCount = unsafe sqlite3_column_count(statement)
                let columns = unsafe columns(of: statement, count: columnCount)
                while true {
                    let result = unsafe sqlite3_step(statement)
                    if result == SQLITE_DONE { return true }
                    guard result == SQLITE_ROW else { return false }
                    rows.append(SQLRow(columns: columns, values: (0..<columnCount).map { unsafe value(statement, $0) }))
                }
            }
        }) ?? false
        return (rows, complete)
    }

    public func queryOne(_ sql: String, _ parameters: [SQLValue] = []) throws -> SQLRow? {
        try query(sql, parameters).first
    }

    /// 0 once closed: SQLite doesn't promise to take a nil connection here.
    public var lastInsertRowID: Int64 { lock.withLock { unsafe handle.map { unsafe sqlite3_last_insert_rowid($0) } ?? 0 } }

    /// Read and written only under `lock`.
    private var transactionDepth = 0

    /// Whether the calling code is inside `transaction(_:)`. The lock is recursive, so this
    /// is exact for the thread running the transaction.
    public var isInTransaction: Bool { lock.withLock { transactionDepth > 0 } }

    /// Runs `body` inside an IMMEDIATE transaction; rolls back if it throws. Nested calls
    /// join the outermost transaction, so composed operations stay atomic.
    public func transaction<R>(_ body: () throws -> R) throws -> R {
        try lock.withLock {
            if transactionDepth > 0 {
                transactionDepth += 1
                defer { transactionDepth -= 1 }
                return try body()
            }
            try execute("BEGIN IMMEDIATE")
            transactionDepth = 1
            defer { transactionDepth = 0 }
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    /// Copies the whole database to `destination` with SQLite's online backup API, which is
    /// consistent even while other writes are in flight.
    public func backup(to destination: URL) throws {
        try lock.withLock {
            guard let handle = unsafe handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
            var target: OpaquePointer?
            let openResult = unsafe sqlite3_open(destination.path, &target)
            // SQLite hands back a connection even when opening fails, and it has to be closed too.
            defer { unsafe sqlite3_close_v2(target) }
            guard openResult == SQLITE_OK, let target = unsafe target else { throw SQLiteError(code: openResult, message: "backup open failed") }
            guard let backup = unsafe sqlite3_backup_init(target, "main", handle, "main") else {
                throw SQLiteError(code: unsafe sqlite3_errcode(target), message: unsafe String(cString: sqlite3_errmsg(target)))
            }
            let stepResult = unsafe sqlite3_backup_step(backup, -1)
            unsafe sqlite3_backup_finish(backup)
            guard stepResult == SQLITE_DONE else { throw SQLiteError(code: stepResult, message: "backup step failed") }
            // A backup is a single self-contained file: no WAL, so it can be opened read-only,
            // copied, or attached to a message as-is.
            unsafe sqlite3_exec(target, "PRAGMA journal_mode=DELETE", nil, nil, nil)
        }
    }

    // MARK: Statement plumbing

    private func withStatement<R>(_ sql: String, _ parameters: [SQLValue],
                                  _ body: (OpaquePointer) throws -> R) throws -> R {
        guard let handle = unsafe handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
        var statement: OpaquePointer?
        let prepareResult = unsafe sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement = unsafe statement else { throw error(prepareResult) }
        defer { unsafe sqlite3_finalize(statement) }
        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch parameter {
            case .null: result = unsafe sqlite3_bind_null(statement, index)
            case .int(let value): result = unsafe sqlite3_bind_int64(statement, index, value)
            case .double(let value): result = unsafe sqlite3_bind_double(statement, index, value)
            case .text(let value):
                // By length, so text holding a NUL isn't cut short there: two UIDs that differ
                // only after one would count as the same.
                result = unsafe sqlite3_bind_text(statement, index, value, Int32(clamping: value.utf8.count), Self.transient)
            case .blob(let data) where data.isEmpty:
                // An empty buffer has no base address, and binding a nil pointer binds NULL.
                result = unsafe sqlite3_bind_zeroblob(statement, index, 0)
            case .blob(let data):
                result = unsafe data.withUnsafeBytes { buffer in
                    unsafe sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(clamping: buffer.count), Self.transient)
                }
            }
            guard result == SQLITE_OK else { throw error(result) }
        }
        return try unsafe body(statement)
    }

    /// Where each column is, by name. SQLite gives no name when it's out of memory.
    private func columns(of statement: OpaquePointer, count: Int32) -> [String: Int] {
        Dictionary((0..<count).compactMap { index in
            unsafe sqlite3_column_name(statement, index).map { (unsafe String(cString: $0), Int(index)) }
        }, uniquingKeysWith: { $1 })
    }

    private func value(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch unsafe sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER: return .int(unsafe sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT: return .double(unsafe sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let text = unsafe sqlite3_column_text(statement, index) else { return .text("") }
            let count = Int(unsafe sqlite3_column_bytes(statement, index))
            return .text(unsafe String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            let count = Int(unsafe sqlite3_column_bytes(statement, index))
            guard count > 0, let bytes = unsafe sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(unsafe Data(bytes: bytes, count: count))
        default: return .null
        }
    }
}
