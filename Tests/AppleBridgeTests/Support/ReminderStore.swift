import Foundation
import SQLite3

@testable import AppleBridge

// A synthetic Reminders store, built from a schema modelled on the Core Data store macOS 27 writes.
// Every name and value in it is made up.
final class ReminderStore {
    struct Model {
        let list: Int64
        let smartList: Int64
        let object: Int64
        let account: Int64
        let sharee: Int64
        let extraEntities: [(Int64, String, Int64)]
        let extraListColumns: [String]

        // As in macOS 27.0.1's stores.
        static let current = Model(
            list: 3, smartList: 4, object: 13, account: 14, sharee: 36,
            extraEntities: [(39, "REMCDReminder", 0), (16001, "CHANGE", 0), (16002, "TRANSACTION", 0)],
            extraListColumns: ["ZCACHEDGROCERYITEMSCOUNT INTEGER", "ZSHOULDAUTOCATEGORIZEITEMS INTEGER"])

        // As in an older `Data-local.sqlite`: one more entity before `REMCDObject` moves the later numbers.
        static let older = Model(
            list: 3, smartList: 4, object: 14, account: 15, sharee: 37,
            extraEntities: [(11, "REMCDGroceryOperationQueueItem", 0), (39, "REMCDReminder", 0)],
            extraListColumns: ["ZGROCERYLOCALCORRECTIONSASDATA BLOB"])

        static let moved = Model(
            list: 21, smartList: 22, object: 30, account: 31, sharee: 47,
            extraEntities: [(3, "REMCDBaseSection", 0), (4, "REMCDListSection", 3)], extraListColumns: [])
    }

    enum Value {
        case null
        case integer(Int64)
        case text(String)
        case blob([UInt8])
    }

    let url: URL
    let model: Model
    private var handle: OpaquePointer?

    init(folder: URL, name: String, model: Model = .current, wal: Bool = true) throws {
        url = folder.appending(path: name, directoryHint: .notDirectory)
        self.model = model
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw FixtureError("cannot create \(name)")
        }
        if wal { try execute("PRAGMA journal_mode = WAL") }
        try execute(Self.schema(model))
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func close() {
        sqlite3_close_v2(handle)
        handle = nil
    }

    static func schema(_ model: Model) -> String {
        let listColumns =
            [
                "Z_PK INTEGER PRIMARY KEY", "Z_ENT INTEGER", "Z_OPT INTEGER", "ZMARKEDFORDELETION INTEGER",
                "ZACCOUNT INTEGER", "ZDADISPLAYORDER INTEGER", "ZDAISREADONLY INTEGER", "ZISGROUP INTEGER",
                "ZSHARINGSTATUS INTEGER", "ZPARENTACCOUNT INTEGER", "ZPARENTLIST INTEGER", "ZPARENTACCOUNT1 INTEGER",
                "ZPARENTLIST1 INTEGER", "ZCKIDENTIFIER VARCHAR", "ZCKZONEOWNERNAME VARCHAR",
                "ZEXTERNALIDENTIFIER VARCHAR",
                "ZNAME VARCHAR", "ZSHAREDOWNERADDRESS VARCHAR", "ZSHAREDOWNERNAME VARCHAR", "ZSMARTLISTTYPE VARCHAR",
                "ZIDENTIFIER BLOB", "ZSHAREDOWNERIDENTIFIER BLOB", "ZCOLOR BLOB", "ZFILTERDATA BLOB",
            ] + model.extraListColumns
        let objectColumns = [
            "Z_PK INTEGER PRIMARY KEY", "Z_ENT INTEGER", "Z_OPT INTEGER", "ZMARKEDFORDELETION INTEGER",
            "ZACCOUNT INTEGER", "ZINACTIVE INTEGER", "ZTYPE INTEGER", "ZLIST INTEGER", "ZCKIDENTIFIER VARCHAR",
            "ZNAME VARCHAR", "ZTITLE VARCHAR", "ZIDENTIFIER BLOB",
        ]
        let entities =
            [
                (2, "REMCDBaseList", 0), (model.list, "REMCDList", 2), (model.smartList, "REMCDSmartList", 2),
                (model.object, "REMCDObject", 0), (model.account, "REMCDAccount", model.object),
                (model.sharee, "REMCDSharee", model.object),
            ] + model.extraEntities
        let entityRows = entities.map { "(\($0.0), '\($0.1)', \($0.2), 0)" }.joined(separator: ", ")
        return """
            CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
            CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB);
            CREATE TABLE ZREMCDBASELIST (\(listColumns.joined(separator: ", ")));
            CREATE TABLE ZREMCDOBJECT (\(objectColumns.joined(separator: ", ")));
            CREATE TABLE ZREMCDREMINDER (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZLIST INTEGER, ZTITLE VARCHAR);
            INSERT INTO Z_PRIMARYKEY VALUES \(entityRows);
            INSERT INTO Z_METADATA VALUES (1, '\(UUID().uuidString)', NULL);
            """
    }

    @discardableResult
    func account(
        id: UUID = UUID(), type: Int64? = 2, name: String? = "Synthetic Account", inactive: Bool = false,
        deleted: Bool = false
    ) throws -> Int64 {
        try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.account), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZTYPE": type.map(Value.integer) ?? .null, "ZNAME": name.map(Value.text) ?? .null,
                "ZINACTIVE": .integer(inactive ? 1 : 0), "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func list(
        id: UUID = UUID(), name: String? = "Synthetic List", account: Int64?, group: Bool = false,
        parent: Int64? = nil, deleted: Bool = false, sharingStatus: Int64? = nil, ownerIdentifier: UUID? = nil,
        ownerName: String? = nil, ckIdentifier: String? = nil, color: [UInt8]? = nil, readOnly: Int64? = nil
    ) throws -> Int64 {
        try insert(
            "ZREMCDBASELIST",
            [
                "Z_ENT": .integer(model.list), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZNAME": name.map(Value.text) ?? .null, "ZACCOUNT": account.map(Value.integer) ?? .null,
                "ZPARENTACCOUNT": account.map(Value.integer) ?? .null, "ZISGROUP": .integer(group ? 1 : 0),
                "ZPARENTLIST": parent.map(Value.integer) ?? .null, "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
                "ZSHARINGSTATUS": sharingStatus.map(Value.integer) ?? .null,
                "ZSHAREDOWNERIDENTIFIER": ownerIdentifier.map { .blob(Self.bytes($0)) } ?? .null,
                "ZSHAREDOWNERNAME": ownerName.map(Value.text) ?? .null,
                "ZCKIDENTIFIER": ckIdentifier.map(Value.text) ?? .null, "ZCOLOR": color.map(Value.blob) ?? .null,
                "ZDAISREADONLY": readOnly.map(Value.integer) ?? .null,
            ])
    }

    @discardableResult
    func smartList(
        id: UUID = UUID(), type: String, name: String? = nil, account: Int64?, parent: Int64? = nil,
        deleted: Bool = false
    ) throws -> Int64 {
        try insert(
            "ZREMCDBASELIST",
            [
                "Z_ENT": .integer(model.smartList), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZNAME": name.map(Value.text) ?? .null, "ZACCOUNT": account.map(Value.integer) ?? .null,
                "ZPARENTACCOUNT1": account.map(Value.integer) ?? .null,
                "ZPARENTLIST1": parent.map(Value.integer) ?? .null, "ZSMARTLISTTYPE": .text(type),
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func sharee(list: Int64, deleted: Bool = false) throws -> Int64 {
        try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.sharee), "ZIDENTIFIER": .blob(Self.bytes(UUID())), "ZLIST": .integer(list),
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func insert(_ table: String, _ values: [String: Value]) throws -> Int64 {
        let columns = values.keys.sorted()
        let sql =
            "INSERT INTO \(table) (\(columns.joined(separator: ", "))) VALUES "
            + "(\(columns.map { _ in "?" }.joined(separator: ", ")))"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(sql) }
        defer { sqlite3_finalize(statement) }
        for (index, column) in columns.enumerated() {
            let position = Int32(index + 1)
            switch values[column] ?? .null {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let number): sqlite3_bind_int64(statement, position, number)
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .blob(let bytes): sqlite3_bind_blob(statement, position, bytes, Int32(bytes.count), Self.transient)
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError(sql) }
        return sqlite3_last_insert_rowid(handle)
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError(sql) }
    }

    static func bytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    // A keyed archive shaped like the one Reminders keeps in `ZCOLOR`.
    static func color(red: Double, green: Double, blue: Double) throws -> [UInt8] {
        let archive: [String: Any] = [
            "$archiver": "NSKeyedArchiver", "$version": 100_000,
            "$top": ["root": 1],
            "$objects": ["$null", ["red": red, "green": green, "blue": blue, "alpha": 1.0, "daHexString": "#000000"]],
        ]
        return Array(try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0))
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func lastError(_ sql: String) -> FixtureError {
        FixtureError("\(String(cString: sqlite3_errmsg(handle))) in \(sql)")
    }
}

struct FixtureError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

// A folder under the temporary directory, removed when the value is released.
final class TemporaryFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(
            path: "apple-bridge-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        chmod(url.path, 0o700)
        try? FileManager.default.removeItem(at: url)
    }

    func folder(_ name: String) throws -> URL {
        let folder = url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

extension RemindersReader {
    static func fixture(_ folder: URL, busyTimeout: Duration = .milliseconds(200)) -> RemindersReader {
        RemindersReader(
            storesFolder: folder, messages: AvailabilityMessages(programName: "Test Bridge"), busyTimeout: busyTimeout)
    }
}
