import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

// A Mac whose four apps all hold something the bridge may read, and a bridge with every permission.
private struct AppsBench {
    static let note = "NOTE-IMG-1"
    static let recording = "REC-1"

    let temporary: TemporaryFolder
    let home: BridgeHome
    let stores: URL
    let notes: NotesFixture
    let fakeNotes: FakeNotes
    let voiceMemos: VoiceMemosFixture
    let music = FakeMusic()
    let playlist: String
    let song: String
    let reminder = UUID()
    private let remindersStores: [ReminderStore]

    // With `inPages`, every library is too large for one page.
    init(inPages: Bool = false) throws {
        let text = String(repeating: "long ", count: inPages ? 450_000 : 1)
        try StoreOpens.start()
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))

        stores = try temporary.folder("Stores-\(UUID().uuidString)")
        remindersStores = try ["A", "B"].map { [stores] name in
            try ReminderStore(folder: stores, name: "Data-\(name).sqlite")
        }
        for store in remindersStores { try store.list(account: try store.account()) }
        let list = try remindersStores[0].list(account: try remindersStores[0].account())
        for id in [reminder, UUID()] {
            try remindersStores[0].reminder(id: id, list: list, title: text)
        }

        notes = try NotesFixture(in: temporary)
        for number in 1...2 {
            let id = "NOTE-IMG-\(number)"
            let key = try notes.note(
                id: id, title: id,
                runs: [Run("\(id)\n", style: 0), .attachment("IMG-\(number)", "public.jpeg"), Run(text)])
            try notes.media(id: "IMG-\(number)", in: key, contents: Data("jpeg".utf8))
        }
        for number in 1...60 { try notes.note(id: "NOTE-\(number)", title: "Note \(number)") }
        fakeNotes = FakeNotes(fixture: notes)

        voiceMemos = try VoiceMemosFixture(in: temporary)
        for number in 1...2 {
            try voiceMemos.recording(key: Int64(number), id: "REC-\(number)", path: "\(number).m4a")
            try voiceMemos.audio("\(number).m4a", transcript: VoiceMemosFixture.transcript([text]))
        }

        let songs = (1...4).map { [music] in music.song($0, album: $0, artwork: true) }
        song = songs[3]
        for song in songs { music.change { $0.artwork[song] = Data("jpeg".utf8) } }
        playlist = music.playlist(1, entries: Array(songs.prefix(3)))
        for id in [music.playlist(2), music.playlist(3)] {
            music.change { music in music.playlistIndex(id).map { music.setName($0, text) } }
        }
    }

    var configuration: BridgeConfiguration {
        BridgeConfiguration(
            home: home, port: 0, programName: "Test Bridge", remindersStores: stores, notesFolder: notes.root,
            voiceMemosFolder: voiceMemos.root, notesWriting: fakeNotes.writing, musicAccess: music.access)
    }

    func leaveAMusicChangeUnfinished() throws {
        let held = try #require(music.playlistNamed(playlist))
        try MusicChangeFile(home: home).begin(
            MusicJournaledChange(
                change: MusicPendingChange(request: "r0", playlist: playlist, add: [song]),
                start: MusicPlaylistState(
                    className: held.className, smart: held.smart, name: held.name, description: held.description,
                    parent: held.parent, entries: held.entries)))
    }

    var unfinishedMusicChange: MusicJournaledChange? { try? MusicChangeFile(home: home).pending() }

    func folder(_ app: BridgedApp) -> URL? {
        switch app {
        case .reminders: stores
        case .notes: notes.root
        case .voiceMemos: voiceMemos.root
        case .music: nil
        }
    }

    // How often the bridge opened the app's data, or the app.
    func opens(_ app: BridgedApp) -> Int {
        let databases = folder(app).map(StoreOpens.count) ?? 0
        switch app {
        case .reminders, .voiceMemos: return databases
        case .notes: return databases + fakeNotes.launches
        case .music:
            return music.locked {
                music.catalogReads + music.calls.count + music.artworkLoads + music.accountReads + music.launches
                    + music.observers.count
            }
        }
    }

    @discardableResult
    func approve(_ app: BridgedApp) throws -> BridgeKey { try Approvals(home: home).approve(app.plugin) }

    func revoke(_ app: BridgedApp) { revoking(app)() }

    func revoking(_ app: BridgedApp) -> @Sendable () -> Void {
        { [home] in _ = try? Approvals(home: home).revoke(app.plugin) }
    }

    func withBridge(_ body: (BridgeCore, BridgeServer) async throws -> Void) async throws {
        let bridge = try await RunningBridge.start(configuration)
        do {
            try await body(bridge.server.core, bridge.server)
        } catch {
            await bridge.stop()
            throw error
        }
        await bridge.stop()
    }
}

extension BridgedApp {
    fileprivate var plugin: BridgePlugin { BridgePlugin.allCases.first { $0.app == self }! }

    // A read of everything the app holds. Reminders' library also asks EventKit for the default list, which no test
    // may, so a running bridge is asked for the lists.
    fileprivate var read: String {
        switch self {
        case .reminders: "/v1/reminders/lists"
        case .notes: "/v1/notes/library"
        case .voiceMemos: "/v1/voice-memos/library"
        case .music: "/v1/music/library"
        }
    }
}

extension BridgeCore {
    fileprivate func send(
        _ target: String, as app: BridgedApp, key: BridgeKey, body: JSONValue? = nil
    ) async -> BridgeAnswer {
        let data = body.map { Answer.encode($0) } ?? Data()
        let method = body == nil ? "GET" : "POST"
        let signed = Signed(
            plugin: app.plugin.rawValue, key: key, method: method, target: target,
            timestamp: Int64(Date().timeIntervalSince1970), body: data)
        return await answer(method: method, target: target, authorization: [signed.authorization], body: data)
    }

    // Asks again while the bridge still hashes attachments.
    fileprivate func sendUntilServed(_ target: String, as app: BridgedApp, key: BridgeKey) async throws -> BridgeAnswer
    {
        for _ in 0..<2000 {
            let answer = await send(target, as: app, key: key)
            if answer.status != 503 { return answer }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw FixtureError("the bridge never served \(target)")
    }
}

private func holds(within limit: Duration = .seconds(60), _ condition: () -> Bool) async throws -> Bool {
    let end = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < end else { return false }
        try await Task.sleep(for: .milliseconds(20))
    }
    return true
}

private struct NextPage: Decodable {
    let next: String?
}

private func nextPage(_ answer: BridgeAnswer) throws -> String {
    try #require(answer.status == 200, "\(answer.status)")
    return try #require(try JSONDecoder().decode(NextPage.self, from: answer.body).next)
}

private func fields(of answer: BridgeAnswer) throws -> [String: JSONValue] {
    try #require(try JSONDecoder().decode(JSONValue.self, from: answer.body).object)
}

@Suite(.timeLimit(.minutes(5))) struct ApprovedAppsTests {
    // Longer than it takes the bridge to look at its approvals twice.
    static let aWhile: Duration = .milliseconds(2500)

    @Test(arguments: BridgedApp.allCases, [false, true])
    func anAppIsOpenedOnlyOnceAPluginForItIsApproved(_ app: BridgedApp, othersApproved: Bool) async throws {
        let bench = try AppsBench()
        try bench.leaveAMusicChangeUnfinished()
        for other in BridgedApp.allCases where othersApproved && other != app { try bench.approve(other) }
        let before = bench.opens(app)

        try await bench.withBridge { core, server in
            try await Task.sleep(for: Self.aWhile)
            #expect(bench.opens(app) == before)
            #expect(await server.status(for: app).available == false)
            // A write holds its thread while it reads. On a Mac with few cores, such writes on the shared threads leave
            // none to read with, so they get one of their own, as in the bridge.
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    core.music?.recover()
                    _ = core.music?.access.catalog(true)
                    _ = core.notesWrites?.engine.perform(
                        .create(
                            request: "r1", folder: NotesFixture.defaultFolder, title: "Plan", text: "", format: .text))
                    _ = core.writes?.engine.perform(.deleteList(request: "r1", id: UUID().uuidString, etag: ""))
                    continuation.resume()
                }
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(bench.opens(app) == before)
            if app == .music { #expect(bench.unfinishedMusicChange?.attempts == 0, "It waits, and counts no try") }

            let key = try bench.approve(app)
            _ = await core.send("/v1/status", as: app, key: key)
            #expect(try await holds { bench.opens(app) > before }, "The same bridge opens it with the approval")
        }
    }

    @Test func notesAreReadEarlyOnceApprovedWithNoRequest() async throws {
        let bench = try AppsBench()
        try await bench.withBridge { core, _ in
            try await Task.sleep(for: .milliseconds(200))
            try bench.approve(.notes)

            #expect(try await holds { core.notes.state.index(matching: mark(bench)) != nil })
            let note = try #require(try await core.notes.scan().notes.first { $0.id == AppsBench.note })
            #expect(try await holds { core.notes.renders.value(for: note.etag) != nil })
        }
    }

    @Test func musicIsWatchedAndItsChangeFinishedFromTheApprovalToItsEnd() async throws {
        let bench = try AppsBench()
        try bench.leaveAMusicChangeUnfinished()
        try await bench.withBridge { _, _ in
            try await Task.sleep(for: .milliseconds(200))
            try bench.approve(.music)

            #expect(try await holds { bench.unfinishedMusicChange == nil })
            #expect(bench.music.entries(bench.playlist)?.last == bench.song)
            #expect(bench.music.observers.count == 1 && bench.music.stoppedObservers == 0)

            bench.revoke(.music)
            #expect(try await holds { bench.music.stoppedObservers == 1 })
        }
    }

    // The approval ends inside the given open of the app's database, while a request reads the library.
    @Test(arguments: [(BridgedApp.reminders, 1), (.notes, 1), (.notes, 3), (.voiceMemos, 1)])
    func aReadStopsWhenTheApprovalIsTakenBack(_ app: BridgedApp, duringOpen: Int) async throws {
        let bench = try AppsBench()
        let folder = try #require(bench.folder(app))
        let before = StoreOpens.count(in: folder)
        let revoke = bench.revoking(app)
        let opensOnceRevoked = Mutex<Int?>(nil)
        StoreOpens.whenOpening(in: folder) { count in
            guard count == before + duringOpen else { return }
            revoke()
            opensOnceRevoked.withLock { $0 = StoreOpens.count(in: folder) }
        }
        let key = try bench.approve(app)

        try await bench.withBridge { core, _ in
            let answer = await core.send(app.read, as: app, key: key)
            try await Task.sleep(for: Self.aWhile)

            #expect(answer.status == 401 && answer.signature == nil)
            // Notes' early read runs beside the request, so an open of its own can be under way just then.
            let allowed = try #require(opensOnceRevoked.withLock { $0 }) + (app == .notes ? 1 : 0)
            #expect(StoreOpens.count(in: folder) <= allowed)
            #expect(core.notes.state.index(matching: mark(bench)) == nil)
            #expect(core.voiceMemos.decodes.value(for: try recordingKey(bench)) == nil)
        }
    }

    @Test func aMusicReadStopsWhenTheApprovalIsTakenBack() async throws {
        let bench = try AppsBench()
        bench.music.change { $0.beforeArtwork = bench.revoking(.music) }
        let key = try bench.approve(.music)
        try await bench.withBridge { core, _ in
            let answer = await core.send(BridgedApp.music.read, as: .music, key: key)

            #expect(answer.status == 401 && answer.signature == nil)
            #expect(bench.music.locked { bench.music.artworkLoads } == 1)
        }
    }

    // MARK: Writes

    // The library stands in for EventKit and ReminderKit; what the write asks and reads is the server's own.
    private func remindersDoor(_ bench: AppsBench, writing library: WriteScaleTests.Library) throws -> WriteDoor {
        var configuration = bench.configuration
        configuration.remindersStores = library.stores
        let door = try #require(BridgeServer(configuration: configuration).core.writes)
        let gate = WriteGate(missing: { _ in [] })
        return WriteDoor(
            engine: WriteEngine(
                store: door.engine.store, basic: library, rich: library, gate: gate, limit: door.engine.limit,
                journal: door.engine.journal, messages: door.engine.messages, approval: door.engine.approval,
                access: { .fullAccess }),
            gate: gate, queue: door.queue)
    }

    private func change(_ etag: String) -> Data {
        Answer.encode(
            JSONValue.object([
                "request": "r1", "etag": .string(etag), "set": ["title": "Changed", "flagged": true],
                "tags": ["add": ["errand"]],
            ]))
    }

    @Test func aReminderIsWrittenWholeWhenTheApprovalIsTakenBackAfterItsFirstSave() async throws {
        let bench = try AppsBench()
        let library = try WriteScaleTests.Library(count: 1)
        let id = try #require(library.ids.first)
        library.afterBasicSave = bench.revoking(.reminders)
        try bench.approve(.reminders)
        let door = try remindersDoor(bench, writing: library)

        let answer = await door.answer(.changeReminder(id), body: change(try library.current(id).etag))

        #expect(answer.status == 200 && answer.notApplied.isEmpty)
        #expect(answer.reminder?["title"] == "Changed" && answer.reminder?["flagged"] == true)
        #expect(answer.reminder?["tags"] == ["errand", "tag0"])
        let written = try library.current(id)
        #expect(written.title == "Changed" && written.flagged && written.tags == ["errand", "tag0"])
        #expect(throws: Unavailable.self, "A read is refused once the write has answered") {
            try door.engine.store.list(id)
        }
    }

    @Test func aReminderWriteStillWaitingWhenTheApprovalIsTakenBackChangesNothing() async throws {
        let bench = try AppsBench()
        let library = try WriteScaleTests.Library(count: 1)
        let id = try #require(library.ids.first)
        let before = try library.current(id)
        try bench.approve(.reminders)
        let door = try remindersDoor(bench, writing: library)
        let release = DispatchSemaphore(value: 0)
        async let held: Void = door.queue.exclusive { _ = release.wait(timeout: .now() + 60) }
        async let answer = door.answer(.changeReminder(id), body: change(before.etag))
        try await Task.sleep(for: .milliseconds(200))

        bench.revoke(.reminders)
        release.signal()
        await held

        #expect(await answer == .unavailable(door.engine.messages.notApproved(.reminders)))
        #expect(try library.current(id) == before)
    }

    @Test func aMusicChangeIsFinishedWhenTheApprovalIsTakenBackAfterItsFirstStep() async throws {
        let bench = try AppsBench()
        let key = try bench.approve(.music)
        let entries = try #require(bench.music.entries(bench.playlist))
        let etag = MusicPlaylist.etag(name: "Playlist 1", description: "", folder: nil, entries: entries)
        bench.music.change { $0.beforeWrite = { if $0 == MusicScripts.removeEntries { bench.revoke(.music) } } }
        try await bench.withBridge { core, _ in
            let answer = await core.send(
                "/v1/music/playlists/\(bench.playlist)/change", as: .music, key: key,
                body: [
                    "request": "r1", "etag": .string(etag), "remove": [.string(entries[0])],
                    "add": [.string(bench.song)],
                ])

            #expect(answer.status == 200 && answer.signature != nil)
            let written = try fields(of: answer)
            #expect(written["applied"] == true)
            #expect(bench.music.entries(bench.playlist) == Array(entries.dropFirst()) + [bench.song])
            #expect(bench.unfinishedMusicChange == nil)
            #expect(core.music?.access.catalog(false) == nil, "A read is refused once the write has answered")
        }
    }

    @Test func aNoteIsReadBackWhenTheApprovalIsTakenBackWhileItsShortcutRuns() async throws {
        let bench = try AppsBench()
        let key = try bench.approve(.notes)
        try bench.fakeNotes.folder("PLANS", name: "Plans")
        bench.fakeNotes.afterShortcut = bench.revoking(.notes)
        try await bench.withBridge { core, _ in
            let answer = await core.send(
                "/v1/notes/notes", as: .notes, key: key,
                body: ["request": "r1", "folder": "PLANS", "title": "Plan", "text": "First", "format": "text"])

            #expect(answer.status == 200 && answer.signature != nil)
            let written = try fields(of: answer)
            #expect(written["made"] == "new")
            #expect(try await holds(within: .seconds(5)) { core.notes.state.index(matching: mark(bench)) == nil })
        }
    }

    @Test func theHashesANoteIsReadBackWithStayUntilItsWriteAnswers() async throws {
        let bench = try AppsBench()
        let key = try bench.approve(.notes)
        try await bench.withBridge { core, _ in
            _ = try await core.sendUntilServed(BridgedApp.notes.read, as: .notes, key: key)
            let writes = try #require(core.notesWrites)
            let image = try #require(core.notes.state.index(matching: mark(bench))?.urls["IMG-1"])
            let revoke = bench.revoking(.notes)
            let hashed: @Sendable () -> Bool = {
                core.notes.hashes.observe(image, start: .none, allowed: { false }, willHash: {}).outcome != .pending
            }
            #expect(hashed())

            let stayed = await writes.queue.exclusive {
                writes.engine.approval.write {
                    revoke()
                    Thread.sleep(forTimeInterval: Self.aWhile / .seconds(1))
                    return hashed()
                }
            }
            #expect(stayed == true)
            #expect(try await holds { !hashed() })
        }
    }

    @Test(
        arguments: [
            (BridgedApp.notes, "/v1/notes/notes/NOTE-1/pin", ["request": "r1", "etag": "e", "pinned": true]),
            (.music, "/v1/music/playlists/\(FakeMusic.id(0xB001))/delete", ["request": "r1", "etag": "e"]),
        ] as [(BridgedApp, String, JSONValue)])
    func aWriteStillWaitingWhenTheApprovalIsTakenBackOpensNothing(
        _ app: BridgedApp, _ target: String, _ body: JSONValue
    ) async throws {
        let bench = try AppsBench()
        let key = try bench.approve(app)
        try await bench.withBridge { core, _ in
            let queue = try #require(
                [.reminders: core.writes?.queue, .notes: core.notesWrites?.queue, .music: core.music?.queue][app] ?? nil
            )
            let release = DispatchSemaphore(value: 0)
            async let held: Void = queue.exclusive { _ = release.wait(timeout: .now() + 60) }
            async let answer = core.send(target, as: app, key: key, body: body)
            let arrived = try await holds { core.keepsAppOpen(for: app.plugin) }
            bench.revoke(app)
            try await Task.sleep(for: Self.aWhile)
            let before = bench.opens(app)
            release.signal()
            await held

            #expect(arrived)
            #expect(await answer.status == 401)
            #expect(bench.opens(app) == before)
        }
    }

    @Test func aHashStopsWhenTheApprovalIsTakenBackAndIsMadeOnceItIsGivenAgain() async throws {
        let bench = try AppsBench()
        let allowed = Mutex(true)
        let hashed = Mutex(0)
        var reader = bench.notes.reader()
        reader.allowed = { allowed.withLock { $0 } }
        reader.willHash = {
            hashed.withLock { $0 += 1 }
            allowed.withLock { $0 = false }
        }
        await #expect(throws: Unavailable.self) { try await reader.library() }
        #expect(try await holds { hashed.withLock { $0 } == 2 })
        // A hash asks for the approval just after it is counted.
        try await Task.sleep(for: .milliseconds(200))

        reader.willHash = { hashed.withLock { $0 += 1 } }
        allowed.withLock { $0 = true }
        #expect(try await reader.settledLibrary().attachments.count == 2)
        #expect(hashed.withLock { $0 } == 4, "Neither hash was kept, so both files are hashed again")
    }

    // MARK: Nothing left in memory

    @Test func nothingOfNotesStaysInMemoryOnceTheApprovalIsTakenBack() async throws {
        let bench = try AppsBench(inPages: true)
        let key = try bench.approve(.notes)
        try await bench.withBridge { core, _ in
            let page = try nextPage(try await core.sendUntilServed(BridgedApp.notes.read, as: .notes, key: key))
            let note = try #require(try await core.notes.library().notes.first { $0.id == AppsBench.note })
            let image = try #require(core.notes.state.index(matching: mark(bench))?.urls["IMG-1"])
            let answers = try #require(core.notesWrites?.engine.answers)
            answers.remember(note)
            let resaved = NotesNote(
                id: note.id, account: note.account, folder: note.folder, title: note.title, body: note.body,
                created: note.created, modified: nil, pinned: note.pinned, locked: note.locked, shared: note.shared,
                tags: note.tags, links: note.links, unreadable: note.unreadable, etag: "resaved")
            let held = {
                [
                    core.notesLibrary.page(page, for: .appleNotes) != nil,
                    core.notes.renders.value(for: note.etag) != nil,
                    core.notes.state.index(matching: mark(bench)) != nil,
                    core.notes.hashes.observe(image, start: .none, allowed: { false }, willHash: {}).outcome
                        != .pending,
                    answers.isCurrent(note.etag, for: resaved),
                ]
            }
            #expect(held() == Array(repeating: true, count: 5))

            bench.revoke(.notes)
            #expect(try await holds { !held().contains(true) })
        }
    }

    @Test func nothingOfVoiceMemosStaysInMemoryOnceTheApprovalIsTakenBack() async throws {
        let bench = try AppsBench(inPages: true)
        let key = try bench.approve(.voiceMemos)
        try await bench.withBridge { core, _ in
            let page = try nextPage(await core.send(BridgedApp.voiceMemos.read, as: .voiceMemos, key: key))
            let recording = try recordingKey(bench)
            let held = {
                [
                    core.voiceMemosLibrary.page(page, for: .appleVoiceMemos) != nil,
                    core.voiceMemos.decodes.value(for: recording) != nil,
                ]
            }
            #expect(held() == [true, true])

            bench.revoke(.voiceMemos)
            #expect(try await holds { !held().contains(true) })
        }
    }

    @Test func nothingOfRemindersStaysInMemoryOnceTheApprovalIsTakenBack() async throws {
        let bench = try AppsBench(inPages: true)
        let key = try bench.approve(.reminders)
        let core = BridgeCoreTests.makeCore(home: bench.home, stores: bench.stores, clock: { Date() })
        let following = Task { await core.followApprovals() }
        defer { following.cancel() }
        let page = try nextPage(await core.send("/v1/reminders/library", as: .reminders, key: key))
        let floor = core.reminders.changedAtFloor
        #expect(core.library.page(page, for: .appleReminders) != nil)
        #expect(floor.raise(bench.reminder.uuidString, to: 0) > 0)

        bench.revoke(.reminders)
        #expect(try await holds { core.library.page(page, for: .appleReminders) == nil })
        #expect(try await holds { floor.raise(bench.reminder.uuidString, to: 0) == 0 })
    }

    @Test func nothingOfMusicStaysInMemoryOnceTheApprovalIsTakenBack() async throws {
        let bench = try AppsBench(inPages: true)
        let key = try bench.approve(.music)
        try await bench.withBridge { core, _ in
            let music = try #require(core.music)
            let page = try nextPage(await core.send(BridgedApp.music.read, as: .music, key: key))
            _ = await core.send("/v1/music/revision", as: .music, key: key)
            let (reads, artwork) = bench.music.locked { (bench.music.catalogReads, bench.music.artworkLoads) }
            #expect(music.service.page(page, for: .appleMusic) != nil)
            #expect(reads == 1 && artwork == 4 && bench.music.locked { bench.music.keptArtwork.count } == 4)

            bench.revoke(.music)
            #expect(try await holds { music.service.page(page, for: .appleMusic) == nil })
            #expect(try await holds { bench.music.locked { bench.music.keptArtwork.isEmpty } })

            let renewed = try bench.approve(.music)
            let revision = await core.send("/v1/music/revision", as: .music, key: renewed)
            #expect(revision.status == 200)
            #expect(bench.music.locked { bench.music.catalogReads } == 2, "The revision is read again")
            #expect(bench.music.locked { bench.music.artworkLoads } == 8, "So is every artwork")
        }
    }

    // MARK: The self-test

    // Two songs are too few for the test, so it ends once it has read the library and before it writes.
    @Test func aSelfTestOpensItsAppWithNoApproval() async throws {
        let bench = try AppsBench()
        for song in bench.music.entries(bench.playlist)!.prefix(2) {
            bench.music.change { $0.removeFromLibrary(song) }
        }
        let server = BridgeServer(configuration: bench.configuration)

        let report = await server.selfTest(.music, request: "t1")

        #expect(report.checks.first == .init(name: "The library holds three songs", passed: false, detail: "2"))
        #expect(server.core.music?.access.catalog(false) == nil, "The bridge is kept out again after it")
    }

    private func mark(_ bench: AppsBench) -> NotesStoreMark {
        NotesStoreMark(folder: bench.notes.root, database: NotesReader.databaseName)
    }

    private func recordingKey(_ bench: AppsBench) throws -> String {
        let root = bench.voiceMemos.root.standardizedFileURL.resolvingSymlinksInPath()
        let url = try #require(VoiceMemosReader.fileURL(of: "1.m4a", in: root))
        return VoiceMemosReader.key(try #require(NotesFiles.Identity(url)))
    }
}
