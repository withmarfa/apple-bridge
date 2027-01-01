import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

final class Captured: Sendable {
    private let state = Mutex<(output: String, errors: String)>(("", ""))

    var output: String { state.withLock { $0.output } }
    var errors: String { state.withLock { $0.errors } }

    // Reaches neither launchd nor the Mac's permissions.
    func tool(home: URL, launchd: FakeLaunchd? = nil) -> BridgeTool {
        var tool = BridgeTool(
            environment: [BridgeHome.environmentVariable: home.path],
            output: { text in self.state.withLock { $0.output += text } },
            errors: { text in self.state.withLock { $0.errors += text } })
        let launchd = launchd ?? FakeLaunchd(home: BridgeHome(folder: home), root: home.deletingLastPathComponent())
        tool.serviceSystem = launchd.system
        tool.host = FakeHost().system
        return tool
    }
}

@Suite struct BridgeToolTests {
    let temporary: TemporaryFolder
    let home: URL

    init() throws {
        temporary = try TemporaryFolder()
        home = temporary.url.appending(path: "Home", directoryHint: .isDirectory)
    }

    private func run(_ arguments: String..., launchd: FakeLaunchd? = nil) async -> (BridgeTool.Exit, Captured) {
        let captured = Captured()
        let exit = await captured.tool(home: home, launchd: launchd).run(arguments)
        return (exit, captured)
    }

    @Test func approvePrintsOnlyTheKeyOnStandardOutput() async throws {
        let (exit, captured) = await run("approve", "apple-reminders")

        #expect(exit == .success)
        let lines = captured.output.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 2 && lines[1].isEmpty)
        let key = try #require(BridgeKey(text: String(lines[0])))
        #expect(try Approvals(home: BridgeHome(folder: home)).load()[.appleReminders]?.key == key)
        #expect(captured.errors.contains("Approved apple-reminders"))
        #expect(!captured.errors.contains(key.text))
    }

    @Test func anUnknownPluginIsAUsageError() async throws {
        let (exit, captured) = await run("approve", "apple-calendar")

        #expect(exit == .usage)
        #expect(captured.output.isEmpty)
        #expect(captured.errors.contains("apple-reminders, apple-notes, apple-voice-memos"))
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test func revokeAndPlugins() async throws {
        _ = await run("approve", "apple-notes")

        let (listed, before) = await run("plugins")
        #expect(listed == .success)
        #expect(before.output.contains("apple-notes\tNotes\tapproved "))
        #expect(before.output.contains("apple-reminders\tReminders\tnot approved"))

        let (revoked, revoking) = await run("revoke", "apple-notes")
        #expect(revoked == .success)
        #expect(revoking.output.isEmpty)
        #expect(revoking.errors.contains("Revoked apple-notes"))
        let (_, again) = await run("revoke", "apple-notes")
        #expect(again.errors.contains("was not approved"))

        let (_, after) = await run("plugins")
        #expect(after.output.contains("apple-notes\tNotes\tnot approved"))
    }

    @Test func acceptMusicForgetsTheLibrarysSize() async throws {
        let bridgeHome = BridgeHome(folder: home)
        try MusicBaselineFile(home: bridgeHome).save(MusicBaseline(songs: 1000, cloud: 900))

        let (exit, captured) = await run("accept", "music")

        #expect(exit == .success && captured.output.isEmpty)
        #expect(captured.errors.contains("next read"))
        #expect(try MusicBaselineFile(home: bridgeHome).load() == nil)
        #expect(await run("accept", "music").0 == .success, "nothing to forget")
        #expect(await run("accept", "notes").0 == .usage)
    }

    @Test func portShowsAndSets() async throws {
        let (_, standard) = await run("port")
        #expect(standard.output == "47219\n")

        let (set, _) = await run("port", "50123")
        #expect(set == .success)
        let (_, changed) = await run("port")
        #expect(changed.output == "50123\n")

        for bad in ["80", "65536", "port", "-1"] {
            let (exit, captured) = await run("port", bad)
            #expect(exit == .usage)
            #expect(captured.errors.contains("1024 to 65535"))
        }
    }

    @Test func aBrokenApprovalsFileIsNamedNotOverwritten() async throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let file = home.appending(path: "plugins.json")
        try Data("{ broken".utf8).write(to: file)
        chmod(file.path, 0o600)

        let (exit, captured) = await run("approve", "apple-reminders")

        #expect(exit == .failure)
        #expect(captured.output.isEmpty)
        #expect(captured.errors.contains(file.path))
        #expect(try Data(contentsOf: file) == Data("{ broken".utf8))
    }

    @Test func usageErrors() async {
        for arguments in [[], ["approve"], ["approve", "a", "b"], ["port", "1", "2"], ["launch"]] {
            let captured = Captured()
            let exit = await captured.tool(home: home).run(arguments)
            #expect(exit == .usage, "\(arguments)")
            #expect(captured.errors.hasPrefix("usage: apple-bridge"))
            #expect(captured.output.isEmpty)
        }
        let (help, captured) = await run("help")
        #expect(help == .success)
        #expect(captured.output.hasPrefix("usage: apple-bridge"))
    }

    @Test func statusWithNoBridgeRunning() async throws {
        let port = try await Self.freePort()
        _ = await run("port", "\(port)")
        _ = await run("approve", "apple-reminders")

        let (exit, captured) = await run("status")

        #expect(exit == .failure)
        #expect(captured.output.contains("Folder: \(home.path)"))
        #expect(captured.output.contains("Port: \(port)"))
        #expect(captured.output.contains("Approved plugins: apple-reminders"))
        #expect(captured.output.contains("Bridge: not running\n"))
    }

    private func json(_ launchd: FakeLaunchd) async throws -> NSDictionary {
        let (exit, captured) = await run("status", "--json", launchd: launchd)
        #expect(exit == .success)
        #expect(captured.errors.isEmpty)
        return try #require(try JSONSerialization.jsonObject(with: Data(captured.output.utf8)) as? NSDictionary)
    }

    @Test func statusAsJSONSaysWhereTheBridgeStandsOnOrOff() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)

        let nothing = try await json(launchd)
        #expect(nothing["service"] as? String == "off" && nothing["running"] as? Bool == false)
        #expect(nothing["installed"] == nil && nothing["server"] == nil)
        #expect(!FileManager.default.fileExists(atPath: home.path))

        let helper = try HelperFixture.write(at: temporary.url.appending(path: "Bridge.app"), contents: "7")
        try await BridgeService(home: BridgeHome(folder: home), system: launchd.system).turnOn(helper)
        _ = await run("approve", "apple-notes")
        let on = try await json(launchd)

        #expect(
            on["installed"] as? [String: String] == [
                "version": "1.0", "build": "7", "path": BridgeHome(folder: home).installedProgram.path,
            ])
        #expect(on["service"] as? String == "on" && on["running"] as? Bool == true)
        #expect(on["server"] as? NSDictionary == ["state": "running", "port": 54321])
        #expect(on["port"] as? Int == 47219)
        let permissions = try #require(on["permissions"] as? [[String: String]])
        #expect(permissions.map { $0["name"] } == BridgePermission.allCases.map(\.rawValue))
        #expect(permissions.allSatisfy { $0["state"] == "unknown" })
        // The test program carries no shortcut.
        #expect(permissions.filter { $0["allowURL"] == nil }.map { $0["name"] } == ["notes-shortcut"])
        let plugins = try #require(on["plugins"] as? [[String: Any]])
        let notes = try #require(plugins.first { $0["name"] as? String == "apple-notes" })
        #expect(notes["approved"] as? Bool == true && notes["approvedAt"] != nil)
        #expect(notes["readNeeds"] as? [String] == ["full-disk-access"])
        #expect(notes["changeNeeds"] as? [String] == ["notes-shortcut", "notes"])
        #expect(plugins.count { $0["approved"] as? Bool == true } == 1)
    }

    @Test func aServerStateOfANewerBridgeIsUnknownAndTheRestStays() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let helper = try HelperFixture.write(at: temporary.url.appending(path: "Bridge.app"), contents: "7")
        let bridgeHome = BridgeHome(folder: home)
        try await BridgeService(home: bridgeHome, system: launchd.system).turnOn(helper)
        var newer = try #require(try bridgeHome.object(in: bridgeHome.statusFile))
        newer["server"] = ["paused": [String: String]()]
        newer["permissions"] = ["reminders": "granted"]
        try bridgeHome.store(newer, in: bridgeHome.statusFile)

        let status = try await json(launchd)

        #expect(status["running"] as? Bool == true)
        #expect(status["server"] as? NSDictionary == ["state": "unknown"])
        let permissions = try #require(status["permissions"] as? [[String: String]])
        #expect(permissions.first { $0["name"] == "reminders" }?["state"] == "granted")
        let (exit, captured) = await run("status", launchd: launchd)
        #expect(exit == .failure && captured.output.contains("Bridge: running, in a state this version doesn't know\n"))
    }

    @Test func statusAsJSONReportsAFileItCantRead() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        try BridgeHome(folder: home).writeAtomically(Data("{".utf8), to: BridgeHome(folder: home).approvalsFile)

        let status = try await json(launchd)

        let problems = try #require(status["problems"] as? [String])
        #expect(problems.count == 1 && problems[0].contains("plugins.json"))
        #expect(try #require(status["plugins"] as? [[String: Any]]).allSatisfy { $0["approved"] == nil })
    }

    @Test func installingFromTheAppExitsByWhatHappened() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let app = temporary.url.appending(path: "Download.app", directoryHint: .isDirectory)
        func install(_ contents: String, team: String = "EXAMPLE123") async throws -> (BridgeTool.Exit, Captured) {
            let captured = Captured()
            var tool = captured.tool(home: home, launchd: launchd)
            tool.program = try HelperFixture.write(at: app, contents: contents, team: team)
            return (await tool.run(["install"]), captured)
        }

        #expect(await run("install", launchd: launchd).0 == .failure, "not run from the app")
        launchd.takesFirst(from: "EXAMPLE123")
        #expect(try await install("2", team: "OTHER45678").0 == .refused)
        #expect(try await install("2").0 == .success)
        let (older, kept) = try await install("1")
        #expect(older == .success && kept.errors.contains("is newer than this one"))
        #expect(!launchd.commands.contains("bootstrap"))

        let service = BridgeService(home: BridgeHome(folder: home), system: launchd.system)
        try await service.turnOn(try #require(service.installedCopy))
        launchd.breaks("3")
        let (broken, back) = try await install("3")
        #expect(broken == .putBack && back.errors.contains("the one before it is back, and it runs"))
        launchd.refuseInLoginItems(true)
        #expect(try await install("4").0 == .success)
        #expect(await run("service", "on", launchd: launchd).0 == .failure, "not run from the app")
    }

    @Test func statusAsksARunningBridge() async throws {
        let stores = try temporary.folder("Stores")
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.account()
        _ = await run("approve", "apple-reminders")
        let host = BridgeHost(
            configuration: BridgeConfiguration(
                home: BridgeHome(folder: home), port: 0, programName: "Test Bridge", remindersStores: stores,
                notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory)),
            program: .running(), system: FakeHost().system, say: { _ in })
        let running = Task { try await host.run() }
        var port = 0
        while port == 0 {
            if case .running(let serving) = BridgeStatus.read(home: BridgeHome(folder: home))?.server { port = serving }
            try await Task.sleep(for: .milliseconds(50))
        }

        let (exit, captured) = await run("status")
        running.cancel()
        _ = try await running.value

        #expect(exit == .success, "\(captured.output)")
        #expect(captured.output.contains("Bridge: running on 127.0.0.1:\(port), protocol 1"))
        #expect(captured.output.contains("apple-reminders: Reminders available"))
        #expect(captured.output.contains("Full Disk Access: granted"))
    }

    @Test func statusOfABridgeThatDoesntServeAsksNothingOfThePort() async throws {
        _ = await run("approve", "apple-reminders")
        let stores = try temporary.folder("Stores")
        let other = try await RunningBridge.start(
            BridgeConfiguration(
                home: BridgeHome(folder: try temporary.folder("Other Home")), port: 0, programName: "Other Bridge",
                remindersStores: stores, notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory)))
        _ = await run("port", "\(other.port)")
        let held = BridgeStatus.current(server: .portInUse(port: other.port, byBridge: true))
        try held.write(to: BridgeHome(folder: home))

        let (exit, captured) = await run("status")
        await other.stop()

        #expect(exit == .failure)
        #expect(captured.output.contains("port \(other.port) is in use by another Apple bridge"))
        #expect(!captured.output.contains("apple-reminders: "))
    }

    @Test func aPortSetWhileTheBridgeIsOffWaitsForItsNextStart() async throws {
        let (exit, captured) = await run("port", "50124")

        #expect(exit == .success)
        #expect(captured.errors.contains("uses port 50124 from its next start"))
    }

    @Test func askingABridgeThatIsNotRunningSaysSo() async throws {
        for arguments in [["allow", "reminders"], ["test", "notes"]] {
            let captured = Captured()
            let exit = await captured.tool(home: home).run(arguments)
            #expect(exit == .failure, "\(arguments)")
            #expect(captured.errors.contains("the bridge isn't running"), "\(arguments)")
        }
        #expect(!FileManager.default.fileExists(atPath: BridgeHome(folder: home).requestsFolder.path))
    }

    @Test func anUnknownPermissionIsAUsageError() async throws {
        let (exit, captured) = await run("allow", "camera")

        #expect(exit == .usage)
        #expect(captured.errors.contains("full-disk-access, reminders"))
        #expect(await run("probe-access", "camera").0 == .usage)
    }

    @Test func onlyAHelperAppTurnsTheServiceOn() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)

        let (exit, captured) = await run("service", "on", launchd: launchd)

        #expect(exit == .failure)
        #expect(captured.errors.contains("use apple-bridge serve"))
        #expect(launchd.calls.isEmpty)
    }

    @Test func onlyADevelopmentBuildUsesAnotherHome() async throws {
        let captured = Captured()
        var tool = captured.tool(home: home)
        tool.program = try HelperFixture.write(at: temporary.url.appending(path: "Bridge.app"), contents: "1")
        tool.debugBuild = false

        #expect(tool.home == BridgeHome.resolve(environment: [:]))
        #expect(await tool.run(["help"]) == .success)
        #expect(captured.errors.contains("ignores APPLE_BRIDGE_HOME"))

        tool.debugBuild = true
        #expect(tool.home.folder.path == home.path)
        tool.program = BridgeProgram(bareExecutable: temporary.url.appending(path: "apple-bridge"))
        tool.debugBuild = false
        #expect(tool.home == BridgeHome.resolve(environment: [:]))
    }

    @Test func underLaunchdAReleaseBuildGivenAnotherHomeServesNone() throws {
        let fake = FakeHost()
        var tool = Captured().tool(home: home)
        tool.host = fake.system
        tool.program = try HelperFixture.write(at: temporary.url.appending(path: "Bridge.app"), contents: "1")
        tool.debugBuild = false
        #expect(tool.launchdFailure == nil)

        fake.state.withLock { $0.startedByLaunchd = true }
        guard case .anotherHome(let reason)? = tool.launchdFailure else {
            Issue.record("a release build under launchd serves \(tool.home.folder.path)")
            return
        }
        #expect(reason.contains(home.path))
        tool.debugBuild = true
        #expect(tool.launchdFailure == nil)
    }

    private func openedWithoutACommand(
        _ program: BridgeProgram, launchd: FakeLaunchd, arguments: [String] = []
    ) async -> (BridgeTool.Exit, Captured) {
        let captured = Captured()
        var tool = captured.tool(home: home, launchd: launchd)
        tool.program = program
        return (await tool.run(arguments), captured)
    }

    @Test func openingTheHelperStartsItsJobWithoutStoppingARunningBridge() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let carried = temporary.url.appending(path: "Carrier.app/Contents/Helpers/Marfa Apple Bridge.app")
        let helper = try HelperFixture.write(at: carried, contents: "1")
        try await BridgeService(home: BridgeHome(folder: home), system: launchd.system).turnOn(helper)
        let copy = try #require(BridgeProgram(helperAt: BridgeHome(folder: home).installedProgram))

        for (program, arguments) in [(copy, []), (copy, ["-psn_0_1234567"]), (helper, [])] {
            launchd.forgetCalls()
            let (exit, captured) = await openedWithoutACommand(program, launchd: launchd, arguments: arguments)

            #expect(exit == .success, "\(arguments)")
            #expect(captured.output.isEmpty && captured.errors.isEmpty, "\(arguments)")
            let starts = launchd.calls.map(\.arguments).filter { $0.first == "kickstart" }
            #expect(starts == [["kickstart", "gui/test/\(BridgeService.label)"]], "\(arguments)")
            #expect(!launchd.commands.contains("bootout") && !launchd.commands.contains("bootstrap"))
        }
    }

    @Test func openingTheHelperWhileTheBridgeIsOffShowsTheUsage() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let carried = temporary.url.appending(path: "Carrier.app/Contents/Helpers/Marfa Apple Bridge.app")
        let helper = try HelperFixture.write(at: carried, contents: "1")
        let service = BridgeService(home: BridgeHome(folder: home), system: launchd.system)
        try await service.turnOn(helper)
        try await service.turnOff()
        launchd.forgetCalls()

        for arguments in [[], ["-psn_0_1234567"]] {
            let (exit, captured) = await openedWithoutACommand(helper, launchd: launchd, arguments: arguments)

            #expect(exit == .usage, "\(arguments)")
            #expect(captured.errors.contains("usage: apple-bridge <command>"), "\(arguments)")
        }
        #expect(!launchd.commands.contains("kickstart") && !launchd.commands.contains("bootstrap"))
    }

    @Test func openingAnotherProgramShowsTheUsageAndLeavesTheJob() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let carried = temporary.url.appending(path: "Carrier.app/Contents/Helpers/Marfa Apple Bridge.app")
        try await BridgeService(home: BridgeHome(folder: home), system: launchd.system)
            .turnOn(try HelperFixture.write(at: carried, contents: "1"))
        let another = try HelperFixture.write(
            at: temporary.url.appending(path: "Other.app"), contents: "1", identifier: "com.example.other")
        let bare = BridgeProgram(bareExecutable: temporary.url.appending(path: "apple-bridge"))
        launchd.forgetCalls()

        for program in [another, bare] {
            let (exit, captured) = await openedWithoutACommand(program, launchd: launchd)

            #expect(exit == .usage, "\(program.executable.path)")
            #expect(captured.errors.contains("usage: apple-bridge <command>"))
        }
        #expect(!launchd.commands.contains("kickstart"))
    }

    @Test func turningTheServiceOffAndUninstalling() async throws {
        let launchd = FakeLaunchd(home: BridgeHome(folder: home), root: temporary.url)
        let carried = temporary.url.appending(path: "Carrier.app/Contents/Helpers/Marfa Apple Bridge.app")
        try await BridgeService(home: BridgeHome(folder: home), system: launchd.system)
            .turnOn(try HelperFixture.write(at: carried, contents: "1"))

        let (off, stopping) = await run("service", "off", launchd: launchd)

        #expect(off == .success)
        #expect(stopping.errors.contains("The bridge is off."))
        #expect(!launchd.isLoaded)
        #expect(FileManager.default.fileExists(atPath: BridgeHome(folder: home).installedProgram.path))

        let (removed, removing) = await run("uninstall", launchd: launchd)

        #expect(removed == .success)
        #expect(removing.errors.contains("its copy is gone"))
        #expect(removing.errors.contains("Full Disk Access"))
        #expect(!FileManager.default.fileExists(atPath: BridgeHome(folder: home).installedProgram.path))

        let (again, removingAgain) = await run("uninstall", launchd: launchd)

        #expect(again == .success)
        #expect(removingAgain.errors.contains("its copy is gone"))
        #expect(!removingAgain.errors.contains("Full Disk Access"))
    }

    private static func freePort() async throws -> Int {
        let bridge = try await RunningBridge.start(
            BridgeConfiguration(
                home: BridgeHome(folder: FileManager.default.temporaryDirectory), port: 0, programName: "Test Bridge",
                notesFolder: FileManager.default.temporaryDirectory.appending(
                    path: "No Notes", directoryHint: .isDirectory)))
        let port = bridge.port
        await bridge.stop()
        return port
    }
}
