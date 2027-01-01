import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct BridgeFilesTests {
    let temporary: TemporaryFolder
    let home: BridgeHome

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: temporary.url.appending(path: "Nested/Apple Bridge", directoryHint: .isDirectory))
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw FixtureError("stat failed") }
        return info.st_mode & 0o777
    }

    private func folderEntries() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: home.folder.path).sorted()
    }

    @Test func approvingMakesAPrivateFolderAndFile() throws {
        let key = try Approvals(home: home).approve(.appleReminders)

        #expect(try mode(home.folder) == 0o700)
        #expect(try mode(home.approvalsFile) == 0o600)
        #expect(try Approvals(home: home).load()[.appleReminders]?.key == key)
        #expect(try folderEntries() == [".approve-apple-reminders", ".lock", "plugins.json"])
    }

    @Test func anExistingLooseFolderIsMadePrivate() throws {
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        chmod(home.folder.path, 0o755)

        try BridgeSettings(port: 50_000).save(to: home)

        #expect(try mode(home.folder) == 0o700)
        #expect(try mode(home.settingsFile) == 0o600)
    }

    @Test func approvingAgainRotatesTheKeyAndKeepsOthers() throws {
        let approvals = Approvals(home: home)
        let first = try approvals.approve(.appleReminders)
        let notes = try approvals.approve(.appleNotes)
        let second = try approvals.approve(.appleReminders)

        let loaded = try approvals.load()
        #expect(first != second)
        #expect(loaded[.appleReminders]?.key == second)
        #expect(loaded[.appleNotes]?.key == notes)
        #expect(try folderEntries() == [".approve-apple-notes", ".approve-apple-reminders", ".lock", "plugins.json"])
    }

    @Test func aNewKeyIsInForceOnlyOnceMarfaHasStoredIt() async throws {
        struct Refused: Error {}
        let approvals = Approvals(home: home)
        let old = try approvals.approve(.appleReminders)
        let before = try Data(contentsOf: home.approvalsFile)

        await #expect(throws: Refused.self) { try await approvals.approve(.appleReminders) { _ in throw Refused() } }

        #expect(try Data(contentsOf: home.approvalsFile) == before)

        var stored: BridgeKey?
        var inForceWhileStoring: BridgeKey?
        try await approvals.approve(.appleReminders) { key in
            inForceWhileStoring = try approvals.load()[.appleReminders]?.key
            stored = key
        }

        #expect(inForceWhileStoring == old)

        let now = try approvals.load()[.appleReminders]?.key
        #expect(now != nil && now == stored)
        #expect(now != old)
    }

    @Test func overlappingApprovalsLeaveMarfaWithTheKeyTheBridgeHolds() async throws {
        let approvals = Approvals(home: home)
        let marfa = Mutex<BridgeKey?>(nil)
        let (storing, inStore) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let first = Task {
            try await approvals.approve(.appleNotes) { key in
                marfa.withLock { $0 = key }
                inStore.yield()
                for await _ in released { break }
            }
        }
        for await _ in storing { break }
        let second = Task {
            try await approvals.approve(.appleNotes) { key in marfa.withLock { $0 = key } }
        }
        try await Task.sleep(for: .milliseconds(200))
        release.yield()
        try await first.value
        try await second.value

        #expect(try approvals.load()[.appleNotes]?.key == marfa.withLock(\.self))
    }

    @Test func aCarrierFindsTheHelperWhoseExecutableIsTheBridge() throws {
        let carrier = temporary.url.appending(path: "Carrier.app", directoryHint: .isDirectory)
        let helpers = carrier.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        let other = try HelperFixture.write(at: helpers.appending(path: "Another Helper.app"), contents: "0")
        try FileManager.default.moveItem(
            at: other.executable, to: other.executable.deletingLastPathComponent().appending(path: "another"))
        let info = helpers.appending(path: "Another Helper.app/Contents/Info.plist")
        try Data(
            try String(contentsOf: info, encoding: .utf8).replacingOccurrences(of: ">apple-bridge<", with: ">another<")
                .utf8
        )
        .write(to: info)
        let bundle = try #require(Bundle(url: carrier))
        #expect(BridgeProgram.carried(by: bundle) == nil)

        let helper = try HelperFixture.write(at: helpers.appending(path: "Marfa Apple Bridge.app"), contents: "1")

        #expect(BridgeProgram.carried(by: bundle) == helper)
        #expect(helper.displayName == "Marfa Apple Bridge")
        chmod(helper.executable.path, 0o644)
        #expect(BridgeProgram(helperAt: helpers.appending(path: "Marfa Apple Bridge.app")) == nil)
    }

    @Test func aBridgeRunOutsideAnAppIsItsBareExecutable() {
        let program = BridgeProgram.running()

        #expect(program.bundle == nil)
        #expect(FileManager.default.isExecutableFile(atPath: program.executable.path))
    }

    @Test func aWriteReplacesTheFileWholeByRenaming() throws {
        let approvals = Approvals(home: home)
        _ = try approvals.approve(.appleReminders)
        var before = stat()
        lstat(home.approvalsFile.path, &before)

        _ = try approvals.approve(.appleNotes)

        var after = stat()
        lstat(home.approvalsFile.path, &after)
        #expect(before.st_ino != after.st_ino)
        #expect(try mode(home.approvalsFile) == 0o600)
    }

    @Test func revokingRemovesOnlyThatKey() throws {
        let approvals = Approvals(home: home)
        _ = try approvals.approve(.appleReminders)
        _ = try approvals.approve(.appleNotes)

        #expect(try approvals.revoke(.appleReminders))
        #expect(try !approvals.revoke(.appleReminders))
        #expect(try approvals.load().keys.sorted { $0.rawValue < $1.rawValue } == [.appleNotes])
    }

    @Test(arguments: [
        "{ not json",
        #"{"plugins":{"apple-reminders":{"key":"short","approvedAt":"2026-12-05T00:00:00Z"}}}"#,
        #"{"plugins":{"apple-reminders":{"key":"mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"}}}"#,
        #"{"plugins":[]}"#,
        "",
    ])
    func anInvalidApprovalsFileIsAnErrorAndIsNeverOverwritten(contents: String) throws {
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: home.approvalsFile)
        chmod(home.approvalsFile.path, 0o600)
        let approvals = Approvals(home: home)

        #expect(throws: BridgeFileError.self) { try approvals.load() }
        #expect(throws: BridgeFileError.self) { try approvals.approve(.appleReminders) }
        #expect(throws: BridgeFileError.self) { try approvals.revoke(.appleReminders) }
        #expect(try Data(contentsOf: home.approvalsFile) == Data(contents.utf8))
    }

    @Test func whatANewerVersionWroteSurvivesEveryChange() throws {
        let calendar = #""apple-calendar":{"key":"another form","scopes":["a",1,1.5,true,null]}"#
        let approvedAt = #""approvedAt":"2026-12-05T00:00:00Z""#
        let key = "mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        try home.prepare()
        try home.writeAtomically(
            Data(
                #"{"format":2,"plugins":{\#(calendar),"apple-notes":{"key":"\#(key)",\#(approvedAt),"note":"x"}}}"#.utf8
            ),
            to: home.approvalsFile)
        let approvals = Approvals(home: home)
        func held() throws -> [String: Any] { try #require(try home.object(in: home.approvalsFile)) }
        func newer(_ object: [String: Any]) -> NSDictionary? {
            (object["plugins"] as? [String: Any])?["apple-calendar"] as? NSDictionary
        }
        let before = try #require(newer(try held()))

        #expect(try approvals.load().keys.map(\.rawValue) == ["apple-notes"])
        _ = try approvals.approve(.appleReminders)
        _ = try approvals.approve(.appleNotes)
        #expect(try approvals.revoke(.appleReminders))

        let after = try held()
        #expect(newer(after) == before)
        #expect(after["format"] as? Int == 2)
        let notes = (after["plugins"] as? [String: Any])?["apple-notes"] as? [String: Any]
        #expect(notes?["note"] as? String == "x")
        #expect(try approvals.load()[.appleNotes]?.key.text == notes?["key"] as? String)
        #expect(notes?["key"] as? String != key)
    }

    @Test func aLimitAndASettingANewerVersionWroteSurviveAChange() throws {
        try home.prepare()
        try home.writeAtomically(
            Data(#"{"limits":{"apple-calendar":{"calendars":["x"]}}}"#.utf8), to: home.limitsFile)
        try home.writeAtomically(Data(#"{"port":50000,"host":"x"}"#.utf8), to: home.settingsFile)

        try WriteLimits(home: home).set([], for: .appleReminders)
        try BridgeSettings(port: 50_001).save(to: home)

        #expect(try WriteLimits(home: home).lists(for: .appleReminders) == [])
        let limits = try home.object(in: home.limitsFile)?["limits"] as? [String: Any]
        #expect(limits?["apple-calendar"] as? [String: [String]] == ["calendars": ["x"]])
        #expect(try home.object(in: home.settingsFile) as? NSDictionary == ["port": 50_001, "host": "x"])
    }

    @Test func aFileOthersCanReadIsRefused() throws {
        _ = try Approvals(home: home).approve(.appleReminders)
        chmod(home.approvalsFile.path, 0o640)

        #expect(throws: BridgeFileError.self) { try Approvals(home: home).load() }
    }

    @Test func aSymbolicLinkIsRefused() throws {
        try FileManager.default.createDirectory(at: home.folder, withIntermediateDirectories: true)
        let target = temporary.url.appending(path: "elsewhere.json")
        try Data(#"{"plugins":{}}"#.utf8).write(to: target)
        chmod(target.path, 0o600)
        try FileManager.default.createSymbolicLink(at: home.approvalsFile, withDestinationURL: target)

        #expect(throws: BridgeFileError.self) { try Approvals(home: home).load() }
    }

    @Test func noFileMeansNoApprovalsAndTheDefaultPort() throws {
        #expect(try Approvals(home: home).load().isEmpty)
        #expect(try BridgeSettings.load(from: home) == BridgeSettings(port: 47_219))
        #expect(!FileManager.default.fileExists(atPath: home.folder.path))
    }

    @Test func thePortIsSavedAndChecked() throws {
        try BridgeSettings(port: 50_001).save(to: home)
        #expect(try BridgeSettings.load(from: home).port == 50_001)

        for port in [0, 80, 1023, 65_536] {
            #expect(throws: BridgeFileError.self) { try BridgeSettings(port: port).save(to: home) }
        }
        try Data(#"{"port":80}"#.utf8).write(to: home.settingsFile)
        chmod(home.settingsFile.path, 0o600)
        #expect(throws: BridgeFileError.self) { try BridgeSettings.load(from: home) }
    }

    @Test func theHomeComesFromTheEnvironmentWhenSet() {
        let folder = temporary.url.path
        #expect(BridgeHome.resolve(environment: ["APPLE_BRIDGE_HOME": folder]).folder.path == folder)
        let standard = BridgeHome.resolve(environment: [:]).folder.path
        #expect(standard.hasSuffix("/Library/Application Support/WithMarfa/Apple Bridge"))
        #expect(BridgeHome.resolve(environment: ["APPLE_BRIDGE_HOME": ""]).folder.path == standard)
    }
}
