import AppleBridgeControl
import Foundation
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
        #expect(try folderEntries() == [".lock", "plugins.json"])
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
        #expect(try folderEntries() == [".lock", "plugins.json"])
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
        #"{"plugins":{"apple-calendar":{"key":"mab1_AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8","approvedAt":"2026-12-05T00:00:00Z"}}}"#,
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
