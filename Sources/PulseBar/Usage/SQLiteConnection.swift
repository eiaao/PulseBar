import Foundation
import SQLite3

/// SQLite 薄封装：任何一步失败都抛错。一个连接同一时间只能由一处使用。
final class SQLiteConnection {
    let db: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]

    init(uri: String, readOnly: Bool, busyTimeout: Int32 = 5000) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_URI | (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let code = sqlite3_open_v2(uri, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw UsageError.sqlite(message)
        }
        db = handle
        sqlite3_busy_timeout(db, busyTimeout)
    }

    /// 在一个读事务里读别的程序的 WAL 模式的库，不在它的目录里留下任何文件。
    static func readForeign<T>(_ path: String, _ body: (SQLiteConnection) throws -> T) throws -> T {
        let hasWal = FileManager.default.fileExists(atPath: path + "-wal")
        // 只有 -wal 时，普通只读会在那个目录里新建 -shm。
        if hasWal, !FileManager.default.fileExists(atPath: path + "-shm") { throw UsageError.walWithoutShm }

        let before = try FileSignature(path: path)
        var uri = URLComponents()
        uri.scheme = "file"
        uri.path = path
        uri.queryItems = [hasWal ? .init(name: "mode", value: "ro") : .init(name: "immutable", value: "1")]
        let db = try SQLiteConnection(uri: uri.string!, readOnly: true)
        let result = try db.transaction { try body(db) }
        if hasWal { return result }

        // immutable 不加锁，读完要确认期间没有人写过。
        let walAppeared = FileManager.default.fileExists(atPath: path + "-wal")
        guard !walAppeared, try FileSignature(path: path) == before else { throw UsageError.changedWhileReading }
        return result
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    enum Value {
        case text(String?)
        case int(Int64?)
        case double(Double?)
    }

    struct Row {
        let statement: OpaquePointer

        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
        func optionalInt(_ column: Int32) -> Int? { sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : int(column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func optionalDouble(_ column: Int32) -> Double? { sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : double(column) }
        func string(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    func run(_ sql: String, _ values: [Value]) throws {
        try query(sql, values) { _ in }
    }

    func query(_ sql: String, _ values: [Value] = [], _ body: (Row) throws -> Void) throws {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let code: Int32
            switch value {
            case let .text(text?): code = sqlite3_bind_text(statement, position, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let .int(number?): code = sqlite3_bind_int64(statement, position, number)
            case let .double(number?): code = sqlite3_bind_double(statement, position, number)
            case .text(nil), .int(nil), .double(nil): code = sqlite3_bind_null(statement, position)
            }
            guard code == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try body(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw failure()
            }
        }
    }

    func transaction<T>(_ begin: String = "BEGIN", _ body: () throws -> T) throws -> T {
        try execute(begin)
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil) // 原始错误更有用；事务随连接关闭也会撤销
            throw error
        }
    }

    /// 旧库缺的列补上，已有的行填空值；补了的话，同一次事务里再执行 `sql`。
    func addColumns(_ columns: [String], to table: String, then sql: String = "") throws {
        func missing() throws -> [String] {
            var names: Set<String> = []
            try query("SELECT name FROM pragma_table_info('\(table)')") { names.insert($0.string(0)!) }
            return columns.filter { !names.contains(String($0.prefix { $0 != " " })) }
        }
        guard try !missing().isEmpty else { return }
        try transaction("BEGIN IMMEDIATE") {
            let missing = try missing() // 另一个连接可能刚补完
            for column in missing { try execute("ALTER TABLE \(table) ADD COLUMN \(column)") }
            if !missing.isEmpty { try execute(sql) }
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let cached = statements[sql] { return cached }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        statements[sql] = statement
        return statement
    }

    private func failure() -> UsageError { .sqlite(String(cString: sqlite3_errmsg(db))) }
}
