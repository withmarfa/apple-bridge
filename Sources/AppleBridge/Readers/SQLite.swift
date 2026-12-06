import Foundation
import SQLite3

enum SQLiteError: Error, Equatable {
    case busy
    case denied(Int32)
    case missing
    case notADatabase
    case failed(Int32, String)
}

enum SQLiteValue: Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob([UInt8])

    var integer: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }

    var blob: [UInt8]? {
        if case .blob(let value) = self { return value }
        return nil
    }

    var isNull: Bool { self == .null }
}

// A read-only connection to a database another program owns and writes.
final class ReadOnlyDatabase {
    private let handle: OpaquePointer
    private(set) var rowsRead = 0

    // `mode=ro`, never `immutable=1`, which would skip the WAL where the newest changes sit. A
    // read-only connection still writes read marks to `-shm`, and SQLite may create `-shm` and `-wal`
    // when they are missing; that changes no data.
    init(path: String, busyTimeout: Duration) throws {
        var handle: OpaquePointer?
        let uri = "file:" + Self.percentEncoded(path) + "?mode=ro"
        let result = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            let error = handle.map { Self.error(result, $0) } ?? .failed(result, "open failed")
            if let handle { sqlite3_close_v2(handle) }
            throw error
        }
        self.handle = handle
        let milliseconds = Int32(
            clamping: busyTimeout.components.seconds * 1000
                + busyTimeout.components.attoseconds / 1_000_000_000_000_000)
        sqlite3_busy_timeout(handle, milliseconds)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    // One read transaction, so every query in `body` sees the same snapshot.
    func read<T>(_ body: (ReadOnlyDatabase) throws -> T) throws -> T {
        try execute("BEGIN DEFERRED")
        do {
            let value = try body(self)
            try execute("COMMIT")
            return value
        } catch {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    func rows(_ sql: String, _ arguments: [Int64]) throws -> [[SQLiteValue]] {
        try rows(sql, arguments.map(SQLiteValue.integer))
    }

    func rows(_ sql: String, _ arguments: [SQLiteValue] = []) throws -> [[SQLiteValue]] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw Self.error(prepared, handle) }
        defer { sqlite3_finalize(statement) }
        for (index, argument) in arguments.enumerated() {
            let position = Int32(index + 1)
            switch argument {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .blob(let bytes): sqlite3_bind_blob(statement, position, bytes, Int32(bytes.count), Self.transient)
            }
        }
        var rows: [[SQLiteValue]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Self.error(step, handle) }
            let count = sqlite3_column_count(statement)
            rows.append((0..<count).map { Self.value(statement, $0) })
        }
        rowsRead += rows.count
        return rows
    }

    private func execute(_ sql: String) throws {
        let result = sqlite3_exec(handle, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw Self.error(result, handle) }
    }

    private static func value(_ statement: OpaquePointer, _ column: Int32) -> SQLiteValue {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(statement, column) else { return .null }
            return .text(String(cString: text))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob([]) }
            return .blob(Array(UnsafeRawBufferPointer(start: bytes, count: count)))
        default:
            return .null
        }
    }

    private static func error(_ code: Int32, _ handle: OpaquePointer) -> SQLiteError {
        switch code & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED:
            return .busy
        case SQLITE_NOTADB, SQLITE_CORRUPT:
            return .notADatabase
        case SQLITE_CANTOPEN, SQLITE_PERM, SQLITE_AUTH, SQLITE_READONLY, SQLITE_IOERR:
            let system = sqlite3_system_errno(handle)
            if system == EPERM || system == EACCES { return .denied(system) }
            if system == ENOENT { return .missing }
            return .failed(code, String(cString: sqlite3_errmsg(handle)))
        default:
            return .failed(code, String(cString: sqlite3_errmsg(handle)))
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func percentEncoded(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/-._~")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }
}
