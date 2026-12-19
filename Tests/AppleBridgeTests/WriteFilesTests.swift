import AppleBridgeControl
import Darwin
import Foundation
import Testing

@testable import AppleBridge
@testable import AppleBridgeCLI

@Suite struct WriteFilesTests {
    let temporary: TemporaryFolder
    let home: BridgeHome
    static let first = "6A2C9E4F-1B3D-4C5E-8F7A-9B0C1D2E3F4A"
    static let second = "B7D1A2C3-4E5F-4A6B-8C7D-0E1F2A3B4C5D"

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: temporary.url.appending(path: "Home", directoryHint: .isDirectory))
    }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        stat(url.path, &info)
        return info.st_mode & 0o777
    }

    static let recorded = Date(timeIntervalSince1970: 1_900_000_000)
    static let saved = Date(timeIntervalSince1970: 1_900_000_002)

    @Test func theJournalFindsACreateByItsRequestAndKind() throws {
        let journal = WriteJournal(home: home)
        #expect(try journal.entry(for: "c-1", kind: .reminder) == nil)
        try journal.record("c-1", kind: .reminder, identifier: Self.first, at: Self.recorded)
        try journal.record("c-1", kind: .list, identifier: Self.second, at: Self.recorded)
        #expect(try journal.entry(for: "c-1", kind: .reminder) == JournalEntry(id: Self.first, saved: nil))
        #expect(try journal.entry(for: "c-1", kind: .list) == JournalEntry(id: Self.second, saved: nil))
        #expect(mode(home.journalFile) == 0o600)
    }

    @Test func theJournalKeepsWhenASaveReturnedUnderTheIdentifierItGave() throws {
        let journal = WriteJournal(home: home)
        try journal.record("c-1", kind: .reminder, identifier: Self.first, at: Self.recorded)
        try journal.recordSaved("c-1", kind: .reminder, identifier: Self.second, at: Self.saved)
        #expect(try journal.entry(for: "c-1", kind: .reminder) == JournalEntry(id: Self.second, saved: Self.saved))
        let text = try String(contentsOf: home.journalFile, encoding: .utf8)
        #expect(
            text == """
                {"creates":[{"at":"2030-03-17T17:46:40Z","id":"\(Self.second)","kind":"reminder",\
                "request":"c-1","saved":"2030-03-17T17:46:42Z"}]}
                """)
    }

    @Test func aCreateWhoseSaveHasNotReturnedIsWrittenAsNotSaved() throws {
        try WriteJournal(home: home).record("c-1", kind: .list, identifier: Self.first, at: Self.recorded)
        let text = try String(contentsOf: home.journalFile, encoding: .utf8)
        #expect(text.contains(#""saved":null"#))
    }

    @Test func aJournalEntryWithoutItsSaveIsNotTheJSONTheBridgeWrites() throws {
        try home.prepare()
        let entry = #"{"creates":[{"at":"2030-03-17T17:46:40Z","id":"x","kind":"reminder","request":"c-1"}]}"#
        try home.writeAtomically(Data(entry.utf8), to: home.journalFile)
        #expect(throws: (any Error).self) { try WriteJournal(home: home).entry(for: "c-1", kind: .reminder) }
    }

    @Test func theJournalIsBoundedByCountOldestFirst() throws {
        let journal = WriteJournal(home: home, capacity: 3)
        for index in 0..<5 {
            try journal.record("c-\(index)", kind: .reminder, identifier: UUID().uuidString, at: Self.recorded)
        }
        try journal.recordSaved("c-4", kind: .reminder, identifier: Self.first, at: Self.saved)
        #expect(try journal.entry(for: "c-1", kind: .reminder) == nil)
        #expect(try journal.entry(for: "c-2", kind: .reminder) != nil)
        #expect(try journal.entry(for: "c-4", kind: .reminder)?.saved == Self.saved)
    }

    @Test func theJournalHoldsIdentifiersOnly() throws {
        let door = DoorUnderTest()
        var engine = door.engine
        engine = WriteEngine(
            store: engine.store, basic: engine.basic, rich: engine.rich, gate: engine.gate, limit: engine.limit,
            journal: WriteJournal(home: home), messages: engine.messages, access: engine.access, settle: engine.settle)
        let body = Answer.encode(
            JSONValue.object([
                "request": "c-1", "title": "A secret title", "notes": "A secret note", "tags": ["secrettag"],
                "url": "https://example.com/secret",
            ]))
        #expect(engine.perform(try WriteRoute.createReminder.command(from: body)).status == 200)
        let text = try String(contentsOf: home.journalFile, encoding: .utf8)
        #expect(!text.contains("secret"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: [[String: Any]]])
        #expect(object["creates"]?.first.map { Set($0.keys) } == ["at", "id", "kind", "request", "saved"])
    }

    @Test func anUnreadableJournalIsNeverReadAsEmpty() throws {
        try home.prepare()
        try home.writeAtomically(Data("not json".utf8), to: home.journalFile)
        #expect(throws: (any Error).self) { try WriteJournal(home: home).entry(for: "c-1", kind: .reminder) }
    }

    @Test func theLimitIsSetLiftedAndJoinedByAListThePluginMakes() throws {
        let limits = WriteLimits(home: home)
        #expect(try limits.lists(for: .appleReminders) == nil)
        try limits.add(Self.first, for: .appleReminders)
        #expect(try limits.lists(for: .appleReminders) == nil)
        try limits.set([Self.first], for: .appleReminders)
        try limits.add(Self.second, for: .appleReminders)
        #expect(try limits.lists(for: .appleReminders) == [Self.first, Self.second])
        #expect(mode(home.limitsFile) == 0o600)
        try limits.set(nil, for: .appleReminders)
        #expect(try limits.lists(for: .appleReminders) == nil)
    }

    @Test func anInvalidLimitFileRefusesRatherThanLiftingTheLimit() throws {
        try home.prepare()
        try home.writeAtomically(Data(#"{"limits":{"apple-reminders":["lower-case"]}}"#.utf8), to: home.limitsFile)
        #expect(throws: (any Error).self) { try WriteLimits(home: home).lists(for: .appleReminders) }
    }

    private func run(_ arguments: String...) async -> (BridgeTool.Exit, Captured) {
        let captured = Captured()
        let exit = await captured.tool(home: home.folder).run(arguments)
        return (exit, captured)
    }

    @Test func theLimitCommandSetsShowsAndClears() async throws {
        #expect(await run("limit", "apple-reminders", "--lists", Self.second, Self.first).0 == .success)
        let (shown, captured) = await run("limit", "apple-reminders")
        #expect(shown == .success)
        #expect(captured.output == "\(Self.first)\n\(Self.second)\n")
        #expect(await run("limit", "apple-reminders", "--clear").0 == .success)
        #expect(try WriteLimits(home: home).lists(for: .appleReminders) == nil)
    }

    @Test func theLimitCommandRefusesWhatItCannotUse() async throws {
        #expect(await run("limit", "apple-reminders", "--lists", "not-a-list").0 == .usage)
        #expect(await run("limit", "apple-voice-memos", "--clear").0 == .usage)
        #expect(await run("limit", "apple-notes", "--lists", Self.first).0 == .usage)
        #expect(await run("limit", "apple-notes", "--folders", "Trash/Folder").0 == .usage)
        #expect(await run("limit", "apple-reminders", "--folders", Self.first).0 == .usage)
        #expect(await run("limit", "apple-reminders", "--lists").0 == .usage)
        #expect(await run("limit", "apple-reminders", "--clear", Self.first).0 == .usage)
        #expect(try WriteLimits(home: home).lists(for: .appleReminders) == nil)
        #expect(try WriteLimits(home: home).lists(for: .appleNotes) == nil)
    }

    @Test func theLimitCommandTakesNotesFolders() async throws {
        #expect(await run("limit", "apple-notes", "--folders", "DefaultFolder-CloudKit", Self.first).0 == .success)
        #expect(try WriteLimits(home: home).lists(for: .appleNotes) == ["DefaultFolder-CloudKit", Self.first])
        #expect(try WriteLimits(home: home).lists(for: .appleReminders) == nil)
        #expect(await run("limit", "apple-notes", "--clear").0 == .success)
        #expect(try WriteLimits(home: home).lists(for: .appleNotes) == nil)
    }

    @Test func aNotesLimitFileHoldsNotesFolderIdentifiers() throws {
        try home.prepare()
        try home.writeAtomically(
            Data(#"{"limits":{"apple-notes":["DefaultFolder-CloudKit"]}}"#.utf8), to: home.limitsFile)
        #expect(try WriteLimits(home: home).lists(for: .appleNotes) == ["DefaultFolder-CloudKit"])
        try home.writeAtomically(
            Data(#"{"limits":{"apple-reminders":["DefaultFolder-CloudKit"]}}"#.utf8), to: home.limitsFile)
        #expect(throws: (any Error).self) { try WriteLimits(home: home).lists(for: .appleReminders) }
    }

    @Test func theSelfTestRequestIsTakenOnceAndItsReportFound() throws {
        let request = try SelfTestFiles.ask(home: home, app: .notes)
        #expect(mode(home.selfTestRequestFile) == 0o600)
        let taken = SelfTestFiles.take(home: home)
        #expect(taken?.request == request)
        #expect(taken?.app == .notes)
        #expect(SelfTestFiles.take(home: home) == nil)
        let report = SelfTestReport(
            request: request, passed: true, checks: [.init(name: "Create a list", passed: true, detail: "")],
            system: "macOS 27.0.1", finishedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try SelfTestFiles.write(report, home: home)
        #expect(SelfTestFiles.report(home: home, request: request) == report)
        #expect(SelfTestFiles.report(home: home, request: "another") == nil)
    }
}
