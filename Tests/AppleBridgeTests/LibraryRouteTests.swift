import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct LibraryRouteTests {
    static let now = Date(timeIntervalSince1970: TimeInterval(BridgeCoreTests.now))

    let temporary: TemporaryFolder
    let home: BridgeHome
    let stores: URL
    let store: ReminderStore
    let key: BridgeKey
    let notesKey: BridgeKey
    let listID = UUID()
    let list: Int64
    let reminders: [Int64]

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        stores = try temporary.folder("Stores")
        store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        list = try store.list(id: listID, account: try store.account())
        var keys: [Int64] = []
        for index in 0..<5 {
            keys.append(
                try store.reminder(list: list, title: "Reminder \(index)", ["ZNOTES": .text("Synthetic notes")]))
        }
        reminders = keys
        try store.transaction(author: "com.apple.reminders:42", at: 800_000_000, keys.map { (39, $0) }, type: 0)
        let approvals = Approvals(home: home)
        key = try approvals.approve(.appleReminders)
        notesKey = try approvals.approve(.appleNotes)
    }

    private func core(
        clock: @escaping @Sendable () -> Date = { now }, defaultList: @escaping @Sendable () -> String? = { nil },
        timeZone: @escaping @Sendable () -> String = { "Europe/London" },
        limits: LibraryService.Limits = LibraryService.Limits(), stores: URL? = nil
    ) -> BridgeCore {
        BridgeCoreTests.makeCore(
            home: home, stores: stores ?? self.stores, clock: clock, defaultList: defaultList, timeZone: timeZone,
            limits: limits)
    }

    // A signed request, with the answer's own signature checked.
    private func get(
        _ target: String, _ core: BridgeCore, plugin: BridgePlugin = .appleReminders, method: String = "GET"
    ) async -> BridgeAnswer {
        let key = plugin == .appleReminders ? key : notesKey
        let signed = Signed(
            plugin: plugin.rawValue, key: key, method: method, target: target,
            timestamp: Int64(core.now().timeIntervalSince1970))
        let answer = await core.answer(
            method: method, target: target, authorization: [signed.authorization], body: Data())
        #expect(
            BridgeSignature.isValidResponse(
                header: answer.signature, nonce: signed.nonce, status: answer.status, body: answer.body, key: key),
            "\(target) answered \(answer.status) without a valid signature")
        return answer
    }

    private func page(_ target: String, _ core: BridgeCore) async throws -> LibraryPage {
        let answer = await get(target, core)
        try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        return try JSONDecoder().decode(LibraryPage.self, from: answer.body)
    }

    private func revision(_ core: BridgeCore) async throws -> String {
        let answer = await get("/v1/reminders/revision", core)
        try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        return try JSONDecoder().decode(LibraryRevision.self, from: answer.body).revision
    }

    private func reply(_ answer: BridgeAnswer) -> ErrorReply? {
        try? JSONDecoder().decode(ErrorReply.self, from: answer.body)
    }

    @Test func theLibraryIsServedInTheProtocolsShape() async throws {
        let listID = listID.uuidString
        let core = core(defaultList: { listID })
        let answer = await get("/v1/reminders/library", core)
        #expect(answer.status == 200)
        let page = try JSONDecoder().decode(LibraryPage.self, from: answer.body)

        #expect(page.reminders.count == 5)
        #expect(page.reminders.map(\.id) == page.reminders.map(\.id).sorted())
        #expect(page.lists.map(\.list.id) == [listID])
        #expect(page.accounts.count == 1)
        #expect(page.defaultList == listID)
        #expect(page.timeZone == "Europe/London")
        #expect(page.next == nil)
        #expect(page.revision == (try RemindersReader.fixture(stores).library().revision(timeZone: "Europe/London")))
        // The page is assembled from encoded parts, and reads as one value encoded with sorted keys.
        #expect(answer.body == Answer.encode(page))
        let json = String(decoding: answer.body, as: UTF8.self)
        #expect(json.contains(#""next":null"#))
    }

    @Test func theDefaultListIsNullWithoutAccessOrWhenItNamesNoListServed() async throws {
        #expect(try await page("/v1/reminders/library", core(defaultList: { nil })).defaultList == nil)
        let unknown = UUID().uuidString
        let answer = await get("/v1/reminders/library", core(defaultList: { unknown }))
        #expect(String(decoding: answer.body, as: UTF8.self).contains(#""defaultList":null"#))
    }

    @Test func aLibraryLargerThanOnePageIsServedInPagesOfOneSnapshot() async throws {
        var limits = LibraryService.Limits()
        limits.pageBytes = 1500
        let core = core(limits: limits)
        let first = try await page("/v1/reminders/library", core)
        #expect(first.reminders.count < 5)

        // A change made between two pages is not in the snapshot.
        let late = try store.reminder(list: list, title: "Late")
        try store.transaction(author: "com.apple.reminders:42", at: 900_000_000, [(39, late)], type: 0)

        var pages = [first]
        while let next = pages[pages.count - 1].next {
            #expect(pages.count < 10)
            pages.append(try await page("/v1/reminders/library?page=\(next)", core))
        }

        #expect(pages.count >= 3)
        let ids = pages.flatMap(\.reminders).map(\.id)
        #expect(ids.count == 5 && Set(ids).count == 5 && ids == ids.sorted())
        #expect(pages.allSatisfy { !$0.reminders.isEmpty })
        #expect(Set(pages.map(\.revision)).count == 1)
        #expect(pages.allSatisfy { $0.lists == first.lists && $0.accounts == first.accounts })
        #expect(pages.allSatisfy { $0.timeZone == first.timeZone && $0.defaultList == first.defaultList })

        // A page can be asked again, and a new read holds the change.
        let again = try await page("/v1/reminders/library?page=\(try #require(first.next))", core)
        #expect(again == pages[1])
        var fresh = [try await page("/v1/reminders/library", core)]
        while let next = fresh[fresh.count - 1].next {
            fresh.append(try await page("/v1/reminders/library?page=\(next)", core))
        }
        #expect(fresh.flatMap(\.reminders).count == 6)
        #expect(fresh[0].revision != first.revision)
    }

    @Test func aReminderLargerThanAPageIsServedOnItsOwn() async throws {
        var limits = LibraryService.Limits()
        limits.pageBytes = 10
        let core = core(limits: limits)
        var pages = [try await page("/v1/reminders/library", core)]
        while let next = pages[pages.count - 1].next {
            pages.append(try await page("/v1/reminders/library?page=\(next)", core))
        }
        #expect(pages.map(\.reminders.count) == [1, 1, 1, 1, 1])
    }

    @Test func anEmptyLibraryIsOnePageWithNoReminders() async throws {
        let empty = try temporary.folder("Empty")
        let store = try ReminderStore(folder: empty, name: "Data-a.sqlite")
        try store.list(account: try store.account())

        let page = try await page("/v1/reminders/library", core(stores: empty))

        #expect(page.reminders.isEmpty && page.next == nil && page.lists.count == 1)
    }

    @Test func aPageAskedAfterExpiryIsSnapshotExpired() async throws {
        var limits = LibraryService.Limits()
        limits.pageBytes = 1500
        let clock = Mutex(Self.now)
        let core = core(clock: { clock.withLock { $0 } }, limits: limits)
        let next = try #require(try await page("/v1/reminders/library", core).next)

        clock.withLock { $0 = Self.now.addingTimeInterval(119) }
        #expect(await get("/v1/reminders/library?page=\(next)", core).status == 200)

        clock.withLock { $0 = Self.now.addingTimeInterval(121) }
        let expired = await get("/v1/reminders/library?page=\(next)", core)
        #expect(expired.status == 409)
        #expect(reply(expired)?.error == "snapshot_expired")

        // The client starts again, and the new snapshot serves pages.
        let again = try #require(try await page("/v1/reminders/library", core).next)
        #expect(await get("/v1/reminders/library?page=\(again)", core).status == 200)
    }

    @Test func aPageOfNoSnapshotTheBridgeHoldsIsSnapshotExpired() async throws {
        var limits = LibraryService.Limits()
        limits.pageBytes = 1500
        let core = core(limits: limits)
        let old = try #require(try await page("/v1/reminders/library", core).next)
        let new = try #require(try await page("/v1/reminders/library", core).next)
        #expect(old != new)
        let snapshot = new.prefix { $0 != "." }

        for token in [
            old, "\(snapshot).99", "\(snapshot).-1", "\(snapshot).01", "\(snapshot)", "\(snapshot).1.1", "", "1",
            "\(String(repeating: "0", count: 32)).1",
        ] {
            let answer = await get("/v1/reminders/library?page=\(token)", core)
            #expect(answer.status == 409, "\(token)")
            #expect(reply(answer)?.error == "snapshot_expired")
        }
        #expect(await get("/v1/reminders/library?page=\(new)", core).status == 200)
        #expect(await get("/v1/reminders/library?other=1&page=\(new)", core).status == 200)
    }

    @Test func theRevisionRouteAnswersTheLibrarysRevision() async throws {
        let core = core()
        let first = try await revision(core)
        #expect(first == (try await page("/v1/reminders/library", core).revision))
        #expect(try await revision(core) == first)
        #expect(
            String(decoding: await get("/v1/reminders/revision", core).body, as: UTF8.self)
                == #"{"revision":"\#(first)"}"#)
    }

    // The witness that an unchanged store is not read: a change no transaction records is not seen,
    // while a full read of the same store fails.
    @Test func aStoreWithNoNewTransactionIsNotReadAgainForTheRevision() async throws {
        for readsLibraryFirst in [false, true] {
            let folder = try temporary.folder("Cached \(readsLibraryFirst)")
            let store = try ReminderStore(folder: folder, name: "Data-a.sqlite")
            let reminder = try store.reminder(list: try store.list(account: try store.account()))
            try store.transaction(author: "com.apple.reminders:42", at: 800_000_000, [(39, reminder)], type: 0)
            let core = core(stores: folder)
            let first =
                readsLibraryFirst ? try await page("/v1/reminders/library", core).revision : try await revision(core)

            try store.execute("DROP TABLE ZREMCDHASHTAGLABEL")
            #expect(reply(await get("/v1/reminders/library", core))?.reason == "store_shape")
            #expect(try await revision(core) == first)

            try store.transaction(author: "com.apple.reminders:42", at: 800_000_001, [(39, reminder)])
            let moved = await get("/v1/reminders/revision", core)
            #expect(moved.status == 503)
            #expect(reply(moved)?.reason == "store_shape")
        }
    }

    @Test func aBookkeepingWriteDoesNotMoveTheRevisionAndAnEditDoes() async throws {
        let core = core()
        let first = try await revision(core)

        try store.alarm(reminder: reminders[0], .interval(0))
        try store.set("ZREMCDREMINDER", reminders[0], ["ZLASTBANNERPRESENTATIONDATE": .real(900_000_000)])
        try store.transaction(
            author: "com.apple.remindd.notificationConsumer.lastBannerPresentationDate", at: 900_000_000,
            [(39, reminders[0])])
        #expect(try await revision(core) == first)

        try store.set("ZREMCDREMINDER", reminders[0], ["ZTITLE": .text("Renamed")])
        try store.transaction(author: "com.apple.reminders:42", at: 900_000_001, [(39, reminders[0])])
        let second = try await revision(core)
        #expect(second != first)
        #expect(try await page("/v1/reminders/library", core).revision == second)
    }

    @Test func aStoreWithNoHistoryIsReadForEveryRevision() async throws {
        let folder = try temporary.folder("Older")
        let older = try ReminderStore(folder: folder, name: "Data-local.sqlite", model: .older)
        let reminder = try older.reminder(list: try older.list(account: try older.account()))
        let core = core(stores: folder)
        let first = try await revision(core)
        #expect(try await revision(core) == first)

        try older.set("ZREMCDREMINDER", reminder, ["ZTITLE": .text("Renamed")])

        #expect(try await revision(core) != first)
    }

    @Test func aStoreReplacedByAnotherIsReadAgainForTheRevision() async throws {
        let folder = try temporary.folder("Replaced")
        var store: ReminderStore? = try ReminderStore(folder: folder, name: "Data-a.sqlite")
        let reminder = try #require(try store?.reminder(list: try store?.list(account: try store?.account())))
        try store?.transaction(author: "com.apple.reminders:42", at: 800_000_000, [(39, reminder)], type: 0)
        let core = core(stores: folder)
        let first = try await revision(core)

        store?.close()
        store = nil
        for suffix in ["", "-wal", "-shm"] { unlink(folder.appending(path: "Data-a.sqlite" + suffix).path) }
        let replacement = try ReminderStore(folder: folder, name: "Data-a.sqlite")
        let other = try replacement.reminder(list: try replacement.list(account: try replacement.account()))
        try replacement.transaction(author: "com.apple.reminders:42", at: 800_000_000, [(39, other)], type: 0)

        #expect(try await revision(core) != first)
    }

    @Test func theMacsTimeZoneMovesTheRevision() async throws {
        let zone = Mutex("Europe/London")
        let core = core(timeZone: { zone.withLock { $0 } })
        let first = try await revision(core)
        zone.withLock { $0 = "America/New_York" }
        let second = try await revision(core)
        #expect(second != first)
        let page = try await page("/v1/reminders/library", core)
        #expect(page.revision == second && page.timeZone == "America/New_York")
    }

    @Test func theRevisionIsUnavailableWhenTheLibraryIs() async throws {
        let empty = try temporary.folder("Empty")
        #expect(reply(await get("/v1/reminders/revision", core(stores: empty)))?.reason == "store_missing")
        #expect(reply(await get("/v1/reminders/library", core(stores: empty)))?.reason == "store_missing")
        let store = try ReminderStore(folder: empty, name: "Data-a.sqlite")
        try store.account(deleted: true)
        let answer = await get("/v1/reminders/revision", core(stores: empty))
        #expect(answer.status == 503)
        #expect(reply(answer)?.reason == "no_account")
        #expect(reply(await get("/v1/reminders/library", core(stores: empty)))?.reason == "no_account")
    }

    @Test func bothRoutesBelongToRemindersAndTakeGETOnly() async throws {
        let core = core()
        for target in ["/v1/reminders/library", "/v1/reminders/revision"] {
            let wrongApp = await get(target, core, plugin: .appleNotes)
            #expect(wrongApp.status == 403)
            #expect(reply(wrongApp)?.error == "wrong_app")
            let post = await get(target, core, method: "POST")
            #expect(post.status == 405)
        }
    }

    @Test func statusIsUnavailableWhenTheLibraryCannotBeRead() async throws {
        let core = core()
        let before = try JSONDecoder().decode(AppStatus.self, from: await get("/v1/status", core).body)
        #expect(before.available)

        try store.execute("UPDATE Z_MODELCACHE SET Z_CONTENT = x'00'")

        let after = try JSONDecoder().decode(AppStatus.self, from: await get("/v1/status", core).body)
        #expect(!after.available)
        #expect(after.reason == .storeShape)
        #expect(await get("/v1/reminders/lists", core).status == 200)
    }
}
