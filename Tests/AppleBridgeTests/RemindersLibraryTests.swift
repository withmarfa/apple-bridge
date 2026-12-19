import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

// A store a `@Sendable` hook may write to, from the one thread a read runs on.
final class StoreBox: @unchecked Sendable {
    var store: ReminderStore?
    var calls = 0
}

@Suite struct RemindersLibraryTests {
    typealias Seconds = ReminderDecodingTests

    let temporary: TemporaryFolder
    let stores: URL

    init() throws {
        temporary = try TemporaryFolder()
        stores = try temporary.folder("Stores")
    }

    private func store(_ model: ReminderStore.Model = .current, name: String? = nil) throws -> ReminderStore {
        try ReminderStore(folder: stores, name: name ?? "Data-\(UUID().uuidString).sqlite", model: model)
    }

    private func library() throws -> RemindersLibrary {
        try RemindersReader.fixture(stores).library()
    }

    private func reminder(_ id: UUID, in library: RemindersLibrary? = nil) throws -> LibraryReminder {
        try #require(try (library ?? self.library()).reminders.first { $0.id == id.uuidString })
    }

    private func reason(_ body: () throws -> Void) -> Unavailable.Reason? {
        do {
            try body()
            return nil
        } catch let error as Unavailable {
            return error.reason
        } catch {
            Issue.record("unexpected error \(error)")
            return nil
        }
    }

    @Test func readsEveryFieldOfAReminder() throws {
        let store = try store()
        let accountID = UUID()
        let listID = UUID()
        let list = try store.list(id: listID, name: "Synthetic List", account: try store.account(id: accountID))
        let sectionID = UUID()
        try store.section(id: sectionID, list: list, name: "Synthetic Section")
        let parentID = UUID()
        let parent = try store.reminder(id: parentID, list: list, title: "Synthetic Parent")
        let id = UUID()
        let reminder = try store.reminder(
            id: id, list: list, title: "Synthetic Reminder", parent: parent,
            [
                "ZNOTES": .text("Synthetic notes\nover two lines"), "ZCOMPLETED": .integer(1),
                "ZCOMPLETIONDATE": .integer(Int64(Seconds.seconds(2026, 7, 2, 10))),
                "ZDUEDATE": .integer(Int64(Seconds.seconds(2026, 7, 1, 8, 30))),
                "ZSTARTDATE": .integer(Int64(Seconds.seconds(2026, 6, 30, 8, 30))), "ZTIMEZONE": .text("Europe/London"),
                "ZPRIORITY": .integer(5), "ZFLAGGED": .integer(1), "ZICSURL": .text("https://example.com/synthetic"),
                "ZISURGENTSTATEENABLEDFORCURRENTUSER": .integer(1),
                "ZDUEDATEDELTAALERTSDATA": .json(
                    #"{"dueDateDeltaAlerts":[{"dueDateDeltaUnit":1,"dueDateDeltaCount":-2,"identifier":"x"}]}"#),
            ])
        try store.memberships(list: list, [(id, sectionID)])
        try store.tag(reminder: reminder, name: "synthetic")
        try store.tag(reminder: reminder, name: "another")
        try store.alarm(
            reminder: reminder,
            .date(#"{"year":2026,"month":7,"day":1,"hour":9,"minute":30,"timeZone":{"identifier":"Europe/London"}}"#))
        try store.alarm(reminder: reminder, .interval(0), original: "synthetic-original")
        try store.alarm(reminder: reminder, .location(title: "Synthetic Place"))
        try store.alarm(reminder: reminder, .vehicle(2))
        try store.attachment(
            reminder: reminder, entity: "REMCDImageAttachment",
            ["ZUTI": .text("public.png"), "ZFILENAME": .text("synthetic.png"), "ZFILESIZE": .integer(1234)])
        try store.rule(reminder: reminder)

        let library = try library()
        let read = try self.reminder(id, in: library)

        #expect(read.list == listID.uuidString)
        #expect(read.account == accountID.uuidString)
        #expect(read.title == "Synthetic Reminder")
        #expect(read.notes == "Synthetic notes\nover two lines")
        #expect(read.completed)
        #expect(read.completionDate == "2026-07-02T10:00:00.000Z")
        #expect(read.due == ReminderDate(date: "2026-07-01", time: "09:30", timeZone: "Europe/London"))
        #expect(read.start == ReminderDate(date: "2026-06-30", time: "09:30", timeZone: "Europe/London"))
        #expect(read.priority == 5)
        #expect(read.flagged)
        #expect(read.url == "https://example.com/synthetic")
        #expect(read.urlSource == .field)
        #expect(read.tags == ["another", "synthetic"])
        #expect(read.parent == parentID.uuidString)
        #expect(read.section == sectionID.uuidString)
        #expect(read.position == 1)
        #expect(read.urgent == true)
        #expect(read.earlyReminders == [EarlyReminder(count: -2, unit: 1)])
        #expect(read.creationDate == "2026-07-01T12:00:00.000Z")
        #expect(read.changedAt == "2026-07-01T12:00:05.250Z")
        #expect(read.unreadable.isEmpty)
        #expect(read.alarms.map(\.type) == [.date, .interval, .location, .vehicle])
        #expect(read.alarms[0].date == ReminderDate(date: "2026-07-01", time: "09:30", timeZone: "Europe/London"))
        #expect(read.alarms[1].interval == 0)
        #expect(read.alarms.map(\.copy) == [false, true, false, false])
        #expect(read.alarms[2].location?.title == "Synthetic Place")
        #expect(read.alarms[2].location?.radius == 100)
        #expect(read.alarms[3].vehicleEvent == 2)
        #expect(
            read.attachments
                == [ReminderAttachment(kind: .image, name: "synthetic.png", size: 1234, type: "public.png")])
        let rule = try #require(read.repeat?.rules.first)
        #expect(read.repeat?.decoded == true)
        #expect(rule.frequency == 0)
        #expect(rule.interval == 1)
        #expect(rule.daysOfTheWeek == [])
        #expect(rule.daysOfTheMonth == nil)

        let parentRead = try self.reminder(parentID, in: library)
        #expect(parentRead.parent == nil)
        #expect(parentRead.position == 0)
        #expect(parentRead.due == nil)
        #expect(parentRead.tags.isEmpty && parentRead.alarms.isEmpty && parentRead.attachments.isEmpty)
        #expect(parentRead.repeat == nil)
        #expect(parentRead.urlSource == nil)

        let listRead = try #require(library.lists.first { $0.list.id == listID.uuidString })
        #expect(listRead.sections == [ReminderSection(id: sectionID.uuidString, name: "Synthetic Section")])
        #expect(library.reminders.map(\.id) == library.reminders.map(\.id).sorted())
    }

    @Test func aReminderEncodesEveryFieldWithExplicitNulls() throws {
        let store = try store()
        let id = UUID()
        try store.reminder(id: id, list: try store.list(account: try store.account()), title: nil)

        let json = try #require(String(data: Answer.encode(try reminder(id)), encoding: .utf8))

        for field in [
            #""title":null"#, #""notes":null"#, #""completionDate":null"#, #""due":null"#, #""start":null"#,
            #""url":null"#, #""urlSource":null"#, #""parent":null"#, #""section":null"#, #""repeat":null"#,
            #""tags":[]"#, #""alarms":[]"#, #""attachments":[]"#, #""earlyReminders":[]"#, #""unreadable":[]"#,
            #""urgent":null"#, #""position":0"#, #""priority":0"#, #""flagged":false"#, #""completed":false"#,
        ] {
            #expect(json.contains(field), "\(field)")
        }
    }

    @Test func aStoreThatVanishesAfterListingIsStoreBusy() throws {
        let good = try store()
        try good.reminder(list: try good.list(account: try good.account()))
        let replaced = try store(name: "Data-local.sqlite")
        try replaced.reminder(list: try replaced.list(account: try replaced.account()))
        #expect(try library().reminders.count == 2)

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

        #expect(reason { _ = try reader.library() } == .storeBusy)
    }

    @Test func aStoreReplacedWhileAnotherIsReadIsReadAgain() throws {
        let first = try store(name: "Data-a.sqlite")
        let oldID = UUID()
        try first.reminder(id: oldID, list: try first.list(account: try first.account()))
        first.close()
        let second = try store(name: "Data-b.sqlite")
        try second.reminder(list: try second.list(account: try second.account()))

        let newID = UUID()
        let box = StoreBox()
        var reader = RemindersReader.fixture(stores)
        let folder = stores
        reader.afterStoreRead = { file in
            box.calls += 1
            guard file.lastPathComponent == "Data-b.sqlite", box.store == nil else { return }
            for suffix in ["", "-wal", "-shm"] { unlink(folder.appending(path: "Data-a.sqlite" + suffix).path) }
            let replacement = try? ReminderStore(folder: folder, name: "Data-a.sqlite")
            _ = try? replacement?.reminder(id: newID, list: try replacement?.list(account: try replacement?.account()))
            box.store = replacement
        }

        let library = try reader.library()

        #expect(box.calls == 4)
        #expect(library.reminders.contains { $0.id == newID.uuidString })
        #expect(!library.reminders.contains { $0.id == oldID.uuidString })
    }

    // An ordinary WAL writer never blocks a reader; an exclusive lock does, as during a checkpoint
    // or a migration.
    @Test func aLockedStoreIsStoreBusy() throws {
        let store = try store()
        try store.reminder(list: try store.list(account: try store.account()))
        try store.execute("PRAGMA locking_mode = EXCLUSIVE")
        try store.execute("BEGIN EXCLUSIVE")
        defer { try? store.execute("COMMIT") }

        let reader = RemindersReader.fixture(stores, busyTimeout: .milliseconds(100))
        #expect(reason { _ = try reader.library() } == .storeBusy)
    }

    @Test func aStoreOfTheOlderModelWithRemindersIsRead() throws {
        let store = try store(.older, name: "Data-local.sqlite")
        #expect(store.model.triggerEntityColumn == "Z17_TRIGGER")
        #expect(store.model.accountRemindersColumn == "Z15REMINDERS")
        let list = try store.list(account: try store.account(type: 1))
        let id = UUID()
        let reminder = try store.reminder(
            id: id, list: list, ["ZDUEDATE": .integer(Int64(Seconds.seconds(2026, 7, 1)))])
        try store.set("ZREMCDREMINDER", reminder, ["ZALLDAY": .integer(1)])
        try store.tag(reminder: reminder, name: "synthetic")
        try store.alarm(reminder: reminder, .interval(0))
        try store.attachment(
            reminder: reminder, ["ZURL": .text("https://example.com/older"), "ZUTI": .text("public.url")])
        try store.rule(reminder: reminder)

        let read = try self.reminder(id)

        #expect(read.due == ReminderDate(date: "2026-07-01", time: nil, timeZone: nil))
        #expect(read.tags == ["synthetic"])
        #expect(read.alarms.map(\.type) == [.interval])
        #expect(read.url == "https://example.com/older")
        #expect(read.repeat?.rules.count == 1)
        #expect(read.urgent == nil)
        #expect(read.changedAt == "2026-07-01T12:00:05.250Z")
    }

    @Test func pointerColumnsAreResolvedFromTheStoresOwnModel() throws {
        let store = try store(.moved)
        #expect(store.model.columns.hashtagReminder == "ZREMINDER4")
        let list = try store.list(account: try store.account())
        let id = UUID()
        let reminder = try store.reminder(id: id, list: list)
        try store.tag(reminder: reminder, name: "synthetic")
        try store.alarm(reminder: reminder, .interval(60))
        try store.attachment(reminder: reminder, ["ZURL": .text("https://example.com/moved")])
        try store.rule(reminder: reminder)
        // A row of the entity this model gives `ZREMINDER` to is no alarm, tag, attachment or rule.
        try store.insert(
            "ZREMCDOBJECT",
            ["Z_ENT": .integer(store.model.numbers["REMCDAardvark", default: 0]), "ZREMINDER": .integer(reminder)])

        let read = try self.reminder(id)

        #expect(read.tags == ["synthetic"])
        #expect(read.alarms == [ReminderAlarm(type: .interval, interval: 60)])
        #expect(read.url == "https://example.com/moved")
        #expect(read.urlSource == .attachment)
        #expect(read.repeat?.rules.count == 1)
    }

    @Test(arguments: ["REMCDHashtag", "REMCDAlarm", "REMCDURLAttachment", "REMCDRecurrenceRule"])
    func rowsInAnotherEntitysColumnAreStoreShape(entity: String) throws {
        let store = try store()
        let reminder = try store.reminder(list: try store.list(account: try store.account()))
        try store.tag(reminder: reminder, name: "synthetic")
        #expect(try library().reminders.count == 1)

        // `ZREMINDER5` is the placeholder's column in this model, and no other entity's.
        try store.insert(
            "ZREMCDOBJECT",
            ["Z_ENT": .integer(store.model.numbers[entity, default: 0]), "ZREMINDER5": .integer(reminder)])

        #expect(reason { _ = try library() } == .storeShape)
    }

    @Test(arguments: [
        "DELETE FROM Z_MODELCACHE", "UPDATE Z_MODELCACHE SET Z_CONTENT = x'0102030405'", "DROP TABLE Z_MODELCACHE",
        "ALTER TABLE ZREMCDOBJECT DROP COLUMN ZREMINDER3", "ALTER TABLE ZREMCDREMINDER DROP COLUMN ZDUEDATE",
        "DELETE FROM Z_PRIMARYKEY WHERE Z_NAME = 'REMCDHashtag'", "DROP TABLE ZREMCDBASESECTION",
    ])
    func aStoreItCannotResolveIsStoreShapeUnlessItHoldsNothing(change: String) throws {
        let good = try store()
        try good.reminder(list: try good.list(account: try good.account()))
        let odd = try store(name: "Data-local.sqlite")
        try odd.execute(change)
        #expect(try library().reminders.count == 1)

        try odd.account()
        #expect(reason { _ = try library() } == .storeShape)
        #expect(try RemindersReader.fixture(stores).lists().lists.count == 1)
    }

    @Test func aReminderWithNoChildRowsHasEmptyParts() throws {
        let store = try store()
        let id = UUID()
        try store.reminder(id: id, list: try store.list(account: try store.account()))

        let read = try reminder(id)

        #expect(read.tags.isEmpty && read.alarms.isEmpty && read.attachments.isEmpty && read.earlyReminders.isEmpty)
        #expect(read.repeat == nil && read.section == nil && read.parent == nil)
    }

    @Test func aDateStoredAsARealOrAnIntegerIsRead() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let id = UUID()
        try store.reminder(
            id: id, list: list,
            [
                "ZDUEDATE": .real(Seconds.seconds(2026, 7, 1, 9, 30) + 0.5),
                "ZSTARTDATE": .real(Seconds.seconds(2026, 7, 1, 9, 30) + 0.5), "ZCOMPLETED": .integer(1),
                "ZCOMPLETIONDATE": .integer(Int64(Seconds.seconds(2026, 7, 2))),
                "ZCREATIONDATE": .integer(Int64(Seconds.seconds(2026, 6, 1))),
                "ZLASTMODIFIEDDATE": .integer(Int64(Seconds.seconds(2026, 6, 2))),
            ])

        let read = try reminder(id)

        #expect(read.due == ReminderDate(date: "2026-07-01", time: "09:30", timeZone: nil))
        #expect(read.start == read.due)
        #expect(read.completionDate == "2026-07-02T00:00:00.000Z")
        #expect(read.creationDate == "2026-06-01T00:00:00.000Z")
        #expect(read.changedAt == "2026-06-02T00:00:00.000Z")
    }

    @Test func theThreeDateFormsAreServedWithoutDriftingAnHourOrADay() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        var expected: [UUID: ReminderDate] = [:]
        for (month, day) in [(7, 1), (1, 15)] {
            let date = String(format: "2026-%02d-%02d", month, day)
            let floating = UUID()
            try store.reminder(
                id: floating, list: list, ["ZDUEDATE": .integer(Int64(Seconds.seconds(2026, month, day, 9, 30)))])
            expected[floating] = ReminderDate(date: date, time: "09:30", timeZone: nil)
            let allDay = UUID()
            try store.reminder(
                id: allDay, list: list,
                ["ZDUEDATE": .integer(Int64(Seconds.seconds(2026, month, day))), "ZALLDAY": .integer(1)])
            expected[allDay] = ReminderDate(date: date, time: nil, timeZone: nil)
            let zoned = UUID()
            try store.reminder(
                id: zoned, list: list,
                [
                    "ZDUEDATE": .integer(Int64(Seconds.seconds(2026, month, day, month == 7 ? 8 : 9, 30))),
                    "ZTIMEZONE": .text("Europe/London"),
                ])
            expected[zoned] = ReminderDate(date: date, time: "09:30", timeZone: "Europe/London")
        }

        let library = try library()

        #expect(expected.count == 6)
        for (id, date) in expected {
            #expect(try reminder(id, in: library).due == date)
        }
    }

    @Test func tombstonesAndOrphansAreNotServed() throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account)
        let id = UUID()
        let live = try store.reminder(id: id, list: list)
        try store.tag(reminder: live, name: "kept")
        try store.alarm(reminder: live, .interval(0))
        try store.attachment(reminder: live, ["ZURL": .text("https://example.com/kept")])
        try store.rule(reminder: live)
        let section = UUID()
        try store.section(id: section, list: list, name: "Kept")

        let dead = try store.reminder(list: nil, deleted: true)
        let deadInList = try store.reminder(list: list, deleted: true)
        let deadList = try store.list(account: account, deleted: true)
        let unlisted = UUID()
        try store.reminder(id: unlisted, list: deadList)
        let childOfDead = UUID()
        try store.reminder(id: childOfDead, list: list, parent: deadInList)

        try store.tag(reminder: live, name: "tombstone", deleted: true)
        try store.set(
            "ZREMCDOBJECT", try store.tag(reminder: live, name: "marked"), ["ZMARKEDFORDELETION": .integer(1)])
        try store.tag(reminder: dead, name: "orphan")
        try store.tag(reminder: nil, name: "ownerless")
        try store.tag(reminder: 424_242, name: "dangling")
        try store.alarm(reminder: live, .interval(30), deleted: true)
        try store.alarm(reminder: nil, .interval(45))
        try store.alarm(reminder: dead, .interval(50))
        try store.attachment(reminder: live, deleted: true, ["ZURL": .text("https://example.com/deleted")])
        try store.attachment(reminder: nil, ["ZURL": .text("https://example.com/ownerless")])
        try store.rule(reminder: live, deleted: true, ["ZFREQUENCY": .integer(3)])
        try store.rule(reminder: dead)
        try store.section(list: list, name: "Deleted", deleted: true)
        try store.section(list: nil, name: "Ownerless")

        let library = try library()

        #expect(Set(library.reminders.map(\.id)) == [id.uuidString, childOfDead.uuidString])
        let read = try reminder(id, in: library)
        #expect(read.tags == ["kept"])
        #expect(read.alarms == [ReminderAlarm(type: .interval, interval: 0)])
        #expect(read.attachments == [ReminderAttachment(kind: .url, url: "https://example.com/kept")])
        #expect(read.url == "https://example.com/kept")
        #expect(read.repeat?.rules.map(\.frequency) == [0])
        #expect(try reminder(childOfDead, in: library).parent == nil)
        #expect(library.lists.count == 1)
        #expect(library.lists[0].sections == [ReminderSection(id: section.uuidString, name: "Kept")])
    }

    @Test func aSectionComesFromLiveMembershipsOnly() throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account)
        let other = try store.list(account: account)
        let section = UUID()
        try store.section(id: section, list: list)
        let newer = UUID()
        try store.section(id: newer, list: list)
        let foreign = UUID()
        try store.section(id: foreign, list: other)
        let deleted = UUID()
        try store.section(id: deleted, list: list, deleted: true)

        let ids = (0..<7).map { _ in UUID() }
        for id in ids.prefix(6) { try store.reminder(id: id, list: list) }
        try store.reminder(id: ids[6], list: other)
        try store.memberships(
            list: list,
            [
                (ids[0], section), (ids[1], nil), (ids[3], foreign), (ids[4], deleted), (ids[5], section),
                (ids[5], newer), (ids[6], section), (UUID(), section),
            ])
        // A stale entry: the reminder it names is a live reminder of the other list.
        try store.memberships(list: other, [(ids[2], foreign)])

        let library = try library()
        let sections = try ids.map { try reminder($0, in: library).section }

        #expect(sections == [section.uuidString, nil, nil, nil, nil, newer.uuidString, nil])
    }

    @Test func aSectionIsMatchedByEitherOfItsIdentifiers() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let section = UUID()
        try store.section(id: section, list: list, ckIdentifier: .some(nil))
        let cloud = UUID()
        let cloudName = UUID()
        try store.section(id: cloud, list: list, ckIdentifier: cloudName.uuidString.lowercased())
        let first = UUID()
        try store.reminder(id: first, list: list, ["ZCKIDENTIFIER": .null])
        let second = UUID()
        let secondName = UUID()
        try store.reminder(id: second, list: list, ["ZCKIDENTIFIER": .text(secondName.uuidString.lowercased())])
        try store.memberships(list: list, [(first, section), (secondName, cloudName)])

        let library = try library()

        #expect(try reminder(first, in: library).section == section.uuidString)
        #expect(try reminder(second, in: library).section == cloud.uuidString)
    }

    @Test func sectionsFollowTheListsOwnOrderWhenItKeepsOne() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let ids = (0..<4).map { _ in UUID() }
        for (index, id) in ids.enumerated() { try store.section(id: id, list: list, name: "Section \(index)") }

        #expect(try library().lists[0].sections.map(\.id) == ids.map(\.uuidString))

        // The JSON names a section that is gone and leaves one out, which then follows the others.
        try store.sectionOrder(list: list, [ids[2], UUID(), ids[0], ids[3]])
        #expect(try library().lists[0].sections.map(\.id) == [ids[2], ids[0], ids[3], ids[1]].map(\.uuidString))

        try store.set("ZREMCDBASELIST", list, ["ZSECTIONIDSORDERINGASDATA": .json(#"{"minimumSupportedVersion":1}"#)])
        #expect(try library().lists[0].sections.map(\.id) == ids.map(\.uuidString))
    }

    @Test func positionFollowsTheOrderOfTheList() throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account)
        let other = try store.list(account: account)
        let ids = (0..<3).map { _ in UUID() }
        try store.reminder(id: ids[0], list: list, ["Z_FOK_LIST": .integer(3072)])
        try store.reminder(id: ids[1], list: list, ["Z_FOK_LIST": .integer(1024)])
        try store.reminder(id: ids[2], list: list, ["Z_FOK_LIST": .null])
        let elsewhere = UUID()
        try store.reminder(id: elsewhere, list: other)

        let library = try library()

        #expect(try ids.map { try reminder($0, in: library).position } == [1, 0, 2])
        #expect(try reminder(elsewhere, in: library).position == 0)
    }

    @Test func aTagIsServedByItsOwnNameNotItsLabels() throws {
        let store = try store()
        let id = UUID()
        let reminder = try store.reminder(id: id, list: try store.list(account: try store.account()))
        try store.tag(reminder: reminder, name: "Errands", label: "errands")
        try store.tag(reminder: reminder, name: "Errands", label: "errands")
        try store.tag(reminder: reminder, name: nil, label: "labelled")

        #expect(try self.reminder(id).tags == ["Errands", "labelled"])
    }

    @Test func aURLComesFromTheFieldOrAnAttachmentAndTheAttachmentWins() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let field = UUID()
        try store.reminder(id: field, list: list, ["ZICSURL": .text("https://example.com/field")])
        let attached = UUID()
        try store.attachment(
            reminder: try store.reminder(id: attached, list: list),
            ["ZURL": .text("https://example.com/attachment"), "ZUTI": .text("public.url")])
        let both = UUID()
        let bothKey = try store.reminder(id: both, list: list, ["ZICSURL": .text("https://example.com/field")])
        try store.attachment(reminder: bothKey, ["ZURL": .text("https://example.com/first")])
        try store.attachment(reminder: bothKey, ["ZURL": .text("https://example.com/second")])
        let neither = UUID()
        try store.attachment(reminder: try store.reminder(id: neither, list: list), ["ZURL": .null])

        let library = try library()

        #expect(try reminder(field, in: library).url == "https://example.com/field")
        #expect(try reminder(field, in: library).urlSource == .field)
        #expect(try reminder(attached, in: library).url == "https://example.com/attachment")
        #expect(try reminder(attached, in: library).urlSource == .attachment)
        #expect(
            try reminder(attached, in: library).attachments
                == [ReminderAttachment(kind: .url, type: "public.url", url: "https://example.com/attachment")])
        #expect(try reminder(both, in: library).url == "https://example.com/first")
        #expect(try reminder(both, in: library).urlSource == .attachment)
        #expect(try reminder(both, in: library).attachments.count == 2)
        #expect(try reminder(neither, in: library).url == nil)
        #expect(try reminder(neither, in: library).urlSource == nil)
    }

    @Test(arguments: [
        "UPDATE ZREMCDREMINDER SET ZTITLE = x'00ff' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZNOTES = x'00ff' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZIDENTIFIER = x'0011' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZDUEDATE = 'tomorrow' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZDUEDATE = 1e300 WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZDUEDATE = 0, ZTIMEZONE = 'Synthetic/Nowhere' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZCOMPLETIONDATE = x'01' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZPRIORITY = 'high' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZFLAGGED = 'yes' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZLIST = 'list' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZMARKEDFORDELETION = 'no' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDREMINDER SET ZICSURL = x'01' WHERE ZTITLE = 'Broken'",
        "UPDATE ZREMCDOBJECT SET ZNAME1 = x'01' WHERE ZNAME1 = 'broken'",
        "UPDATE ZREMCDOBJECT SET ZURL = x'01' WHERE ZURL IS NOT NULL",
        "UPDATE ZREMCDOBJECT SET ZMARKEDFORDELETION = 'no' WHERE ZNAME1 = 'broken'",
        "UPDATE ZREMCDBASELIST SET ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA = x'6f6f7073'",
        "UPDATE ZREMCDBASELIST SET ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA = '{\"memberships\":7}'",
        "UPDATE ZREMCDBASELIST SET ZSECTIONIDSORDERINGASDATA = x'6f6f7073'",
        "UPDATE ZREMCDBASESECTION SET ZIDENTIFIER = 'text'",
    ])
    func aRowThatWillNotDecodeFailsTheWholeAnswer(change: String) throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        for _ in 0..<3 { try store.reminder(list: list) }
        let broken = try store.reminder(list: list, title: "Broken")
        try store.tag(reminder: broken, name: "broken")
        try store.attachment(reminder: broken, ["ZURL": .text("https://example.com/broken")])
        try store.section(list: list)
        #expect(try library().reminders.count == 4)

        try store.execute(change)

        #expect(reason { _ = try library() } == .storeShape)
    }

    @Test func aTombstoneThatWillNotDecodeFailsNothing() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        try store.reminder(list: list)
        let dead = try store.reminder(list: nil, title: "Broken", deleted: true)
        try store.tag(reminder: dead, name: "broken")
        try store.execute(
            "UPDATE ZREMCDREMINDER SET ZTITLE = x'00', ZDUEDATE = 'never', ZIDENTIFIER = NULL WHERE ZTITLE = 'Broken'")
        try store.execute("UPDATE ZREMCDOBJECT SET ZNAME1 = x'01' WHERE ZNAME1 = 'broken'")

        #expect(try library().reminders.count == 1)
    }

    @Test(arguments: [
        ReminderStore.Trigger.date("not JSON"), .date(#"{"month":7,"day":1}"#),
        .row(entity: "REMCDAlarmDateTrigger", ["ZDATECOMPONENTSDATA": .null]),
        .row(entity: "REMCDAlarmTimeIntervalTrigger", ["ZTIMEINTERVAL": .text("soon")]),
        .row(entity: "REMCDAlarmLocationTrigger", ["ZLATITUDE": .text("north")]),
        .row(entity: "REMCDAlarmVehicleTrigger", ["ZEVENT": .real(1.5)]),
        .row(entity: "REMCDSharee", [:]), .missing,
    ])
    func anAlarmThatWillNotDecodeIsServedUnreadable(trigger: ReminderStore.Trigger) throws {
        let store = try store()
        let id = UUID()
        let reminder = try store.reminder(id: id, list: try store.list(account: try store.account()))
        try store.alarm(reminder: reminder, .interval(0))
        try store.alarm(reminder: reminder, trigger, original: "synthetic-original")
        try store.alarm(reminder: reminder, .interval(60))

        let read = try self.reminder(id)

        #expect(read.alarms.map(\.type) == [.interval, .unreadable, .interval])
        #expect(read.alarms[1] == ReminderAlarm(type: .unreadable, copy: true))
        #expect(read.unreadable == [.alarms])
    }

    @Test func anAlarmWhoseTriggerIsMarkedForDeletionIsUnreadable() throws {
        let store = try store()
        let id = UUID()
        let reminder = try store.reminder(id: id, list: try store.list(account: try store.account()))
        try store.alarm(reminder: reminder, .interval(0))
        try store.execute("UPDATE ZREMCDOBJECT SET ZMARKEDFORDELETION = 1 WHERE ZTIMEINTERVAL IS NOT NULL")

        #expect(try self.reminder(id).alarms.map(\.type) == [.unreadable])
    }

    @Test func otherPartsThatWillNotDecodeAreServedUnreadable() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let id = UUID()
        let reminder = try store.reminder(id: id, list: list, ["ZDUEDATEDELTAALERTSDATA": .json("[1, 2]")])
        try store.attachment(
            reminder: reminder, entity: "REMCDImageAttachment",
            ["ZFILENAME": .blob([1, 2]), "ZFILESIZE": .text("large"), "ZUTI": .text("public.png")])
        try store.attachment(
            reminder: reminder, ["ZURL": .text("https://example.com/kept"), "ZFILESIZE": .text("large")])
        try store.rule(
            reminder: reminder,
            [
                "ZDAYSOFTHEWEEK": .blob([0x62, 0x70, 0x6c, 0x69, 0x73, 0x74]), "ZDAYSOFTHEMONTH": .json("[1,15]"),
                "ZENDDATE": .text("never"), "ZFREQUENCY": .integer(2),
            ])
        let whole = UUID()
        try store.reminder(id: whole, list: list)

        let library = try library()
        let read = try self.reminder(id, in: library)

        #expect(read.unreadable == [.attachments, .earlyReminders, .repeat])
        #expect(read.earlyReminders.isEmpty)
        #expect(
            read.attachments
                == [
                    ReminderAttachment(kind: .unreadable),
                    ReminderAttachment(kind: .url, url: "https://example.com/kept"),
                ])
        #expect(read.url == "https://example.com/kept")
        #expect(read.repeat?.decoded == false)
        let rule = try #require(read.repeat?.rules.first)
        #expect(rule.frequency == 2)
        #expect(rule.daysOfTheWeek == nil)
        #expect(rule.daysOfTheMonth == [1, 15])
        #expect(rule.endDate == nil)
        #expect(try self.reminder(whole, in: library).unreadable.isEmpty)
    }

    @Test func twoReadsOfAnUnchangedStoreGiveTheSameEtagsAndRevision() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        for index in 0..<5 {
            let reminder = try store.reminder(list: list, title: "Reminder \(index)")
            try store.tag(reminder: reminder, name: "b")
            try store.tag(reminder: reminder, name: "a")
        }
        _ = try self.store(.older, name: "Data-local.sqlite")

        let first = try library()
        let second = try library()

        #expect(first.reminders.map(\.etag) == second.reminders.map(\.etag))
        #expect(first.lists.map(\.etag) == second.lists.map(\.etag))
        #expect(first.revision(timeZone: "Europe/London") == second.revision(timeZone: "Europe/London"))
        #expect(first == second)
        #expect(Set(first.reminders.map(\.etag)).count == 5)
    }

    @Test func rowOrderMovesNeitherEtagNorRevision() throws {
        var revisions: Set<String> = []
        var etags: Set<[String]> = []
        let account = UUID()
        let list = UUID()
        let ids = (0..<3).map { _ in UUID() }
        for order in [[0, 1, 2], [2, 0, 1]] {
            let folder = try temporary.folder("Order \(order)")
            let store = try ReminderStore(folder: folder, name: "Data-a.sqlite")
            let listKey = try store.list(id: list, account: try store.account(id: account))
            var keys: [Int: Int64] = [:]
            for index in order {
                keys[index] = try store.reminder(id: ids[index], list: listKey, ["Z_FOK_LIST": .integer(Int64(index))])
            }
            for index in order.reversed() {
                try store.tag(reminder: keys[index], name: "b")
                try store.tag(reminder: keys[index], name: "a")
            }
            let library = try RemindersReader.fixture(folder).library()
            revisions.insert(library.revision(timeZone: "UTC"))
            etags.insert(library.reminders.map(\.etag))
        }
        #expect(revisions.count == 1)
        #expect(etags.count == 1)
    }

    @Test func bookkeepingMovesNeitherEtagNorRevision() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let id = UUID()
        let reminder = try store.reminder(
            id: id, list: list, ["ZDUEDATE": .integer(Int64(Seconds.seconds(2026, 7, 1, 9)))])
        let other = try store.reminder(list: list)
        try store.alarm(reminder: reminder, .interval(0))
        let before = try library()
        let etag = try self.reminder(id, in: before).etag

        try store.set(
            "ZREMCDREMINDER", reminder,
            [
                "ZLASTBANNERPRESENTATIONDATE": .real(900_000_000), "Z_FOK_LIST": .integer(9999),
                "ZISURGENTSTATEENABLEDFORCURRENTUSER": .integer(1), "ZLASTMODIFIEDDATE": .real(900_000_000),
                "ZSTARTDATE": .integer(Int64(Seconds.seconds(2026, 7, 1, 9))),
                "ZDUEDATEDELTAALERTSDATA": .json(
                    #"{"dueDateDeltaAlerts":[{"dueDateDeltaUnit":1,"dueDateDeltaCount":-1}]}"#),
            ])
        try store.alarm(
            reminder: reminder, .date(#"{"year":2026,"month":7,"day":1,"hour":9,"minute":5}"#), original: "x")
        try store.attachment(
            reminder: reminder, entity: "REMCDImageAttachment", ["ZFILENAME": .text("synthetic.png")])
        try store.transaction(
            author: "com.apple.remindd.alarmEngine:123", at: 900_000_000,
            [(store.model.reminder, reminder), (store.model.reminder, other)])

        let after = try library()
        let read = try self.reminder(id, in: after)

        #expect(read.etag == etag)
        #expect(after.revision(timeZone: "UTC") == before.revision(timeZone: "UTC"))
        // The witness: the bookkeeping did reach the answer.
        #expect(read.alarms.count == 2 && read.attachments.count == 1 && read.urgent == true && read.position == 1)
        #expect(read.start != nil && read.earlyReminders.count == 1)
        #expect(read.changedAt != (try self.reminder(id, in: before).changedAt))
    }

    @Test(arguments: [
        "UPDATE ZREMCDREMINDER SET ZTITLE = 'Renamed' WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZNOTES = 'Noted' WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZCOMPLETED = 1 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZCOMPLETIONDATE = 800000000 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZDUEDATE = ZDUEDATE + 60 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZALLDAY = 1 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZTIMEZONE = 'Asia/Tokyo' WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZPRIORITY = 1 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZFLAGGED = 1 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZICSURL = 'https://example.com/new' WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZLIST = 2 WHERE Z_PK = 1",
        "UPDATE ZREMCDREMINDER SET ZPARENTREMINDER = 2 WHERE Z_PK = 1",
        "UPDATE ZREMCDBASELIST SET ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA = NULL",
        "UPDATE ZREMCDOBJECT SET ZNAME1 = 'retagged' WHERE ZNAME1 = 'tagged'",
        "UPDATE ZREMCDOBJECT SET ZMARKEDFORDELETION = 1 WHERE ZNAME1 = 'tagged'",
        "UPDATE ZREMCDOBJECT SET ZURL = 'https://example.com/linked', ZREMINDER2 = 1 WHERE ZURL IS NOT NULL",
    ])
    func everyFieldAWriteCouldSetMovesTheEtagAndTheRevision(change: String) throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account)
        try store.list(account: account)
        let section = UUID()
        try store.section(id: section, list: list)
        let id = UUID()
        let reminder = try store.reminder(
            id: id, list: list,
            ["ZDUEDATE": .integer(Int64(Seconds.seconds(2026, 7, 1, 9))), "ZTIMEZONE": .text("Europe/London")])
        let other = UUID()
        try store.attachment(
            reminder: try store.reminder(id: other, list: list), ["ZURL": .text("https://example.com/other")])
        try store.tag(reminder: reminder, name: "tagged")
        try store.memberships(list: list, [(id, section)])
        let before = try library()

        try store.execute(change)

        let after = try library()
        #expect(try self.reminder(id, in: after).etag != (try self.reminder(id, in: before).etag))
        #expect(after.revision(timeZone: "UTC") != before.revision(timeZone: "UTC"))
    }

    @Test(arguments: [
        "UPDATE ZREMCDOBJECT SET ZFREQUENCY = 1 WHERE ZFREQUENCY IS NOT NULL",
        "UPDATE ZREMCDOBJECT SET ZDAYSOFTHEWEEK = x'0102' WHERE ZFREQUENCY IS NOT NULL",
        "UPDATE ZREMCDOBJECT SET ZMARKEDFORDELETION = 1 WHERE ZFREQUENCY IS NOT NULL",
        "UPDATE ZREMCDBASELIST SET ZNAME = 'Renamed' WHERE Z_PK = 1",
        "UPDATE ZREMCDBASELIST SET ZSHARINGSTATUS = 1 WHERE Z_PK = 1",
        "UPDATE ZREMCDBASELIST SET ZCKSERVERSHAREDATA = x'01' WHERE Z_PK = 1",
        "UPDATE ZREMCDBASELIST SET ZCOLOR = NULL WHERE Z_PK = 1",
        "UPDATE ZREMCDBASELIST SET ZPARENTLIST = NULL WHERE Z_PK = 1",
        "UPDATE ZREMCDBASESECTION SET ZDISPLAYNAME = 'Renamed'",
        "UPDATE ZREMCDBASESECTION SET ZMARKEDFORDELETION = 1",
        "UPDATE ZREMCDOBJECT SET ZNAME = 'Renamed' WHERE ZNAME = 'Synthetic Account'",
        "UPDATE ZREMCDOBJECT SET ZINACTIVE = 1 WHERE ZNAME = 'Synthetic Account'",
        "UPDATE ZREMCDREMINDER SET ZMARKEDFORDELETION = 1 WHERE Z_PK = 2",
        "INSERT INTO ZREMCDBASELIST (Z_ENT, ZIDENTIFIER, ZACCOUNT) VALUES (3, x'000102030405060708090a0b0c0d0e0f', 1)",
    ])
    func whatAPluginCarriesBeyondTheEtagMovesTheRevisionOnly(change: String) throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account, color: try ReminderStore.color(red: 1, green: 0, blue: 0))
        let group = try store.list(account: account, group: true)
        try store.set("ZREMCDBASELIST", list, ["ZPARENTLIST": .integer(group)])
        try store.section(list: list)
        let id = UUID()
        try store.rule(reminder: try store.reminder(id: id, list: list))
        try store.reminder(list: list)
        let before = try library()

        try store.execute(change)

        let after = try library()
        #expect(try self.reminder(id, in: after).etag == (try self.reminder(id, in: before).etag))
        #expect(after.revision(timeZone: "UTC") != before.revision(timeZone: "UTC"))
    }

    @Test func aListsEtagCoversItsNameAndTheTimeZoneMovesTheRevision() throws {
        let store = try store()
        let list = try store.list(name: "Before", account: try store.account())
        let before = try library()
        try store.set("ZREMCDBASELIST", list, ["ZSHARINGSTATUS": .integer(1)])
        #expect(try library().lists[0].etag == before.lists[0].etag)
        try store.set("ZREMCDBASELIST", list, ["ZNAME": .text("After")])
        #expect(try library().lists[0].etag != before.lists[0].etag)
        #expect(before.revision(timeZone: "Europe/London") != before.revision(timeZone: "America/New_York"))
    }

    @Test func changedAtIsTheLaterOfLastModifiedAndTheNewestTransactionThatIsNotBookkeeping() throws {
        let store = try store()
        let list = try store.list(account: try store.account())
        let entity = store.model.reminder
        let ids = (0..<4).map { _ in UUID() }
        let keys = try ids.map { try store.reminder(id: $0, list: list) }
        let base = ReminderStore.modified
        try store.transaction(author: "com.apple.reminders:42", at: base - 50, keys.map { (entity, $0) }, type: 0)
        // A change from another device reaches this Mac after the time it was made.
        try store.transaction(author: "com.apple.remindd.ICCloudContext.internal", at: base + 100, [(entity, keys[0])])
        for (offset, author) in [
            "com.apple.remindd.notificationConsumer.lastBannerPresentationDate",
            "com.apple.remindd.todayEngine.notification.lastBannerPresentationDate",
            "com.apple.remindd.RDDisplayDateUpdater", "com.apple.remindd.alarmEngine:731",
            "com.apple.remindd.RDHashtagLabelUpdater.author",
        ].enumerated() {
            try store.transaction(
                author: author, at: base + 200 + Double(offset), [(entity, keys[0]), (entity, keys[1])])
        }
        try store.transaction(author: "com.example.unknown:7", at: base + 300, [(entity, keys[2])])
        try store.transaction(author: nil, at: base + 400, [(entity, keys[3])])
        // A change of another entity with the same key is not this reminder's.
        try store.transaction(author: "com.apple.reminders:42", at: base + 900, [(store.model.list, keys[1])])

        let library = try library()
        let changed = try ids.map { try reminder($0, in: library).changedAt }

        #expect(
            changed == [base + 100, base, base + 300, base + 400].map(ReminderDecoding.instant))
    }

    @Test func changedAtDoesNotFallWhenLastModifiedDoes() throws {
        let store = try store()
        let id = UUID()
        let key = try store.reminder(id: id, list: try store.list(account: try store.account()))
        let entity = store.model.reminder
        try store.transaction(author: "com.apple.reminders:42", at: ReminderStore.modified, [(entity, key)], type: 0)
        let before = try #require(try reminder(id).changedAt)

        // An older edit made on another device replaces the edit time, and its transaction is new.
        try store.set("ZREMCDREMINDER", key, ["ZLASTMODIFIEDDATE": .real(ReminderStore.modified - 86_400)])
        try store.transaction(
            author: "com.apple.remindd.ICCloudContext", at: ReminderStore.modified + 30, [(entity, key)])

        let after = try #require(try reminder(id).changedAt)
        #expect(after > before)
        #expect(after == ReminderDecoding.instant(ReminderStore.modified + 30))
    }

    @Test func aStoreWhoseHistoryIsTrimmedOrEmptyServesLastModifiedAndNeverLessThanItServed() throws {
        let store = try store()
        let id = UUID()
        let key = try store.reminder(id: id, list: try store.list(account: try store.account()))
        let entity = store.model.reminder
        let modified = ReminderDecoding.instant(ReminderStore.modified)
        #expect(try reminder(id).changedAt == modified)

        try store.transaction(
            author: "com.apple.reminders:42", at: ReminderStore.modified - 10, [(entity, key)], type: 0)
        try store.transaction(
            author: "com.apple.remindd.ICCloudContext", at: ReminderStore.modified + 60, [(entity, key)])
        let reader = RemindersReader.fixture(stores)
        let served = try #require(try reader.library().reminders.first?.changedAt)
        #expect(served == ReminderDecoding.instant(ReminderStore.modified + 60))

        // The history no longer reaches back to the store's first transaction.
        try store.execute("DELETE FROM ATRANSACTION WHERE Z_PK = 1")
        #expect(try reminder(id).changedAt == modified)
        #expect(try reader.library().reminders.first?.changedAt == served)
        #expect(try reader.library().reminders.first?.etag == (try reminder(id).etag))
    }

    @Test func aTransactionArrivingInOneStoreWhileAnotherIsReadIsReadAgain() throws {
        let first = try store(name: "Data-a.sqlite")
        let list = try first.list(account: try first.account())
        try first.reminder(list: list)
        let second = try store(name: "Data-b.sqlite")
        try second.reminder(list: try second.list(account: try second.account()))

        let late = UUID()
        let box = StoreBox()
        box.store = first
        var reader = RemindersReader.fixture(stores)
        reader.afterStoreRead = { file in
            box.calls += 1
            guard file.lastPathComponent == "Data-b.sqlite", box.calls == 2, let store = box.store else { return }
            guard let key = try? store.reminder(id: late, list: list) else { return }
            _ = try? store.transaction(author: "com.apple.reminders:42", at: 900_000_000, [(store.model.reminder, key)])
        }

        let library = try reader.library()

        #expect(box.calls == 4)
        #expect(library.reminders.count == 3)
        #expect(library.reminders.contains { $0.id == late.uuidString })
    }

    @Test func storesThatKeepChangingAreStoreBusy() throws {
        let first = try store(name: "Data-a.sqlite")
        let key = try first.reminder(list: try first.list(account: try first.account()))
        let box = StoreBox()
        box.store = first
        var reader = RemindersReader.fixture(stores)
        reader.afterStoreRead = { _ in
            box.calls += 1
            guard let store = box.store else { return }
            _ = try? store.transaction(author: "com.apple.reminders:42", at: 900_000_000, [(store.model.reminder, key)])
        }

        #expect(reason { _ = try reader.library() } == .storeBusy)
        #expect(box.calls == RemindersReader.libraryReadAttempts)
    }

    @Test func aReminderIdentifierRepeatedAcrossStoresIsStoreShape() throws {
        let id = UUID()
        for _ in 0..<2 {
            let store = try store()
            try store.reminder(id: id, list: try store.list(account: try store.account()))
        }
        #expect(reason { _ = try library() } == .storeShape)
    }

    @Test func theListsAndRemindersOfAnInactiveAccountAreServed() throws {
        let store = try store()
        let accountID = UUID()
        let id = UUID()
        try store.reminder(
            id: id, list: try store.list(account: try store.account(id: accountID, type: 1, inactive: true)))
        try store.account()

        let library = try library()

        #expect(try reminder(id, in: library).account == accountID.uuidString)
        #expect(library.accounts.first { $0.id == accountID.uuidString }?.active == false)
    }

    @Test func noAccountOrNoStoreIsUnavailableNotEmpty() throws {
        #expect(reason { _ = try library() } == .storeMissing)
        let store = try store()
        try store.account(deleted: true)
        #expect(reason { _ = try library() } == .noAccount)
    }

    @Test func theReaderNeverWritesTheStore() throws {
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite", wal: false)
        let reminder = try store.reminder(list: try store.list(account: try store.account()))
        try store.tag(reminder: reminder, name: "synthetic")
        try store.transaction(author: "com.apple.reminders:42", at: 900_000_000, [(store.model.reminder, reminder)])
        store.close()
        let before = try Data(contentsOf: store.url)

        let reader = RemindersReader.fixture(stores)
        #expect(try reader.library().reminders.count == 1)
        _ = try reader.reminder(UUID().uuidString)

        #expect(try Data(contentsOf: store.url) == before)
    }

    @Test func aReminderIsFoundInAnyState() throws {
        let store = try store()
        let account = try store.account()
        let listID = UUID()
        let list = try store.list(id: listID, account: account)
        let deadListID = UUID()
        let deadList = try store.list(id: deadListID, account: account, deleted: true)
        let live = UUID()
        let parent = try store.reminder(id: live, list: list)
        let subtasks = [UUID(), UUID()]
        for id in subtasks { try store.reminder(id: id, list: list, parent: parent) }
        try store.reminder(list: list, parent: parent, deleted: true)
        let alone = UUID()
        try store.reminder(id: alone, list: nil, deleted: true)
        let withList = UUID()
        try store.reminder(id: withList, list: deadList, deleted: true)
        let unlisted = UUID()
        try store.reminder(id: unlisted, list: deadList)
        let purged = UUID()
        try store.transaction(
            author: "RDStoreControllerBatchDeleteExpiredRemindersActivityAuthor", at: 900_000_000,
            [(store.model.reminder, 4242)], type: 2, tombstone: ReminderStore.bytes(purged))
        let otherEntity = UUID()
        try store.transaction(
            author: "com.apple.reminders:42", at: 900_000_000, [(store.model.list, 4242)], type: 2,
            tombstone: ReminderStore.bytes(otherEntity))
        _ = try self.store(.older, name: "Data-local.sqlite")

        let reader = RemindersReader.fixture(stores)

        guard case .live(let found) = try reader.reminder(live.uuidString.lowercased()) else {
            Issue.record("the live reminder was not found")
            return
        }
        #expect(found == (try reminder(live)))
        #expect(try reader.reminder(alone.uuidString) == .deleted(list: nil))
        #expect(try reader.reminder(withList.uuidString) == .deleted(list: deadListID.uuidString))
        #expect(try reader.reminder(unlisted.uuidString) == .unlisted)
        #expect(try reader.reminder(purged.uuidString) == .purged)
        #expect(try reader.reminder(otherEntity.uuidString) == .absent)
        #expect(try reader.reminder(UUID().uuidString) == .absent)
        #expect(try reader.reminder("not an identifier") == .absent)

        #expect(try reader.list(listID.uuidString.lowercased())?.list.id == listID.uuidString)
        #expect(try reader.list(deadListID.uuidString) == nil)
        #expect(Set(try reader.subtasks(of: live.uuidString)) == Set(subtasks.map(\.uuidString)))
        #expect(try reader.subtasks(of: subtasks[0].uuidString).isEmpty)
    }

    @Test func aReminderOrAListReadAloneIsAsTheWholeLibraryServesIt() throws {
        let store = try store()
        let account = try store.account()
        let list = try store.list(account: account)
        let other = try store.list(account: account)
        let later = UUID()
        let week = UUID()
        try store.section(id: later, list: list, name: "Later")
        try store.section(id: week, list: list, name: "This week")
        try store.sectionOrder(list: list, [week, later])
        var ids: [UUID] = []
        var keys: [Int64] = []
        for index in 0..<5 {
            let id = UUID()
            let key = try store.reminder(
                id: id, list: index == 4 ? other : list, title: "Reminder \(index)",
                ["Z_FOK_LIST": .integer(Int64(5 - index) * 100)])
            try store.tag(reminder: key, name: "tag\(index)")
            try store.alarm(reminder: key, .interval(Double(-60 * index)))
            try store.attachment(reminder: key, ["ZURL": .text("https://example.com/\(index)")])
            try store.transaction(
                author: "com.apple.reminders:42", at: 800_000_000 + Double(index), [(store.model.reminder, key)])
            ids.append(id)
            keys.append(key)
        }
        try store.rule(reminder: keys[2])
        try store.reminder(list: list, title: "Deleted", deleted: true, ["Z_FOK_LIST": .integer(1)])
        let child = UUID()
        try store.reminder(id: child, list: list, title: "Subtask", parent: keys[1])
        try store.memberships(list: list, [(ids[1], later), (ids[3], week)])

        let library = try library()
        let reader = RemindersReader.fixture(stores)
        #expect(library.reminders.count == 6)
        for reminder in library.reminders {
            #expect(try reader.reminder(reminder.id) == .live(reminder))
        }
        for list in library.lists {
            #expect(try reader.list(list.list.id) == list)
        }
        #expect(try reader.subtasks(of: ids[1].uuidString) == [child.uuidString])
        let inList = library.reminders.filter { $0.list == library.reminders.first { $0.id == child.uuidString }?.list }
        #expect(try reader.reminders(inList: inList[0].list) == inList.map(\.id).sorted())
        #expect(try reader.reminderCount(inList: inList[0].list) == inList.count)
    }

    @Test func aReminderDeletedAndMadeAgainIsLive() throws {
        let store = try store()
        let id = UUID()
        try store.transaction(
            author: "com.apple.remindd.ICCloudContext", at: 800_000_000, [(store.model.reminder, 77)], type: 2,
            tombstone: ReminderStore.bytes(id))
        try store.reminder(id: id, list: try store.list(account: try store.account()))

        guard case .live = try RemindersReader.fixture(stores).reminder(id.uuidString) else {
            Issue.record("the reminder was not live")
            return
        }
    }
}
