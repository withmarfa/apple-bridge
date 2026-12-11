import Foundation
import SQLite3
import Testing

@testable import AppleBridge

@Suite struct NotesWriteTests {
    static let work = "FOLDER-WORK"
    static let other = "FOLDER-OTHER"
    static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    let temporary: TemporaryFolder
    let fixture: NotesFixture
    let fake: FakeNotes
    let limit = OwnListsLimit()
    let workKey: Int64
    let otherKey: Int64

    init() throws {
        temporary = try TemporaryFolder()
        fixture = try NotesFixture(in: temporary)
        try fixture.metadata(store: FakeNotes.store)
        fake = FakeNotes(fixture: fixture)
        workKey = try fake.folder(Self.work, name: "Work")
        otherKey = try fake.folder(Self.other, name: "Other")
        try limit.add(Self.work)
        try limit.add(Self.other)
    }

    private func engine(journal: any CreateJournal = MemoryJournal()) -> NotesWriteEngine {
        let fake = fake
        return NotesWriteEngine(
            reader: fixture.reader(), system: fake.writing, limit: limit, journal: journal,
            record: MemoryShortcutRecord(), settle: Settle(attempts: 3, interval: .zero), now: { Self.now },
            pause: { fake.pause($0) })
    }

    // The engine blocks its thread on the reader, so it runs off Swift's cooperative pool, as on the write queue.
    private func perform(on engine: NotesWriteEngine? = nil, _ command: NotesWriteCommand) async -> WriteAnswer {
        let engine = engine ?? self.engine()
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: engine.perform(command)) }
        }
    }

    private func served(_ answer: WriteAnswer) throws -> NotesNote {
        let value = try #require(answer.body.object?["note"])
        return try JSONDecoder().decode(NotesNote.self, from: Answer.encode(value))
    }

    private func current(_ id: String) async throws -> NotesNote {
        try #require(try await fixture.reader().settledLibrary().notes.first { $0.id == id })
    }

    private func code(_ answer: WriteAnswer) -> String? {
        answer.body.object?["code"]?.string ?? answer.body.object?["reason"]?.string
            ?? answer.body.object?["error"]?.string
    }

    // MARK: Create

    @Test func aMarkdownCreateRunsTheShortcutAndAnswersTheNewNote() async throws {
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "Line **one**", format: .markdown))

        #expect(answer.status == 200)
        #expect(answer.body.object?["made"] == "new")
        #expect(fake.shortcutRuns.count == 1)
        #expect(fake.shortcutRuns.first?["op"] == "create-markdown")
        #expect(fake.shortcutRuns.first?["folder"] == "Work")
        #expect(fake.shortcutRuns.first?["text"] == "# Plan\n\nLine **one**")
        let note = try served(answer)
        #expect(note.title == "Plan")
        #expect(note.folder == Self.work)
        #expect(answer.body.object?["id"] == .string(note.id))
    }

    @Test func aTextCreateSendsTheTitleAsTheFirstLine() async {
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "Line *one*", format: .text))

        #expect(answer.status == 200)
        #expect(fake.shortcutRuns.first?["op"] == "create-text")
        #expect(fake.shortcutRuns.first?["text"] == "Plan\nLine *one*")
    }

    @Test func theSameCreateAgainAnswersTheNoteWithoutRunningTheShortcut() async throws {
        let engine = engine()
        let command = NotesWriteCommand.create(
            request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown)
        let first = await perform(on: engine, command)
        let again = await perform(on: engine, command)

        #expect(again.body.object?["made"] == "already")
        #expect(try served(again).id == served(first).id)
        #expect(fake.shortcutRuns.count == 1)
    }

    @Test func aCreateThatNeverShowsAnswersOutcomeUnknownAndRunsOnce() async {
        fake.ignoresShortcuts = true
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown))

        #expect(answer.status == 504)
        #expect(code(answer) == "outcome_unknown")
        #expect(fake.shortcutRuns.count == 1)
    }

    @Test func aCreateIsRefusedWhenTheTitleIsTakenInAFolderOfThatName() async throws {
        try fake.note("NOTE-1", title: "plan", in: workKey)
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown))

        #expect(answer.status == 422)
        #expect(code(answer) == "title_not_unique")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aCreateIsRefusedWhenAnotherFolderNameHoldsTheFolderName() async throws {
        try fake.folder("FOLDER-WORKS", name: "Old Work")
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown))

        #expect(code(answer) == "folder_name_not_unique")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aCreateOutsideTheLimitIsRefused() async throws {
        try fake.folder("FOLDER-PRIVATE", name: "Private")
        let answer = await perform(
            .create(request: "r1", folder: "FOLDER-PRIVATE", title: "Plan", text: "", format: .markdown))

        #expect(code(answer) == "outside_limit")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aMarkdownTitleWithMarkdownCharactersIsRefused() async {
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "A *bold* plan", text: "", format: .markdown))

        #expect(code(answer) == "invalid_title")
    }

    @Test func aCreateWithoutTheShortcutAnswersShortcutMissing() async {
        fake.installed = []
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown))

        #expect(answer.status == 503)
        #expect(code(answer) == "shortcut_missing")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aWriteWhileNotesIsClosedOpensNotesAndAnswersNotesStarting() async {
        fake.running = false
        let answer = await perform(
            .create(request: "r1", folder: Self.work, title: "Plan", text: "", format: .markdown))

        #expect(code(answer) == "notes_starting")
        #expect(fake.launches == 1)
        #expect(fake.shortcutRuns.isEmpty)
    }

    // MARK: Changes through the shortcut

    @Test func anAppendRunsTheShortcutOnTheNoteAndAnswersTheChangedNote() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let before = try await current("NOTE-1")
        let answer = await perform(
            .append(request: "r1", id: "NOTE-1", etag: before.etag, text: "Added line.", format: .text))

        #expect(answer.status == 200)
        #expect(answer.body.object?["changed"] == true)
        #expect(
            fake.shortcutRuns.first == [
                "op": "append", "title": "Plan", "folder": "Work", "text": "Added line.", "tag": "",
            ])
        #expect(try served(answer).body?.hasSuffix("Added line.") == true)
    }

    @Test func aMarkdownAppendStartsOnANewLine() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let before = try await current("NOTE-1")
        let answer = await perform(
            .append(request: "r1", id: "NOTE-1", etag: before.etag, text: "## Next", format: .markdown))

        #expect(answer.status == 200)
        #expect(fake.shortcutRuns.first?["op"] == "append-markdown")
        #expect(fake.shortcutRuns.first?["text"] == "\n## Next")
    }

    @Test func aPrependReadsTheTextBackAfterTheTitle() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let before = try await current("NOTE-1")
        let answer = await perform(
            .prepend(request: "r1", id: "NOTE-1", etag: before.etag, text: "Top line.", format: .text))

        #expect(answer.status == 200)
        #expect(try served(answer).body?.hasPrefix("Top line.") == true)
    }

    @Test func aChangeThatNeverShowsAnswersOutcomeUnknownAndRunsOnce() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let before = try await current("NOTE-1")
        fake.ignoresShortcuts = true
        let answer = await perform(
            .append(request: "r1", id: "NOTE-1", etag: before.etag, text: "Added line.", format: .text))

        #expect(answer.status == 504)
        #expect(code(answer) == "outcome_unknown")
        #expect(fake.shortcutRuns.count == 1)
    }

    @Test func aStaleEtagIsAConflictAndRunsNothing() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .append(request: "r1", id: "NOTE-1", etag: "stale", text: "Added line.", format: .text))

        #expect(answer.status == 409)
        #expect(try served(answer).id == "NOTE-1")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func theEtagAWriteAnsweredStillHoldsWhenNotesSavesTheSameNoteAgain() async throws {
        let key = try fake.note("NOTE-1", title: "Plan", in: workKey)
        let engine = engine()
        let first = await perform(
            on: engine,
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))
        let answered = try served(first)
        try fixture.edit(key, modified: 800_000_200)
        #expect(try await current("NOTE-1").etag != answered.etag)

        let second = await perform(
            on: engine,
            .append(request: "r2", id: "NOTE-1", etag: answered.etag, text: "Two.", format: .text))

        #expect(second.status == 200)
        #expect(fake.shortcutRuns.count == 2)
    }

    @Test func theEtagAWriteAnsweredIsStaleOnceTheNoteChangesInNotes() async throws {
        let key = try fake.note("NOTE-1", title: "Plan", in: workKey)
        let engine = engine()
        let first = await perform(
            on: engine,
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))
        let answered = try served(first)
        var model = try #require(fake.models[key])
        model.body.append(FakeNotes.Paragraph(text: "Typed in Notes."))
        try fixture.edit(key, modified: 800_000_300, runs: FakeNotes.runs(model))

        let second = await perform(
            on: engine,
            .append(request: "r2", id: "NOTE-1", etag: answered.etag, text: "Two.", format: .text))

        #expect(second.status == 409)
        #expect(fake.shortcutRuns.count == 1)
    }

    @Test func aWriteToANoteNotesJustMadeWaitsUntilShortcutsCanFindIt() async throws {
        try fake.note(
            "NOTE-1", title: "Plan", in: workKey, created: Self.now.timeIntervalSinceReferenceDate - 0.5)
        let answer = await perform(
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))

        #expect(answer.status == 200)
        #expect(fake.pauses == [1.5])
    }

    @Test func aWriteToAnOlderNoteDoesNotWait() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        _ = await perform(
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))

        #expect(fake.pauses.isEmpty)
    }

    @Test func aChangeIsRefusedWhenAnotherNoteInAFolderOfTheSameNameHasTheTitle() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let twin = try fake.folder("FOLDER-TWIN", name: "work")
        try fake.note("NOTE-2", title: "PLAN", in: twin)
        let answer = await perform(
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))

        #expect(code(answer) == "title_not_unique")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aLockedNoteIsRefused() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey, locked: true)
        let answer = await perform(
            .append(
                request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, text: "One.", format: .text))

        #expect(code(answer) == "locked_note")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aChecklistItemIsAddedAndReadBack() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .addChecklistItem(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, item: "Milk"))

        #expect(answer.status == 200)
        #expect(fake.shortcutRuns.first?["op"] == "checklist-add")
        #expect(try served(answer).body?.contains("- [ ] Milk") == true)
    }

    @Test func pinningAPinnedNoteChangesNothing() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey, pinned: true)
        let answer = await perform(
            .pin(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, pinned: true))

        #expect(answer.body.object?["changed"] == false)
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func pinningANoteRunsTheShortcutAndReadsThePinBack() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .pin(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, pinned: true))

        #expect(answer.status == 200)
        #expect(try served(answer).pinned)
    }

    @Test func removingATagTheNoteDoesNotHoldChangesNothing() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .tag(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, name: "work", adds: false))

        #expect(answer.body.object?["changed"] == false)
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aTagWithAHashIsRefused() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .tag(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, name: "#work", adds: true))

        #expect(code(answer) == "invalid_tag")
    }

    // MARK: Changes through AppleScript

    @Test func aMoveRunsTheScriptWithNotesObjectIdentifiers() async throws {
        let key = try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .move(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, folder: Self.other))

        #expect(answer.status == 200)
        #expect(try served(answer).folder == Self.other)
        #expect(fake.scripts.first?.source == NotesScripts.move)
        #expect(
            fake.scripts.first?.arguments == [
                FakeNotes.object("ICNote", key), "Plan", FakeNotes.object("ICFolder", workKey),
                FakeNotes.object("ICFolder", otherKey),
            ])
    }

    @Test func aMoveWithoutControlOfNotesAnswersNotesAutomation() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        fake.automation = .denied
        let answer = await perform(
            .move(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, folder: Self.other))

        #expect(code(answer) == "notes_automation")
        #expect(fake.scripts.isEmpty)
    }

    @Test(arguments: [
        (NotesScripts.Refusal.sharedNote.rawValue, "shared_note"),
        (NotesScripts.Refusal.locked.rawValue, "locked_note"),
        (NotesScripts.Refusal.sharedFolder.rawValue, "shared_folder"),
        (NotesScripts.Refusal.name.rawValue, "conflict"),
        (NotesScripts.notPermitted, "notes_automation"),
        (NotesScripts.noSuchObject, "write_failed"),
    ])
    func aScriptsRefusalIsAnsweredAsWhatItProves(number: Int, expected: String) async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        fake.scriptOutcome = .failed(number)
        let answer = await perform(
            .move(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, folder: Self.other))

        #expect(code(answer) == expected)
    }

    @Test func aScriptThatTimesOutIsReadBackAndAnswersOutcomeUnknownWhenNothingShows() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        fake.scriptOutcome = .timedOut
        let answer = await perform(
            .move(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, folder: Self.other))

        #expect(answer.status == 504)
        #expect(fake.scripts.count == 1)
    }

    @Test func aMoveToAFolderOutsideTheLimitIsRefused() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        try fake.folder("FOLDER-PRIVATE", name: "Private")
        let answer = await perform(
            .move(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag, folder: "FOLDER-PRIVATE"))

        #expect(code(answer) == "outside_limit")
        #expect(fake.scripts.isEmpty)
    }

    @Test func aDeleteMovesTheNoteToItsAccountsRecentlyDeleted() async throws {
        let key = try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(
            .delete(request: "r1", id: "NOTE-1", etag: try await current("NOTE-1").etag))

        #expect(answer == .ok(["deleted": true]))
        #expect(fake.scripts.first?.source == NotesScripts.delete)
        #expect(fake.scripts.first?.arguments.last == FakeNotes.object("ICFolder", 3))
        #expect(fake.models[key]?.folder == 3)
    }

    @Test func aChangeToANoteInRecentlyDeletedIsNotFound() async throws {
        try fake.note("NOTE-1", title: "Plan", in: 3)
        let answer = await perform(
            .append(request: "r1", id: "NOTE-1", etag: "any", text: "One.", format: .text))

        #expect(answer.status == 404)
    }

    @Test func aRestoreMovesTheNoteOutOfRecentlyDeleted() async throws {
        let key = try fake.note("NOTE-1", title: "Plan", in: 3)
        let answer = await perform(.restore(request: "r1", id: "NOTE-1", folder: Self.work))

        #expect(answer.body.object?["restored"] == "now")
        #expect(try served(answer).folder == Self.work)
        #expect(
            fake.scripts.first?.arguments == [
                FakeNotes.object("ICNote", key), "Plan", FakeNotes.object("ICFolder", 3),
                FakeNotes.object("ICFolder", workKey),
            ])
    }

    @Test func restoringANoteThatIsNotDeletedChangesNothing() async throws {
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await perform(.restore(request: "r1", id: "NOTE-1", folder: Self.work))

        #expect(answer.body.object?["restored"] == "already")
        #expect(fake.scripts.isEmpty)
    }

    // MARK: Scripts and shortcut input

    @Test func theScriptsReadANotesContainerBeforeItsIdentifier() async {
        for source in [NotesScripts.move, NotesScripts.delete] {
            #expect(!source.contains("id of container of"))
            #expect(source.contains("set c to container of n"))
        }
    }

    @Test func theShortcutInputIsOneJSONObjectOfStrings() async throws {
        let input = NotesShortcut.input(.appendMarkdown, title: "Plan \"A\"", folder: "Work", text: "Line\nTwo")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String])

        #expect(
            object == [
                "op": "append-markdown", "title": "Plan \"A\"", "folder": "Work", "text": "Line\nTwo", "tag": "",
            ])
    }

    @Test func theShortcutCheckNamesTheActionsShortcutsDoesntOffer() throws {
        let toolKit = try temporary.folder("ToolKit")
        var database: OpaquePointer?
        let path = toolKit.appending(path: "Tools-test.sqlite", directoryHint: .notDirectory).path
        try #require(sqlite3_open(path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        let rows = """
            CREATE TABLE Tools (id TEXT PRIMARY KEY, visibilityFlags INTEGER);
            INSERT INTO Tools VALUES ('is.workflow.actions.appendnote', 7), ('is.workflow.actions.filter.notes', 3);
            """
        try #require(sqlite3_exec(database, rows, nil, nil, nil) == SQLITE_OK)
        let shortcut = toolKit.appending(path: "test.shortcut", directoryHint: .notDirectory)
        let actions = [
            "is.workflow.actions.appendnote", "is.workflow.actions.filter.notes", "is.workflow.actions.conditional",
            "is.workflow.actions.unknown",
        ]
        try PropertyListSerialization.data(
            fromPropertyList: ["WFWorkflowActions": actions.map { ["WFWorkflowActionIdentifier": $0] }],
            format: .binary, options: 0
        ).write(to: shortcut)

        #expect(
            NotesShortcut.actionsNotOffered(inShortcutAt: shortcut, toolKit: toolKit) == [
                "is.workflow.actions.filter.notes", "is.workflow.actions.unknown",
            ])
        #expect(
            NotesShortcut.actionsNotOffered(
                inShortcutAt: shortcut, toolKit: try temporary.folder("Empty")) == nil)
    }

    // MARK: Read-back

    @Test func readBackFindsTheWordsOfMarkdownWithoutItsStyle() async {
        #expect(
            NotesReadBack.words(in: "## A [link](https://example.com) and **bold**", markdown: true)
                == ["a", "link", "and", "bold"])
    }

    // MARK: The route and the status

    private func core(door: Bool = true) throws -> (BridgeCore, BridgeKey, BridgeKey) {
        let home = BridgeHome(folder: try temporary.folder("Home"))
        let approvals = Approvals(home: home)
        let notesKey = try approvals.approve(.appleNotes)
        let remindersKey = try approvals.approve(.appleReminders)
        let core = BridgeCore(
            approvals: approvals, reminders: .fixture(try temporary.folder("Stores")), notes: fixture.reader(),
            messages: AvailabilityMessages(programName: "Test Bridge"),
            notesWrites: door ? NotesWriteDoor(engine: engine(), queue: WriteQueue()) : nil,
            now: { Date(timeIntervalSince1970: TimeInterval(BridgeCoreTests.now)) })
        return (core, notesKey, remindersKey)
    }

    private func post(
        _ target: String, _ fields: [String: JSONValue], to core: BridgeCore, plugin: BridgePlugin, key: BridgeKey
    ) async -> (status: Int, body: JSONValue?) {
        let body = Answer.encode(JSONValue.object(fields))
        let signed = Signed(
            plugin: plugin.rawValue, key: key, method: "POST", target: target, timestamp: BridgeCoreTests.now,
            body: body)
        let answer = await core.answer(
            method: "POST", target: target, authorization: [signed.authorization], body: body)
        return (answer.status, try? JSONDecoder().decode(JSONValue.self, from: answer.body))
    }

    @Test func aCreateThroughTheRouteWritesAndAnswersSigned() async throws {
        let (core, notesKey, _) = try core()
        let answer = await post(
            "/v1/notes/notes",
            [
                "request": "r1", "folder": .string(Self.work), "title": "Plan", "text": "One",
                "format": "markdown",
            ],
            to: core, plugin: .appleNotes, key: notesKey)

        #expect(answer.status == 200)
        #expect(answer.body?.object?["made"] == "new")
        #expect(fake.shortcutRuns.count == 1)
    }

    @Test func theRemindersPluginCantWriteNotes() async throws {
        let (core, _, remindersKey) = try core()
        let answer = await post(
            "/v1/notes/notes", ["request": "r1", "folder": .string(Self.work), "title": "Plan"],
            to: core, plugin: .appleReminders, key: remindersKey)

        #expect(answer.status == 403)
        #expect(answer.body?.object?["error"] == "wrong_app")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func aBridgeWithoutNotesWritingAnswersNotSupported() async throws {
        let (core, notesKey, _) = try core(door: false)
        let answer = await post(
            "/v1/notes/notes", ["request": "r1", "folder": .string(Self.work), "title": "Plan"],
            to: core, plugin: .appleNotes, key: notesKey)

        #expect(answer.status == 503)
        #expect(answer.body?.object?["reason"] == "not_supported")
    }

    @Test func aRouteWithoutAnEtagIsAnInvalidRequest() async throws {
        let (core, notesKey, _) = try core()
        try fake.note("NOTE-1", title: "Plan", in: workKey)
        let answer = await post(
            "/v1/notes/notes/NOTE-1/append", ["request": "r1", "text": "One"], to: core, plugin: .appleNotes,
            key: notesKey)

        #expect(answer.status == 422)
        #expect(answer.body?.object?["code"] == "invalid_request")
        #expect(fake.shortcutRuns.isEmpty)
    }

    @Test func theNotesStatusReportsTheShortcutControlAndLimit() async throws {
        let (core, _, _) = try core()
        fake.installed = []
        fake.automation = .denied
        let status = await core.status(for: .notes)

        #expect(status.shortcut == AppStatus.Shortcut(name: NotesShortcut.name, installed: false, hasRun: false))
        #expect(status.permissions.automation == .denied)
        #expect(status.capabilities == ["write": false, "move": false])
        #expect(status.writeLimit?.folders == [Self.other, Self.work].sorted())
    }

    @Test func theNotesStatusTurnsWritesOnWithTheShortcutAndControl() async throws {
        let (core, _, _) = try core()
        let status = await core.status(for: .notes)

        #expect(status.shortcut?.installed == true)
        #expect(status.capabilities == ["write": true, "move": true])
    }

    // MARK: The self-test

    private func selfTest() async -> SelfTestReport {
        let engine = engine()
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var test = NotesSelfTest(engine: engine)
                continuation.resume(returning: test.run(request: "self-test"))
            }
        }
    }

    @Test func theSelfTestWritesOnlyInTheFoldersItMakesAndDeletesThem() async throws {
        let report = await selfTest()
        let made = Set(fake.shortcutRuns.compactMap { $0["folder"] })

        #expect(!made.isEmpty)
        #expect(made.allSatisfy { $0.hasPrefix(NotesSelfTest.folderPrefix) })
        #expect(!fake.shortcutRuns.contains { $0["folder"] == "Work" || $0["folder"] == "Other" })
        #expect(report.checks.first { $0.name == "Delete the test's notes and folders" }?.passed == true)
        let library = try await fixture.reader().settledLibrary()
        #expect(!library.folders.contains { $0.name.hasPrefix(NotesSelfTest.folderPrefix) })
        #expect(!library.notes.contains { $0.title.hasPrefix("Self-test") })
    }

    @Test func theSelfTestStopsBeforeWritingWithoutTheShortcut() async {
        fake.installed = []
        let report = await selfTest()

        #expect(!report.passed)
        #expect(report.checks.map(\.name) == ["The shortcut \(NotesShortcut.name) is in Shortcuts"])
        #expect(fake.scripts.isEmpty)
        #expect(fake.shortcutRuns.isEmpty)
    }
}
