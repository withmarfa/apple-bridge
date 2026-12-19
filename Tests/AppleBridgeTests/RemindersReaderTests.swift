import AppleBridgeControl
import Foundation
import SQLite3
import Testing

@testable import AppleBridge

@Suite struct RemindersReaderTests {
    let temporary: TemporaryFolder
    let stores: URL

    init() throws {
        temporary = try TemporaryFolder()
        stores = try temporary.folder("Stores")
    }

    private func reason(_ body: () throws -> RemindersLists) -> Unavailable.Reason? {
        do {
            _ = try body()
            return nil
        } catch let error as Unavailable {
            return error.reason
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    @Test func readsListsGroupsAndSmartListsAcrossStores() throws {
        let cloud = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let cloudAccountID = UUID()
        let account = try cloud.account(id: cloudAccountID, type: 2, name: "iCloud")
        let group = try cloud.list(name: "Synthetic Group", account: account, group: true)
        let groupID = UUID()
        try cloud.execute("UPDATE ZREMCDBASELIST SET ZIDENTIFIER = x'\(Self.hex(groupID))' WHERE Z_PK = \(group)")
        let plainID = UUID()
        try cloud.list(
            id: plainID, name: "Synthetic Plain", account: account, ckIdentifier: "ck-synthetic",
            color: try ReminderStore.color(red: 1, green: 0.5, blue: 0), readOnly: 0)
        try cloud.list(name: "Synthetic Member", account: account, parent: group)
        try cloud.smartList(type: "com.apple.reminders.smartlist.flagged", account: account)
        try cloud.smartList(
            type: "com.apple.reminders.smartlist.custom", name: "Synthetic Smart", account: account, parent: group)

        let other = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let otherAccount = try other.account(type: 5, name: nil)
        try other.list(name: "Synthetic Other", account: otherAccount)
        _ = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.accounts.count == 2)
        let cloudAccount = try #require(result.accounts.first { $0.id == cloudAccountID.uuidString })
        #expect(
            cloudAccount
                == RemindersAccount(id: cloudAccountID.uuidString, kind: .icloud, type: 2, name: "iCloud", active: true)
        )
        #expect(result.accounts.contains { $0.kind == .other && $0.type == 5 && $0.name == nil && $0.active })

        #expect(result.lists.count == 6)
        #expect(result.lists.filter { $0.kind == .list }.count == 3)
        #expect(result.lists.filter { $0.kind == .group }.count == 1)
        #expect(result.lists.filter { $0.kind == .smart }.count == 2)

        let plain = try #require(result.lists.first { $0.id == plainID.uuidString })
        #expect(plain.ckIdentifier == "ck-synthetic")
        #expect(plain.account == cloudAccountID.uuidString)
        #expect(plain.color == "#FF8000")
        #expect(plain.readOnly == false)
        #expect(plain.group == nil)
        #expect(plain.shared == false)

        let members = result.lists.filter { $0.group == groupID.uuidString }
        #expect(members.map(\.kind).sorted { $0.rawValue < $1.rawValue } == [.list, .smart])
        let flagged = try #require(result.lists.first { $0.smartType == "com.apple.reminders.smartlist.flagged" })
        #expect(flagged.name == nil)
        #expect(result.lists.allSatisfy { $0.kind == .smart || $0.smartType == nil })
    }

    @Test func dropsTombstonesAndKeepsInactiveAccountsLists() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let active = try store.account()
        let inactiveID = UUID()
        let inactive = try store.account(id: inactiveID, type: 1, inactive: true)
        try store.list(account: active)
        try store.list(account: active, deleted: true)
        try store.smartList(type: "com.apple.reminders.smartlist.custom", account: active, deleted: true)
        try store.list(account: inactive)
        try store.insert(
            "ZREMCDBASELIST",
            ["Z_ENT": .integer(store.model.list), "ZIDENTIFIER": .null, "ZMARKEDFORDELETION": .integer(1)])

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.lists.count == 2)
        let inactiveList = try #require(result.lists.first { $0.account == inactiveID.uuidString })
        #expect(inactiveList.kind == .list)
        #expect(result.accounts.first { $0.id == inactiveID.uuidString }?.active == false)
    }

    @Test func aListWithNoNameOrAccountRowIsStillReported() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account()
        try store.list(name: nil, account: 999)
        try store.list(name: nil, account: nil)

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.lists.count == 2)
        #expect(result.lists.allSatisfy { $0.name == nil && $0.account == nil })
    }

    @Test func aMemberOfADeletedGroupHasNoGroup() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let account = try store.account()
        let group = try store.list(account: account, group: true, deleted: true)
        try store.list(account: account, parent: group)
        try store.list(account: account, parent: 12_345)

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.lists.count == 2)
        #expect(result.lists.allSatisfy { $0.group == nil })
    }

    @Test(arguments: [
        "status", "unknown status", "owner identifier", "owner name", "sharee",
    ])
    func everySignOfSharingMarksAListShared(signal: String) throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let account = try store.account()
        let id = UUID()
        switch signal {
        case "status": try store.list(id: id, account: account, sharingStatus: 1)
        case "unknown status": try store.list(id: id, account: account, sharingStatus: 2)
        case "owner identifier": try store.list(id: id, account: account, sharingStatus: 0, ownerIdentifier: UUID())
        case "owner name": try store.list(id: id, account: account, ownerName: "Synthetic Owner")
        default: try store.sharee(list: try store.list(id: id, account: account, sharingStatus: 0))
        }
        try store.list(account: account, sharingStatus: 0)
        try store.sharee(list: try store.list(account: account), deleted: true)

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.lists.count == 3)
        #expect(result.lists.filter(\.shared).map(\.id) == [id.uuidString])
    }

    @Test func anEmptyStoreWithAnAccountIsEmptyNotUnavailable() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account()

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.lists.isEmpty)
        #expect(result.accounts.count == 1)
    }

    @Test func noStoreFileIsStoreMissing() throws {
        FileManager.default.createFile(atPath: stores.appending(path: "Data-notes.txt").path, contents: Data())
        try FileManager.default.createDirectory(
            at: stores.appending(path: "Data-folder.sqlite"), withIntermediateDirectories: true)
        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeMissing)
        #expect(reason { try RemindersReader.fixture(stores.appending(path: "absent")).lists() } == .storeMissing)
    }

    @Test func anUnreadableFolderIsFullDiskAccess() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account()
        store.close()
        #expect(chmod(stores.path, 0o000) == 0)
        defer { chmod(stores.path, 0o700) }

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .fullDiskAccess)
        #expect(Access.folder(stores) == .denied)
    }

    @Test func noAccountInAnyStoreIsNoAccount() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account(deleted: true)
        _ = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .noAccount)
    }

    @Test func entityNumbersAreLookedUpPerStore() throws {
        let current = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite", model: .current)
        try current.list(account: try current.account())
        let older = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try older.smartList(type: "com.apple.reminders.smartlist.all", account: try older.account(type: 1))
        let moved = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite", model: .moved)
        try moved.list(account: try moved.account(), group: true)

        let result = try RemindersReader.fixture(stores).lists()

        #expect(result.accounts.count == 3)
        #expect(Set(result.lists.map(\.kind)) == [.list, .smart, .group])
        #expect(result.lists.allSatisfy { $0.account != nil })
    }

    @Test(arguments: [
        "ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSHARINGSTATUS",
        "ALTER TABLE ZREMCDOBJECT DROP COLUMN ZINACTIVE",
        "DELETE FROM Z_PRIMARYKEY WHERE Z_NAME = 'REMCDSharee'",
        "DROP TABLE ZREMCDOBJECT",
    ])
    func aMissingTableColumnOrEntityIsStoreShape(change: String) throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        try store.execute(change)

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aMissingOptionalColumnGivesANullField() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(
            account: try store.account(), color: try ReminderStore.color(red: 0, green: 0, blue: 1), readOnly: 1)
        try store.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZCOLOR")
        try store.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZDAISREADONLY")

        let list = try #require(try RemindersReader.fixture(stores).lists().lists.first)
        #expect(list.color == nil)
        #expect(list.readOnly == nil)
    }

    @Test func aStoreOfUnknownShapeIsPassedOverOnlyWhenItHoldsNoRows() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let odd = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try odd.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSMARTLISTTYPE")

        #expect(try RemindersReader.fixture(stores).lists().lists.count == 1)

        try odd.list(account: nil)
        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test(arguments: [
        "ALTER TABLE ZREMCDBASELIST RENAME TO ZREMCDBASELIST2; ALTER TABLE ZREMCDOBJECT RENAME TO ZREMCDOBJECT2",
        "ALTER TABLE ZREMCDOBJECT RENAME TO ZREMCDOBJECT2",
        "ALTER TABLE ZREMCDBASELIST RENAME TO ZREMCDBASELIST2",
        "DROP TABLE ZREMCDOBJECT",
    ])
    func aStoreWithMissingTablesAndRowsIsNeverPassedOver(change: String) throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let renamed = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try renamed.list(account: try renamed.account())
        try renamed.execute(change)

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aStoreWithNoTablesOrOnlyEmptyTablesIsPassedOver() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        FileManager.default.createFile(atPath: stores.appending(path: "Data-blank.sqlite").path, contents: Data())
        let empty = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try empty.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSMARTLISTTYPE")

        #expect(try RemindersReader.fixture(stores).lists().lists.count == 1)
    }

    @Test func aStoreHoldingOnlyADeletedAccountIsNeverPassedOver() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let odd = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try odd.account(deleted: true)
        try odd.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSMARTLISTTYPE")

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aStoreHoldingOnlyDeletedListsIsNeverPassedOver() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let odd = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try odd.list(account: nil, deleted: true)
        try odd.execute("ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSMARTLISTTYPE")

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aRowInATableOfAnUnknownNameIsNeverPassedOver() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let odd = try ReminderStore(folder: stores, name: "Data-local.sqlite", model: .older)
        try odd.execute(
            "CREATE TABLE ZREMCDNEWLIST (Z_PK INTEGER PRIMARY KEY, ZNAME VARCHAR); "
                + "INSERT INTO ZREMCDNEWLIST (ZNAME) VALUES ('Synthetic'); "
                + "ALTER TABLE ZREMCDBASELIST DROP COLUMN ZSMARTLISTTYPE")

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aStoreFileThatVanishesAfterListingIsStoreBusy() throws {
        let good = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try good.list(account: try good.account())
        let replaced = try ReminderStore(folder: stores, name: "Data-local.sqlite")
        try replaced.list(account: try replaced.account())
        #expect(try RemindersReader.fixture(stores).lists().lists.count == 2)

        var reader = RemindersReader.fixture(stores)
        let folder = stores
        reader.readEntry = { directory in
            guard let entry = readdir(directory) else { return nil }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "Data-local.sqlite" {
                let path = folder.appending(path: name).path
                rename(path, path + ".moved")
            }
            return entry
        }

        let error = #expect(throws: Unavailable.self) { try reader.lists() }
        #expect(error?.reason == .storeBusy)
        #expect(error?.retry == true)
    }

    @Test func anEntryThatCannotBeInspectedIsUnavailableNotSkipped() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        store.close()
        #expect(chmod(stores.path, 0o400) == 0)
        defer { chmod(stores.path, 0o700) }

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .fullDiskAccess)
    }

    @Test func aFailedDirectoryReadIsUnavailableNotAShortList() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        #expect(try RemindersReader.fixture(stores).lists().lists.count == 1)

        var reader = RemindersReader.fixture(stores)
        reader.readEntry = { _ in
            errno = EIO
            return nil
        }

        #expect(reason { try reader.lists() } == .storeShape)
    }

    @Test(arguments: [
        "UPDATE ZREMCDBASELIST SET Z_ENT = 99",
        "UPDATE ZREMCDBASELIST SET ZSHARINGSTATUS = 'shared'",
        "UPDATE ZREMCDBASELIST SET ZISGROUP = 7",
        "UPDATE ZREMCDBASELIST SET ZIDENTIFIER = 'not a blob'",
        "UPDATE ZREMCDBASELIST SET ZIDENTIFIER = x'0011'",
        "UPDATE ZREMCDBASELIST SET ZNAME = x'00'",
        "UPDATE ZREMCDBASELIST SET ZPARENTLIST = 1, ZPARENTLIST1 = 2",
        "UPDATE ZREMCDOBJECT SET ZIDENTIFIER = 'text'",
    ])
    func anUnexpectedValueIsStoreShape(change: String) throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let account = try store.account()
        try store.list(account: account, group: true)
        try store.list(account: account)
        try store.execute(change)

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aParentThatIsNotAGroupIsStoreShape() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        let account = try store.account()
        let plain = try store.list(account: account)
        try store.list(account: account, parent: plain)

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aListIdentifierRepeatedAcrossStoresIsStoreShape() throws {
        let id = UUID()
        for _ in 0..<2 {
            let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
            try store.list(id: id, account: try store.account())
        }
        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    @Test func aFileThatIsNotADatabaseIsStoreShape() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account()
        try Data("not a database, padded past the header size of a SQLite file".utf8)
            .write(to: stores.appending(path: "Data-local.sqlite"))

        #expect(reason { try RemindersReader.fixture(stores).lists() } == .storeShape)
    }

    // An ordinary WAL writer never blocks a reader; an exclusive lock does, as during a checkpoint
    // or a migration.
    @Test func aLockedStoreIsStoreBusyWithRetry() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        try store.execute("PRAGMA locking_mode = EXCLUSIVE")
        try store.execute("BEGIN EXCLUSIVE")
        defer { try? store.execute("COMMIT") }

        let start = ContinuousClock.now
        do {
            _ = try RemindersReader.fixture(stores, busyTimeout: .milliseconds(300)).lists()
            Issue.record("a locked store was read")
        } catch {
            #expect(error.reason == .storeBusy)
            #expect(error.retry)
        }
        #expect(ContinuousClock.now - start >= .milliseconds(250))
    }

    @Test func anOrdinaryWriterDoesNotBlockAReader() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        try store.execute("BEGIN IMMEDIATE")
        try store.list(account: nil)
        defer { try? store.execute("COMMIT") }

        #expect(try RemindersReader.fixture(stores).lists().lists.count == 1)
    }

    @Test func theReaderNeverWritesTheStore() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite", wal: false)
        try store.list(account: try store.account())
        store.close()
        let before = try Data(contentsOf: store.url)

        _ = try RemindersReader.fixture(stores).lists()

        #expect(try Data(contentsOf: store.url) == before)
    }

    @Test func listsEncodeWithExplicitNulls() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(name: nil, account: try store.account(name: nil))

        let json = try #require(
            String(data: Answer.encode(try RemindersReader.fixture(stores).lists()), encoding: .utf8))

        for field in [
            #""name":null"#, #""group":null"#, #""ckIdentifier":null"#, #""smartType":null"#, #""color":null"#,
        ] {
            #expect(json.contains(field))
        }
    }

    private static func hex(_ uuid: UUID) -> String {
        ReminderStore.bytes(uuid).map { String(format: "%02x", $0) }.joined()
    }
}
