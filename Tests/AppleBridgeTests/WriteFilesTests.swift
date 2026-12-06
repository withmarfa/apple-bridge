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

    @Test func theJournalFindsACreateByItsRequestAndKind() throws {
        let journal = WriteJournal(home: home)
        #expect(try journal.identifier(for: "c-1", kind: .reminder) == nil)
        try journal.record("c-1", kind: .reminder, identifier: Self.first)
        try journal.record("c-1", kind: .list, identifier: Self.second)
        #expect(try journal.identifier(for: "c-1", kind: .reminder) == Self.first)
        #expect(try journal.identifier(for: "c-1", kind: .list) == Self.second)
        #expect(mode(home.journalFile) == 0o600)
    }

    @Test func theJournalIsBoundedByCountOldestFirst() throws {
        let journal = WriteJournal(home: home, capacity: 3)
        for index in 0..<5 { try journal.record("c-\(index)", kind: .reminder, identifier: UUID().uuidString) }
        #expect(try journal.identifier(for: "c-1", kind: .reminder) == nil)
        #expect(try journal.identifier(for: "c-2", kind: .reminder) != nil)
        #expect(try journal.identifier(for: "c-4", kind: .reminder) != nil)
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
        #expect(object["creates"]?.first.map { Set($0.keys) } == ["at", "id", "kind", "request"])
    }

    @Test func anUnreadableJournalIsNeverReadAsEmpty() throws {
        try home.prepare()
        try home.writeAtomically(Data("not json".utf8), to: home.journalFile)
        #expect(throws: (any Error).self) { try WriteJournal(home: home).identifier(for: "c-1", kind: .reminder) }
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
        #expect(await run("limit", "apple-notes", "--clear").0 == .usage)
        #expect(await run("limit", "apple-reminders", "--lists").0 == .usage)
        #expect(await run("limit", "apple-reminders", "--clear", Self.first).0 == .usage)
        #expect(try WriteLimits(home: home).lists(for: .appleReminders) == nil)
    }

    @Test func theSelfTestRequestIsTakenOnceAndItsReportFound() throws {
        let request = try SelfTestFiles.ask(home: home)
        #expect(mode(home.selfTestRequestFile) == 0o600)
        #expect(SelfTestFiles.take(home: home) == request)
        #expect(SelfTestFiles.take(home: home) == nil)
        let report = SelfTestReport(
            request: request, passed: true, checks: [.init(name: "Create a list", passed: true, detail: "")],
            system: "macOS 27.0.1", finishedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try SelfTestFiles.write(report, home: home)
        #expect(SelfTestFiles.report(home: home, request: request) == report)
        #expect(SelfTestFiles.report(home: home, request: "another") == nil)
    }
}
