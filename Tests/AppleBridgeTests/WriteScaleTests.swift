import Foundation
import Synchronization
import Testing

@testable import AppleBridge

final class RowCount: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }
    func add(_ rows: Int) { count.withLock { $0 += rows } }
    func reset() { count.withLock { $0 = 0 } }
}

// A write reads only what it needs, so its cost doesn't grow with the library.
@Suite struct WriteScaleTests {
    // A synthetic store of `count` reminders in one list, and writers that change its rows as Reminders would.
    final class Library: BasicWriting, RichWriting, @unchecked Sendable {
        let temporary: TemporaryFolder
        let stores: URL
        let store: ReminderStore
        let listID = UUID().uuidString
        private(set) var ids: [String] = []
        private var keys: [String: Int64] = [:]
        private let lock = NSLock()
        let rows = RowCount()
        var afterBasicSave: () -> Void = {}

        init(count: Int) throws {
            temporary = try TemporaryFolder()
            stores = try temporary.folder("Stores")
            store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
            let account = try store.account()
            let list = try store.list(id: try #require(UUID(uuidString: listID)), account: account)
            try store.execute("BEGIN")
            for index in 0..<count {
                let id = UUID()
                let key = try store.reminder(id: id, list: list, title: "Reminder \(index)")
                try store.tag(reminder: key, name: "tag\(index % 50)")
                try store.alarm(reminder: key, .interval(0))
                try store.transaction(author: "com.apple.reminders:42", at: 800_000_000, [(store.model.reminder, key)])
                ids.append(id.uuidString)
                keys[id.uuidString] = key
            }
            try store.execute("COMMIT")
        }

        func reader() -> RemindersReader {
            var reader = RemindersReader.fixture(stores)
            let rows = self.rows
            reader.countRows = { rows.add($0) }
            return reader
        }

        private func update(_ id: String, _ values: [String: ReminderStore.Value]) throws(WriterRefusal) {
            guard let key = lock.withLock({ keys[id] }) else { throw .notFound }
            do {
                try lock.withLock { try store.set("ZREMCDREMINDER", key, values) }
            } catch {
                throw .failed("\(error)")
            }
        }

        var canCheckSharing: Bool { true }
        func defaultList() -> String? { listID }

        func createReminder(in list: String, _ fields: BasicChange, beforeSave: (String) throws -> Void)
            throws(WriterRefusal) -> String
        {
            throw .unsupported("create")
        }

        func changeReminder(_ id: String, expectedList: String, _ change: BasicChange) throws(WriterRefusal) {
            if let title = change.title { try update(id, ["ZTITLE": .text(title)]) }
            if let priority = change.priority { try update(id, ["ZPRIORITY": .integer(Int64(priority))]) }
            afterBasicSave()
        }

        func deleteReminder(_ id: String, expectedList: String) throws(WriterRefusal) {
            try update(id, ["ZMARKEDFORDELETION": .integer(1)])
        }

        func createList(named name: String, account: String?, beforeSave: (String) throws -> Void)
            throws(WriterRefusal) -> String
        {
            throw .unsupported("create list")
        }

        func renameList(_ id: String, to name: String) throws(WriterRefusal) { throw .unsupported("rename") }
        func deleteList(_ id: String) throws(WriterRefusal) { throw .unsupported("delete list") }

        func missing(_ action: PrivateAction) -> [String] { [] }

        func change(_ id: String, expectedList: String, sectionOrder: [String], _ change: RichChange)
            throws(WriterRefusal)
        {
            if let flagged = change.flagged { try update(id, ["ZFLAGGED": .integer(flagged ? 1 : 0)]) }
            do {
                try lock.withLock { for tag in change.addTags { try store.tag(reminder: keys[id], name: tag) } }
            } catch {
                throw .failed("\(error)")
            }
        }

        func restore(_ id: String, into list: String) throws(WriterRefusal) { throw .unsupported("restore") }

        func engine() -> (WriteEngine, WriteGate) {
            let gate = WriteGate(missing: { _ in [] })
            var engine = WriteEngine(
                store: reader(), basic: self, rich: self, gate: gate, limit: FakeLimit(), journal: FakeJournal(),
                messages: AvailabilityMessages(programName: "Test Bridge"), approval: WriteApproval { true })
            engine.access = { .fullAccess }
            return (engine, gate)
        }

        func current(_ id: String) throws -> LibraryReminder {
            guard case .live(let reminder) = try RemindersReader.fixture(stores).reminder(id) else {
                throw FixtureError("the reminder isn't live")
            }
            return reminder
        }
    }

    // The rows one change of a title and the flag reads from the store.
    private func rowsForOneChange(in library: Library) throws -> Int {
        let (engine, _) = library.engine()
        let id = library.ids[library.ids.count / 2]
        let before = try library.current(id)
        library.rows.reset()
        var fields = ReminderFields()
        fields.title = "Changed"
        fields.flagged = true
        let answer = engine.perform(
            .changeReminder(
                request: "scale", id: id, etag: before.etag, fields: fields, addTags: [], removeTags: [],
                occurrence: nil))
        #expect(answer.status == 200)
        #expect(answer.notApplied.isEmpty)
        #expect(answer.reminder?["title"]?.string == "Changed")
        return library.rows.value
    }

    @Test func aChangeReadsTheSameWhateverTheLibrarysSize() throws {
        let small = try rowsForOneChange(in: try Library(count: 20))
        let large = try rowsForOneChange(in: try Library(count: 5_000))
        #expect(large == small, "\(small) rows with 20 reminders, \(large) with 5,000")
        #expect(large < 2_000, "\(large) rows")
    }

    @Test func aBurstOfWritesIsServedOneAtATimeInsideTheDeadline() async throws {
        let library = try Library(count: 5_000)
        let (engine, gate) = library.engine()
        let door = WriteDoor(engine: engine, gate: gate)
        let targets = Array(library.ids.prefix(20))
        var etags: [String: String] = [:]
        for id in targets { etags[id] = try library.current(id).etag }
        let answers = await withTaskGroup(of: Int.self) { group in
            for (index, id) in targets.enumerated() {
                let body = Answer.encode(
                    JSONValue.object([
                        "request": .string("burst-\(index)"), "etag": .string(etags[id] ?? ""),
                        "set": ["title": .string("Burst \(index)"), "priority": 5],
                    ]))
                group.addTask { await door.answer(.changeReminder(id), body: body).status }
            }
            return await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(answers == Array(repeating: 200, count: targets.count))
    }
}
