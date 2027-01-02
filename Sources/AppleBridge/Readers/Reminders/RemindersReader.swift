import AppleBridgeControl
import Darwin
import Foundation

/// Reads Reminders' lists and its whole library from its databases, read only.
///
/// Throws ``Unavailable`` when any store that may hold data cannot be read, so a failed read is never
/// mistaken for an empty or a shorter one.
public struct RemindersReader: Sendable {
    public static var defaultStoresFolder: URL {
        realHomeDirectory().appending(
            path: "Library/Group Containers/group.com.apple.reminders/Container_v1/Stores", directoryHint: .isDirectory)
    }

    public let storesFolder: URL
    public let messages: AvailabilityMessages
    let busyTimeout: Duration
    var allowed: @Sendable () -> Bool
    var readEntry: @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>? = { readdir($0) }
    // Called after each store of a library read, between its read and the check that no store moved.
    var afterStoreRead: @Sendable (URL) -> Void = { _ in }
    // Called with the number of rows each read transaction took from a store.
    var countRows: @Sendable (Int) -> Void = { _ in }
    let models = StoreModelCache()
    let changedAtFloor = ChangedAtFloor()

    /// Makes a reader that opens no database while `allowed` answers `false`.
    public init(
        storesFolder: URL = RemindersReader.defaultStoresFolder, messages: AvailabilityMessages,
        busyTimeout: Duration = .seconds(2), allowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.storesFolder = storesFolder
        self.messages = messages
        self.busyTimeout = busyTimeout
        self.allowed = allowed
    }

    /// The `Data-*.sqlite` files in the stores folder, sorted by name.
    ///
    /// Throws when the folder or any entry in it cannot be inspected, so a file that cannot be seen is never taken for absent.
    public func storeFiles() throws(Unavailable) -> [URL] {
        guard allowed() else { throw messages.notApproved(.reminders) }
        guard let directory = opendir(storesFolder.path) else {
            switch errno {
            case ENOENT, ENOTDIR: throw messages.storeMissing(.reminders)
            default: throw unavailable(errno)
            }
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readEntry(directory) else {
                if errno != 0 { throw unavailable(errno) }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard name.hasPrefix("Data-"), name.hasSuffix(".sqlite"), name.count > "Data-.sqlite".count else {
                continue
            }
            var info = stat()
            guard lstat(storesFolder.appending(path: name).path, &info) == 0 else {
                if errno == ENOENT { throw messages.storeBusy(.reminders) }
                throw unavailable(errno)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            names.append(name)
        }
        return names.sorted().map { storesFolder.appending(path: $0, directoryHint: .notDirectory) }
    }

    private func unavailable(_ code: Int32) -> Unavailable {
        switch code {
        case EPERM, EACCES: messages.fullDiskAccess(.reminders)
        default: messages.storeShape(.reminders)
        }
    }

    public func lists() throws(Unavailable) -> RemindersLists {
        let files = try storeFiles()
        guard !files.isEmpty else { throw messages.storeMissing(.reminders) }
        var stores: [StoreContents] = []
        for file in files {
            let contents = try withStore(file) { database in
                try Self.passingOverAnEmptyStore(database, file) {
                    try StoreContents.read(
                        database, shape: try RemindersShape.check(database), file: file.lastPathComponent)
                }
            }
            if let contents { stores.append(contents) }
        }
        let combined = try combine(stores.map { ($0.file, $0.accounts, $0.lists) })
        return RemindersLists(accounts: combined.accounts, lists: combined.lists)
    }

    // `nil` for a store of a shape the reader does not know that holds nothing to read.
    static func passingOverAnEmptyStore<Value>(
        _ database: ReadOnlyDatabase, _ file: URL, _ body: () throws -> Value
    ) throws -> Value? {
        do {
            return try body()
        } catch let failure as RemindersShape.Failure {
            let name = file.lastPathComponent
            if try RemindersShape.holdsNothingToRead(database) {
                Log.reminders.info("Passed over empty store \(name, privacy: .public) of unknown shape")
                return nil
            }
            Log.reminders.error(
                "Store \(name, privacy: .public) lacks \(failure.missing.joined(separator: ", "), privacy: .public)")
            throw failure
        }
    }

    func open(_ file: URL) throws -> ReadOnlyDatabase {
        guard allowed() else { throw messages.notApproved(.reminders) }
        return try ReadOnlyDatabase(path: file.path, busyTimeout: busyTimeout)
    }

    func forget() {
        models.forget()
        changedAtFloor.forget(allBut: [])
    }

    // Runs `body` in one read transaction on `file`, and says why when the store cannot be read.
    func withStore<Value>(_ file: URL, _ body: (ReadOnlyDatabase) throws -> Value) throws(Unavailable) -> Value {
        let name = file.lastPathComponent
        do {
            let database = try open(file)
            defer { countRows(database.rowsRead) }
            return try database.read(body)
        } catch let error as Unavailable {
            throw error
        } catch let error as SQLiteError {
            switch error {
            case .busy, .missing:
                throw messages.storeBusy(.reminders)
            case .denied:
                throw messages.fullDiskAccess(.reminders)
            case .notADatabase:
                Log.reminders.error("Store \(name, privacy: .public) is not a database")
                throw messages.storeShape(.reminders)
            case .failed(let code, let message):
                Log.reminders.error("Store \(name, privacy: .public) failed: \(code) \(message, privacy: .public)")
                throw messages.storeShape(.reminders)
            }
        } catch let failure as StoreContents.ShapeViolation {
            Log.reminders.error("Store \(name, privacy: .public) has \(failure.detail, privacy: .public)")
            throw messages.storeShape(.reminders)
        } catch {
            throw messages.storeShape(.reminders)
        }
    }

    // One answer from every store: an account once, and a list identifier in one store only.
    func combine<List>(
        _ stores: [(file: String, accounts: [StoreContents.Account], lists: [List])]
    ) throws(Unavailable) -> (accounts: [RemindersAccount], lists: [List]) where List: Identified {
        guard stores.contains(where: { $0.accounts.contains { !$0.deleted } }) else {
            throw messages.noAccount(.reminders)
        }
        var accounts: [RemindersAccount] = []
        var seenAccounts: Set<String> = []
        var lists: [List] = []
        var seenLists: Set<String> = []
        for store in stores {
            for account in store.accounts where seenAccounts.insert(account.public.id).inserted {
                accounts.append(account.public)
            }
            for list in store.lists {
                guard seenLists.insert(list.identifier).inserted else {
                    Log.reminders.error("Store \(store.file, privacy: .public) repeats a list identifier")
                    throw messages.storeShape(.reminders)
                }
                lists.append(list)
            }
        }
        return (accounts, lists)
    }
}

protocol Identified {
    var identifier: String { get }
}

extension RemindersList: Identified {
    var identifier: String { id }
}

extension LibraryList: Identified {
    var identifier: String { list.id }
}

struct StoreContents {
    struct Account {
        let primaryKey: Int64
        let deleted: Bool
        let `public`: RemindersAccount
    }

    struct ListEntry {
        let primaryKey: Int64
        let list: RemindersList
    }

    struct ShapeViolation: Error {
        let detail: String
    }

    let file: String
    let accounts: [Account]
    let entries: [ListEntry]

    var lists: [RemindersList] { entries.map(\.list) }

    private struct Row {
        let primaryKey: Int64
        let kind: RemindersList.Kind
        let id: String
        let ckIdentifier: String?
        let externalIdentifier: String?
        let name: String?
        let deleted: Bool
        let account: Int64?
        let parent: Int64?
        let sharingSignal: Bool
        let smartType: String?
        let readOnly: Bool?
        let color: String?

        static func tombstone(_ primaryKey: Int64, _ kind: RemindersList.Kind) -> Row {
            Row(
                primaryKey: primaryKey, kind: kind, id: "", ckIdentifier: nil, externalIdentifier: nil, name: nil,
                deleted: true, account: nil, parent: nil, sharingSignal: false, smartType: nil, readOnly: nil,
                color: nil)
        }
    }

    static func read(_ database: ReadOnlyDatabase, shape: RemindersShape, file: String) throws -> StoreContents {
        let accounts = try readAccounts(database, shape: shape)
        let sharedLists = Set(
            try database.rows(
                "SELECT DISTINCT ZLIST FROM ZREMCDOBJECT WHERE Z_ENT = ? AND ZLIST IS NOT NULL "
                    + "AND coalesce(ZMARKEDFORDELETION, 0) = 0",
                [shape.shareeEntity]
            ).compactMap { $0[0].integer })
        let rows = try readLists(database, shape: shape)

        let accountIDs = Dictionary(
            accounts.map { ($0.primaryKey, $0.public.id) }, uniquingKeysWith: { first, _ in first })
        let byKey = Dictionary(rows.map { ($0.primaryKey, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [ListEntry] = []
        for row in rows where !row.deleted {
            var group: String?
            if let parent = row.parent, let parentRow = byKey[parent] {
                guard parentRow.kind == .group else {
                    throw ShapeViolation(detail: "a list whose parent is not a group")
                }
                group = parentRow.deleted ? nil : parentRow.id
            }
            entries.append(
                ListEntry(
                    primaryKey: row.primaryKey,
                    list: RemindersList(
                        id: row.id,
                        ckIdentifier: row.ckIdentifier,
                        externalIdentifier: row.externalIdentifier,
                        name: row.name,
                        kind: row.kind,
                        account: row.account.flatMap { accountIDs[$0] },
                        group: group,
                        smartType: row.smartType,
                        shared: row.sharingSignal || sharedLists.contains(row.primaryKey),
                        readOnly: row.readOnly,
                        color: row.color
                    )))
        }
        return StoreContents(file: file, accounts: accounts, entries: entries)
    }

    private static func readAccounts(_ database: ReadOnlyDatabase, shape: RemindersShape) throws -> [Account] {
        try database.rows(
            "SELECT Z_PK, ZIDENTIFIER, ZNAME, ZTYPE, ZINACTIVE, ZMARKEDFORDELETION FROM ZREMCDOBJECT WHERE Z_ENT = ? "
                + "ORDER BY Z_PK",
            [shape.accountEntity]
        ).map { row in
            guard let primaryKey = row[0].integer else { throw ShapeViolation(detail: "an account without a key") }
            guard let id = uuid(row[1]) else { throw ShapeViolation(detail: "an account identifier of the wrong type") }
            let name = try optionalText(row[2], "account name")
            let type = try optionalInteger(row[3], "account type")
            let inactive = try flag(row[4], "account inactive flag")
            let deleted = try flag(row[5], "account deletion flag")
            return Account(
                primaryKey: primaryKey,
                deleted: deleted,
                public: RemindersAccount(
                    id: id, kind: type == 2 ? .icloud : .other, type: type, name: name, active: !inactive && !deleted)
            )
        }
    }

    private static func readLists(_ database: ReadOnlyDatabase, shape: RemindersShape) throws -> [Row] {
        let hasColor = shape.optionalListColumns.contains("ZCOLOR")
        let hasReadOnly = shape.optionalListColumns.contains("ZDAISREADONLY")
        let hasShareData = shape.optionalListColumns.contains("ZCKSERVERSHAREDATA")
        let sql = """
            SELECT Z_PK, Z_ENT, ZIDENTIFIER, ZCKIDENTIFIER, ZEXTERNALIDENTIFIER, ZNAME, ZMARKEDFORDELETION, ZACCOUNT,
            ZISGROUP, ZPARENTLIST, ZPARENTLIST1, ZSHARINGSTATUS, ZSHAREDOWNERIDENTIFIER, ZSHAREDOWNERNAME,
            ZSHAREDOWNERADDRESS, ZSMARTLISTTYPE, \(hasColor ? "ZCOLOR" : "NULL"), \(hasReadOnly ? "ZDAISREADONLY" : "NULL"),
            \(hasShareData ? "ZCKSERVERSHAREDATA IS NOT NULL" : "0") FROM ZREMCDBASELIST ORDER BY Z_PK
            """
        return try database.rows(sql).map { row in
            guard let primaryKey = row[0].integer, let entity = row[1].integer else {
                throw ShapeViolation(detail: "a list without a key or entity")
            }
            let deleted = try flag(row[6], "list deletion flag")
            let kind: RemindersList.Kind
            switch entity {
            case shape.listEntity:
                switch row[8] {
                case .null, .integer(0): kind = .list
                case .integer(1): kind = .group
                default: throw ShapeViolation(detail: "a group flag it does not know")
                }
            case shape.smartListEntity:
                kind = .smart
            default:
                throw ShapeViolation(detail: "a list of entity \(entity), which it does not know")
            }
            guard let id = uuid(row[2]) else {
                if deleted, row[2].isNull || row[2].blob != nil {
                    return Row.tombstone(primaryKey, kind)
                }
                throw ShapeViolation(detail: "a list identifier of the wrong type")
            }
            let parentList = try optionalInteger(row[9], "parent list")
            let parentList1 = try optionalInteger(row[10], "parent list")
            if let parentList, let parentList1, parentList != parentList1 {
                throw ShapeViolation(detail: "a list with two parents")
            }
            let sharingStatus = try optionalInteger(row[11], "sharing status")
            if let sharingStatus, sharingStatus != 0, sharingStatus != 1 {
                Log.reminders.notice("A list has sharing status \(sharingStatus), which it reads as shared")
            }
            let sharingSignal =
                (sharingStatus ?? 0) != 0 || !row[12].isNull || !row[13].isNull || !row[14].isNull
                || row[18] == .integer(1)
            return Row(
                primaryKey: primaryKey,
                kind: kind,
                id: id,
                ckIdentifier: try optionalText(row[3], "CloudKit identifier"),
                externalIdentifier: try optionalText(row[4], "external identifier"),
                name: try optionalText(row[5], "list name"),
                deleted: deleted,
                account: try optionalInteger(row[7], "list account"),
                parent: parentList ?? parentList1,
                sharingSignal: sharingSignal,
                smartType: kind == .smart ? try optionalText(row[15], "smart list type") : nil,
                readOnly: try optionalInteger(row[17], "read-only flag").map { $0 != 0 },
                color: row[16].blob.flatMap(ListColor.hex)
            )
        }
    }

    static func uuid(_ value: SQLiteValue) -> String? {
        guard let bytes = value.blob, bytes.count == 16 else { return nil }
        let uuid = UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
        return uuid.uuidString
    }

    static func optionalText(_ value: SQLiteValue, _ what: String) throws -> String? {
        switch value {
        case .null: return nil
        case .text(let text): return text
        default: throw ShapeViolation(detail: "a \(what) of the wrong type")
        }
    }

    static func optionalInteger(_ value: SQLiteValue, _ what: String) throws -> Int64? {
        switch value {
        case .null: return nil
        case .integer(let number): return number
        default: throw ShapeViolation(detail: "a \(what) of the wrong type")
        }
    }

    static func flag(_ value: SQLiteValue, _ what: String) throws -> Bool {
        (try optionalInteger(value, what) ?? 0) != 0
    }
}

enum ListColor {
    // Reminders keeps a list's color as a keyed archive whose color object holds `red`, `green` and
    // `blue` from 0 to 1.
    static func hex(_ archive: [UInt8]) -> String? {
        guard
            let plist = try? PropertyListSerialization.propertyList(from: Data(archive), format: nil)
                as? [String: Any],
            let objects = plist["$objects"] as? [Any]
        else { return nil }
        for case let object as [String: Any] in objects {
            guard let red = component(object["red"]), let green = component(object["green"]),
                let blue = component(object["blue"])
            else { continue }
            return String(format: "#%02X%02X%02X", red, green, blue)
        }
        return nil
    }

    private static func component(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite else { return nil }
        return Int((min(max(double, 0), 1) * 255).rounded())
    }
}
