import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

private struct NotesPage: Decodable {
    let accounts: [NotesAccount]
    let folders: [NotesFolder]
    let notes: [NotesNote]
    let attachments: [NotesAttachment]
    let next: String?
    let revision: String
}

@Suite struct NotesRouteTests {
    static let now = Date(timeIntervalSince1970: TimeInterval(BridgeCoreTests.now))
    static let photo = Data((0..<40).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    let temporary: TemporaryFolder
    let home: BridgeHome
    let fixture: NotesFixture
    let remindersKey: BridgeKey
    let notesKey: BridgeKey

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        fixture = try NotesFixture(in: temporary)
        let approvals = Approvals(home: home)
        remindersKey = try approvals.approve(.appleReminders)
        notesKey = try approvals.approve(.appleNotes)
    }

    private func core(
        clock: @escaping @Sendable () -> Date = { now }, limits: LibraryService.Limits = LibraryService.Limits(),
        notes: NotesReader? = nil
    ) throws -> BridgeCore {
        BridgeCoreTests.makeCore(
            home: home, stores: try temporary.folder("Stores"), clock: clock, limits: limits,
            notes: notes ?? fixture.reader())
    }

    private func get(
        _ target: String, _ core: BridgeCore, plugin: BridgePlugin = .appleNotes, method: String = "GET"
    ) async -> BridgeAnswer {
        let key = plugin == .appleNotes ? notesKey : remindersKey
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

    private func page(_ target: String, _ core: BridgeCore) async throws -> NotesPage {
        var answer = await get(target, core)
        for _ in 0..<200 where answer.status == 503 && error(answer)?.reason == "store_busy" {
            try await Task.sleep(for: .milliseconds(25))
            answer = await get(target, core)
        }
        try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        return try JSONDecoder().decode(NotesPage.self, from: answer.body)
    }

    private func error(_ answer: BridgeAnswer) -> ErrorReply? {
        try? JSONDecoder().decode(ErrorReply.self, from: answer.body)
    }

    private func everyPage(_ core: BridgeCore) async throws -> [NotesPage] {
        var pages = [try await page("/v1/notes/library", core)]
        while let next = pages[pages.count - 1].next {
            #expect(pages.count < 20)
            pages.append(try await page("/v1/notes/library?page=\(next)", core))
        }
        return pages
    }

    // MARK: Routes

    @Test func theLibraryIsServedInTheProtocolsShape() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One",
            runs: [Run("One\n", style: 0), Run("Body"), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let core = try core()
        _ = try await page("/v1/notes/library", core)

        let answer = await get("/v1/notes/library", core)

        #expect(answer.status == 200)
        #expect(answer.contentType == "application/json")
        let page = try JSONDecoder().decode(NotesPage.self, from: answer.body)
        #expect(page.notes.map(\.id) == ["NOTE-1"] && page.attachments.map(\.id) == ["IMG-1"] && page.next == nil)
        #expect(page.revision == (try await fixture.reader().revision()))
        let json = String(decoding: answer.body, as: UTF8.self)
        #expect(json.contains(#""next":null"#))
        #expect(json.hasPrefix(#"{"accounts":[{"active":true,"id":"ACCOUNT-1""#))
        #expect(json.contains(#""unreadable":[]"#) && json.contains(#""parent":null"#))
    }

    @Test func accountsAndTheRevisionAreServed() async throws {
        try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])
        let core = try core()

        let accounts = await get("/v1/notes/accounts", core)
        #expect(accounts.status == 200)
        struct Accounts: Decodable { let accounts: [NotesAccount] }
        #expect(try JSONDecoder().decode(Accounts.self, from: accounts.body).accounts.map(\.id) == ["ACCOUNT-1"])

        let revision = await get("/v1/notes/revision", core)
        #expect(revision.status == 200)
        let value = try JSONDecoder().decode(LibraryRevision.self, from: revision.body).revision
        #expect(value == (try await page("/v1/notes/library", core)).revision)

        try fixture.note(id: "NOTE-2", title: "Two", runs: [Run("Two")])
        let changed = try JSONDecoder().decode(
            LibraryRevision.self, from: await get("/v1/notes/revision", core).body
        ).revision
        #expect(changed != value)
    }

    @Test func anotherAppsPluginIsRefusedAsWrongAppOnEveryNotesRoute() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let core = try core()

        for target in [
            "/v1/notes/accounts", "/v1/notes/library", "/v1/notes/revision",
            "/v1/notes/files/IMG-1?offset=0&length=4",
        ] {
            let answer = await get(target, core, plugin: .appleReminders)
            #expect(answer.status == 403, "\(target)")
            #expect(error(answer)?.error == "wrong_app", "\(target)")
        }
        #expect(await get("/v1/notes/accounts", core).status == 200)
    }

    @Test func aNotesPluginIsRefusedOnTheRemindersRoutes() async throws {
        let answer = await get("/v1/reminders/library", try core())
        #expect(answer.status == 403 && error(answer)?.error == "wrong_app")
    }

    @Test func theNotesRoutesReadWithGetOnly() async throws {
        let core = try core()
        for target in ["/v1/notes/accounts", "/v1/notes/library", "/v1/notes/revision", "/v1/notes/files/IMG-1"] {
            #expect(await get(target, core, method: "POST").status == 405, "\(target)")
        }
        #expect(await get("/v1/notes/other", core).status == 404)
    }

    // MARK: Unavailable

    @Test func anUnreadableStoreIsAnAnswerOf503WithItsReasonNeverAnEmptyLibrary() async throws {
        let nowhere = NotesReader(
            folder: temporary.url.appending(path: "Nowhere", directoryHint: .isDirectory),
            messages: AvailabilityMessages(programName: "Test Bridge"), allowed: { true })
        let core = try core(notes: nowhere)

        for target in ["/v1/notes/accounts", "/v1/notes/library", "/v1/notes/revision"] {
            let answer = await get(target, core)
            #expect(answer.status == 503, "\(target)")
            #expect(error(answer)?.reason == "store_missing", "\(target)")
        }
        #expect(await get("/v1/notes/files/IMG-1?offset=0&length=4", core).status == 503)
    }

    @Test func statusSaysNotesIsAvailableWithNoWriteCapabilities() async throws {
        let core = try core()

        let answer = await get("/v1/status", core)

        #expect(answer.status == 200)
        let status = try JSONDecoder().decode(AppStatus.self, from: answer.body)
        #expect(status.app == .notes && status.available && status.reason == nil)
        #expect(status.permissions.fullDiskAccess == .granted)
        #expect(status.capabilities.isEmpty && status.writeLimit == nil)
    }

    @Test func statusSaysWhyNotesIsUnavailable() async throws {
        let database = fixture.database.path
        #expect(chmod(database, 0o000) == 0)
        defer { chmod(database, 0o600) }

        let status = try JSONDecoder().decode(AppStatus.self, from: await get("/v1/status", try core()).body)

        #expect(!status.available && status.reason == .fullDiskAccess)
        #expect(status.permissions.fullDiskAccess == .denied)
    }

    // MARK: Busy and warming

    @Test func aLibraryWhoseFilesAreStillBeingHashedIsAnAnswerOf503StoreBusyWithRetry() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let release = DispatchSemaphore(value: 0)
        var reader = fixture.reader()
        reader.willHash = { release.wait() }
        let core = try core(notes: reader)

        let busy = await get("/v1/notes/library", core)

        #expect(busy.status == 503)
        #expect(error(busy)?.reason == "store_busy")
        #expect(String(decoding: busy.body, as: UTF8.self).contains(#""retry":true"#))

        release.signal()
        #expect(try await page("/v1/notes/library", core).attachments.map(\.id) == ["IMG-1"])
    }

    @Test func aRevisionThatMovedStartsHashingTheFilesInTheBackground() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let count = Mutex(0)
        var reader = fixture.reader()
        reader.willHash = { count.withLock { $0 += 1 } }
        let core = try core(notes: reader)

        #expect(await get("/v1/notes/revision", core).status == 200)
        for _ in 0..<200 where count.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(count.withLock { $0 } == 1)

        let second = try fixture.note(
            id: "NOTE-2", title: "Two", runs: [Run("Two\n", style: 0), .attachment("IMG-2", "public.jpeg")])
        try fixture.media(id: "IMG-2", in: second, contents: Self.photo + Data([1]))
        #expect(await get("/v1/notes/revision", core).status == 200)
        for _ in 0..<200 where count.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(count.withLock { $0 } == 2)
    }

    // MARK: Paging

    @Test func aLibraryLargerThanOnePageIsServedInPagesOfOneSnapshot() async throws {
        for index in 0..<6 {
            let key = try fixture.note(
                id: String(format: "NOTE-%02d", index), title: "Note \(index)",
                runs: [
                    Run("Note \(index)\n", style: 0), Run("Body of note \(index)"),
                    .attachment("IMG-\(index)", "public.jpeg"),
                ])
            if index % 2 == 0 { try fixture.media(id: "IMG-\(index)", in: key, contents: Self.photo) }
        }
        var limits = LibraryService.Limits()
        limits.pageBytes = 900
        let core = try core(limits: limits)
        let first = try await page("/v1/notes/library", core)
        #expect(first.notes.count < 6)

        // A change made between two pages is not in the snapshot.
        try fixture.note(id: "NOTE-LATE", title: "Late", runs: [Run("Late")])
        var pages = [first]
        while let next = pages[pages.count - 1].next {
            #expect(pages.count < 20)
            pages.append(try await page("/v1/notes/library?page=\(next)", core))
        }

        let ids = pages.flatMap(\.notes).map(\.id)
        #expect(ids.count == 6 && Set(ids).count == 6 && ids == ids.sorted())
        #expect(pages.allSatisfy { !$0.notes.isEmpty })
        #expect(Set(pages.map(\.revision)).count == 1)
        #expect(pages.allSatisfy { $0.folders == first.folders && $0.accounts == first.accounts })
        for page in pages {
            let here = Set(page.notes.map(\.id))
            #expect(page.attachments.allSatisfy { here.contains($0.note) })
        }
        #expect(pages.flatMap(\.attachments).map(\.id).sorted() == ["IMG-0", "IMG-2", "IMG-4"])

        let fresh = try await everyPage(core)
        #expect(fresh.flatMap(\.notes).count == 7)
        #expect(fresh[0].revision != first.revision)
    }

    @Test func aNoteLargerThanAPageIsServedOnItsOwn() async throws {
        for index in 0..<3 {
            try fixture.note(id: "NOTE-\(index)", title: "N", runs: [Run("N\n", style: 0), Run("Body")])
        }
        var limits = LibraryService.Limits()
        limits.pageBytes = 10

        #expect(try await everyPage(try core(limits: limits)).map(\.notes.count) == [1, 1, 1])
    }

    @Test func anEmptyLibraryIsOnePageWithNoNotes() async throws {
        let page = try await page("/v1/notes/library", try core())

        #expect(page.notes.isEmpty && page.next == nil && page.folders.count == 1 && page.accounts.count == 1)
    }

    @Test func aPageAskedAfterExpiryIsSnapshotExpired() async throws {
        for index in 0..<4 {
            try fixture.note(id: "NOTE-\(index)", title: "N", runs: [Run("N\n", style: 0), Run("Body")])
        }
        var limits = LibraryService.Limits()
        limits.pageBytes = 500
        let clock = Mutex(Self.now)
        let core = try core(clock: { clock.withLock { $0 } }, limits: limits)
        let next = try #require(try await page("/v1/notes/library", core).next)

        clock.withLock { $0 = Self.now.addingTimeInterval(119) }
        #expect(await get("/v1/notes/library?page=\(next)", core).status == 200)

        clock.withLock { $0 = Self.now.addingTimeInterval(121) }
        let expired = await get("/v1/notes/library?page=\(next)", core)
        #expect(expired.status == 409 && error(expired)?.error == "snapshot_expired")

        let again = try #require(try await page("/v1/notes/library", core).next)
        #expect(await get("/v1/notes/library?page=\(again)", core).status == 200)
    }

    @Test func aPageOfNoSnapshotTheBridgeHoldsIsSnapshotExpired() async throws {
        for index in 0..<4 {
            try fixture.note(id: "NOTE-\(index)", title: "N", runs: [Run("N\n", style: 0), Run("Body")])
        }
        var limits = LibraryService.Limits()
        limits.pageBytes = 500
        let core = try core(limits: limits)
        let old = try #require(try await page("/v1/notes/library", core).next)
        let new = try #require(try await page("/v1/notes/library", core).next)
        let snapshot = new.prefix { $0 != "." }

        for token in [
            old, "\(snapshot).99", "\(snapshot).-1", "\(snapshot).01", "\(snapshot)", "\(snapshot).1.1", "", "1",
        ] {
            let answer = await get("/v1/notes/library?page=\(token)", core)
            #expect(answer.status == 409, "\(token)")
        }
        #expect(await get("/v1/notes/library?page=\(new)", core).status == 200)
    }

    // MARK: Files

    @Test func aFileIsServedAsRawBytesInRanges() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let core = try core()

        let head = await get("/v1/notes/files/IMG-1?offset=0&length=10", core)
        #expect(head.status == 200 && head.contentType == "application/octet-stream")
        #expect(head.body == Self.photo.prefix(10))

        let tail = await get("/v1/notes/files/IMG-1?offset=30&length=1000", core)
        #expect(tail.status == 200 && tail.body == Self.photo.suffix(10))

        let end = await get("/v1/notes/files/IMG-1?offset=40&length=10", core)
        #expect(end.status == 200 && end.body.isEmpty)

        let past = await get("/v1/notes/files/IMG-1?offset=41&length=10", core)
        #expect(past.status == 422 && error(past)?.error == "invalid_request")
    }

    @Test func aFileRequestWithBadParametersOrAnUnknownFileIsRefused() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let core = try core()

        for query in [
            "", "?offset=0", "?length=4", "?offset=-1&length=4", "?offset=0&length=0", "?offset=a&length=4",
            "?offset=0&length=\(NotesFiles.maximumRange + 1)", "?offset=1.5&length=4",
            "?offset=99999999999999999999&length=4",
        ] {
            let answer = await get("/v1/notes/files/IMG-1\(query)", core)
            #expect(answer.status == 422, "\(query)")
            #expect(error(answer)?.error == "invalid_request", "\(query)")
        }
        let largest = await get("/v1/notes/files/IMG-1?offset=0&length=\(NotesFiles.maximumRange)", core)
        #expect(largest.status == 200)

        for target in [
            "/v1/notes/files/NOPE?offset=0&length=4", "/v1/notes/files/IMG-1/extra?offset=0&length=4",
            "/v1/notes/files/?offset=0&length=4", "/v1/notes/files/../IMG-1?offset=0&length=4",
            "/v1/notes/files/\(String(repeating: "A", count: 65))?offset=0&length=4",
        ] {
            #expect(await get(target, core).status == 404, "\(target)")
        }
    }

    @Test func aRangeOfAFileLargerThanOneRangeCanBeReadInPartsAndHashesToTheListedHash() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), .attachment("BIG-1", "public.jpeg")])
        let big = Data((0..<(NotesFiles.maximumRange + 1234)).map { UInt8($0 % 251) })
        try fixture.media(id: "BIG-1", in: key, contents: big)
        let core = try core()
        let listed = try #require(try await page("/v1/notes/library", core).attachments.first)
        #expect(listed.size == Int64(big.count))

        var received = Data()
        while Int64(received.count) < listed.size {
            let answer = await get(
                "/v1/notes/files/BIG-1?offset=\(received.count)&length=\(NotesFiles.maximumRange)", core)
            try #require(answer.status == 200)
            #expect(answer.body.count <= NotesFiles.maximumRange)
            received.append(answer.body)
        }

        #expect(received == big)
    }
}
