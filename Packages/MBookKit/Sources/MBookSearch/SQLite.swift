import Foundation
import SQLite3

/// Тонкая обёртка над системным libsqlite3 — без GRDB и других пакетов (ADR-006):
/// индексу нужно ровно выполнить, подготовить, привязать и прочитать строку.
/// Не потокобезопасна сама по себе: живёт внутри актора `LibraryTextIndex`.
final class SQLiteDatabase {
    struct Failure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    enum Value {
        case int(Int64)
        case double(Double)
        case text(String)
        case null
    }

    private let handle: OpaquePointer

    init(url: URL) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2"
            sqlite3_close_v2(db)
            throw Failure(message: message)
        }
        handle = db
        // Базу держит другой процесс (mbook-dump на той же базе) — подождать, а не упасть.
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    var errorMessage: String { String(cString: sqlite3_errmsg(handle)) }

    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? errorMessage
            sqlite3_free(error)
            throw Failure(message: "\(message) — \(sql.prefix(80))")
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil) == SQLITE_OK,
              let statement else {
            throw Failure(message: "\(errorMessage) — \(sql.prefix(80))")
        }
        return Statement(handle: statement, database: self)
    }

    /// Строки запроса целиком — для коротких выборок.
    func rows(_ sql: String, _ values: [Value] = [], _ read: (Statement) -> Void) throws {
        let statement = try prepare(sql)
        try statement.bind(values)
        while try statement.step() { read(statement) }
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        let statement = try prepare(sql)
        try statement.bind(values)
        while try statement.step() {}
    }

    /// Всё или ничего: глава в индексе либо целиком, либо её нет.
    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    var changes: Int { Int(sqlite3_changes(handle)) }
}

final class Statement {
    private let handle: OpaquePointer
    private unowned let database: SQLiteDatabase
    /// SQLITE_TRANSIENT: SQLite копирует строку сразу, Swift может её отпустить.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    fileprivate init(handle: OpaquePointer, database: SQLiteDatabase) {
        self.handle = handle
        self.database = database
    }

    deinit {
        sqlite3_finalize(handle)
    }

    func bind(_ values: [SQLiteDatabase.Value]) throws {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32 = switch value {
            case .int(let number): sqlite3_bind_int64(handle, index, number)
            case .double(let number): sqlite3_bind_double(handle, index, number)
            case .text(let string): sqlite3_bind_text(handle, index, string, -1, Self.transient)
            case .null: sqlite3_bind_null(handle, index)
            }
            guard result == SQLITE_OK else { throw SQLiteDatabase.Failure(message: database.errorMessage) }
        }
    }

    /// true — есть строка, false — выборка кончилась.
    func step() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteDatabase.Failure(message: database.errorMessage)
        }
    }

    func int(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }
    func double(_ column: Int32) -> Double { sqlite3_column_double(handle, column) }
    func text(_ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(handle, column) else { return "" }
        return String(cString: pointer)
    }
}
