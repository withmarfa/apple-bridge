import Foundation
import Testing

@testable import AppleBridge

// What the write door reads of a store beyond the library: a deleted list, the history's newest transaction and
// who changed a row since.
@Suite struct WriteStoreTests {
    let temporary: TemporaryFolder
    let stores: URL
    let store: ReminderStore
    let name: String
    let listID = UUID()
    let reminderID = UUID()
    let list: Int64
    let reminder: Int64

    init() throws {
        temporary = try TemporaryFolder()
        stores = try temporary.folder("Stores")
        name = "Data-\(UUID().uuidString).sqlite"
        store = try ReminderStore(folder: stores, name: name)
        list = try store.list(id: listID, account: try store.account())
        reminder = try store.reminder(id: reminderID, list: list)
        try store.transaction(
            author: "com.apple.reminders:42", at: 800_000_000, [(store.model.reminder, reminder)], type: 0)
    }

    private var reader: RemindersReader { .fixture(stores) }

    private func mark() throws -> HistoryMark { try reader.historyMark() }

    @Test func theMarkIsEachStoresNewestTransaction() throws {
        #expect(try mark().transactions == [name: 1])
        try store.transaction(author: RemindersReader.ownAuthor, at: 800_000_100, [(store.model.reminder, reminder)])
        #expect(try mark().transactions == [name: 2])
    }

    @Test func onlyAnotherAuthorAfterTheMarkCounts() throws {
        let before = try mark()
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: before) == false)
        try store.transaction(author: RemindersReader.ownAuthor, at: 800_000_100, [(store.model.reminder, reminder)])
        try store.transaction(
            author: "com.apple.remindd.notificationConsumer.lastBannerPresentationDate", at: 800_000_200,
            [(store.model.reminder, reminder)])
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: before) == false)
        try store.transaction(
            author: "com.apple.remindd.ICCloudContext.internal", at: 800_000_300, [(store.model.reminder, reminder)])
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: before) == true)
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: try mark()) == false)
    }

    @Test func anUnknownAuthorCounts() throws {
        let before = try mark()
        try store.transaction(author: nil, at: 800_000_100, [(store.model.reminder, reminder)])
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: before) == true)
    }

    @Test func aTagRowOfTheReminderCountsAsTheReminder() throws {
        let before = try mark()
        let tag = try store.tag(reminder: reminder, name: "errand")
        try store.transaction(
            author: "com.apple.reminders:42", at: 800_000_100,
            [(store.model.numbers["REMCDHashtag", default: 0], tag)], type: 0)
        #expect(try reader.othersChanged(.reminder(reminderID.uuidString), since: before) == true)
    }

    @Test func aListWriteAsksTheListsRow() throws {
        let before = try mark()
        try store.transaction(author: "com.apple.reminders:42", at: 800_000_100, [(store.model.reminder, reminder)])
        #expect(try reader.othersChanged(.list(listID.uuidString), since: before) == false)
        try store.transaction(author: "com.apple.reminders:42", at: 800_000_200, [(store.model.list, list)])
        #expect(try reader.othersChanged(.list(listID.uuidString), since: before) == true)
    }

    @Test func aStoreTheMarkDoesNotNameCannotSay() throws {
        #expect(
            try reader.othersChanged(.reminder(reminderID.uuidString), since: HistoryMark(transactions: [:])) == nil)
        #expect(try reader.othersChanged(.reminder(UUID().uuidString), since: try mark()) == nil)
    }

    @Test func aListIsDeletedWhenItsRowIsMarkedOrAHistoryRecordNamesIt() throws {
        #expect(try reader.listIsDeleted(listID.uuidString) == false)
        let gone = UUID()
        #expect(try reader.listIsDeleted(gone.uuidString) == false)
        try store.list(id: UUID(), account: try store.account(), deleted: true)
        let marked = UUID()
        try store.list(id: marked, account: try store.account(), deleted: true)
        #expect(try reader.listIsDeleted(marked.uuidString) == true)
        try store.transaction(
            author: "com.apple.reminders:42", at: 800_000_100, [(store.model.list, 999)], type: 2,
            tombstone: ReminderStore.bytes(gone))
        #expect(try reader.listIsDeleted(gone.uuidString) == true)
    }
}
