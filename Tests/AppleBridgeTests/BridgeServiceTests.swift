import AppleBridgeControl
import Darwin
import Foundation
import Testing

@Suite struct BridgeServiceTests {
    let temporary: TemporaryFolder
    let home: BridgeHome
    let launchd: FakeLaunchd
    let service: BridgeService
    let carried: URL

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: temporary.url.appending(path: "Home", directoryHint: .isDirectory))
        launchd = FakeLaunchd(home: home, root: temporary.url)
        service = BridgeService(home: home, system: launchd.system)
        carried = temporary.url.appending(
            path: "Carrier.app/Contents/Helpers/Marfa Apple Bridge.app", directoryHint: .isDirectory)
    }

    private var installedExecutable: URL {
        home.installedProgram.appending(path: "Contents/MacOS/apple-bridge").standardizedFileURL
    }

    private var link: URL { launchd.system.commandLink }
    private var target: [String] { ["kickstart", "-k", "gui/test/\(BridgeService.label)"] }

    private func helper(_ contents: String) throws -> BridgeProgram {
        try HelperFixture.write(at: carried, contents: contents)
    }

    private func installed() -> String? {
        try? String(contentsOf: installedExecutable, encoding: .utf8)
    }

    private func leftovers() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.folder.path)) ?? []
        return names.filter { $0.hasPrefix(".Marfa Apple Bridge.") }
    }

    private func job() throws -> [String: Any] {
        let data = try Data(contentsOf: service.plistFile)
        return try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func refusal(_ body: () async throws(BridgeServiceError) -> Void) async -> BridgeServiceError? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    private func isSignature(_ error: BridgeServiceError?) -> Bool {
        if case .signature = error { true } else { false }
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    @Test func turningOnInstallsACopyAndRunsItFromThere() async throws {
        let program = try helper("1")
        #expect(await service.state(carrying: program) == .off)

        let status = try await service.turnOn(program)

        #expect(status?.pid == getpid())
        #expect(installed() == "1")
        let job = try job()
        #expect(job["ProgramArguments"] as? [String] == [installedExecutable.path, "serve"])
        #expect(job["AssociatedBundleIdentifiers"] as? [String] == ["com.example.carrier.apple-bridge"])
        #expect(job["RunAtLoad"] as? Bool == true)
        #expect(job["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false])
        #expect(job["EnvironmentVariables"] as? [String: String] == [BridgeHome.environmentVariable: home.folder.path])
        #expect(launchd.calls.map(\.arguments).contains(["bootstrap", "gui/test", service.plistFile.path]))
        #expect(launchd.registered == [home.installedProgram])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == installedExecutable.path)
        var info = stat()
        #expect(lstat(home.folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(await service.state(carrying: program) == .on(pid: 1000))
    }

    @Test func turningOnAgainChangesNothing() async throws {
        let program = try helper("1")
        try await service.turnOn(program)
        launchd.forgetCalls()

        let status = try await service.turnOn(program)

        #expect(status != nil)
        #expect(launchd.commands.allSatisfy { $0 == "print" })
        #expect(launchd.registered.count == 1)
    }

    @Test func aChangedHelperReplacesTheCopyWhileTheBridgeIsStopped() async throws {
        try await service.turnOn(try helper("1"))
        launchd.forgetCalls()

        try await service.turnOn(try helper("2"))

        let stops = launchd.calls.filter { ["bootout", "bootstrap", "kickstart"].contains($0.arguments[0]) }
        #expect(stops.map(\.arguments.first) == ["bootout", "bootstrap"])
        #expect(stops.map(\.installed) == ["1", "2"])
        #expect(installed() == "2")
        #expect(leftovers().isEmpty)
        #expect(launchd.registered.count == 2)
    }

    @Test func aHelperWhoseSignatureFailsIsNeitherInstalledNorRun() async throws {
        let program = try helper("1")
        FileManager.default.createFile(atPath: carried.appending(path: "Contents/broken").path, contents: nil)

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(isSignature(error))
        #expect(!exists(home.installedProgram))
        #expect(!exists(service.plistFile))
        #expect(!launchd.commands.contains("bootstrap"))
    }

    @Test func aCopyThatFailsItsCheckLeavesTheRunningCopyAsItWas() async throws {
        try await service.turnOn(try helper("1"))
        let newer = try helper("2")
        launchd.corruptCopies(true)
        launchd.forgetCalls()

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(newer) }

        #expect(isSignature(error))
        #expect(installed() == "1")
        #expect(leftovers().isEmpty)
        #expect(launchd.isLoaded)
        #expect(!launchd.commands.contains("bootout"))
    }

    @Test func whatAStoppedInstallLeftIsRemoved() async throws {
        let program = try helper("1")
        try HelperFixture.write(
            at: home.folder.appending(path: ".Marfa Apple Bridge.\(UUID().uuidString).app"), contents: "0")
        try await service.turnOn(program)
        #expect(leftovers().isEmpty)

        try HelperFixture.write(
            at: home.folder.appending(path: ".Marfa Apple Bridge.\(UUID().uuidString).app"), contents: "1")
        try await service.turnOn(program)
        #expect(leftovers().isEmpty)
        #expect(installed() == "1")
    }

    @Test func aBootstrapRefusedForAMomentIsTriedAgain() async throws {
        launchd.refuseBootstraps(2)

        try await service.turnOn(try helper("1"))

        #expect(launchd.commands.count { $0 == "bootstrap" } == 3)
        #expect(launchd.isLoaded)
    }

    @Test func aBootstrapThatKeepsFailingIsReported() async throws {
        let program = try helper("1")
        launchd.refuseBootstraps(10)

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(error == .launchd("Bootstrap failed: 5: Input/output error"))
        #expect(launchd.commands.count { $0 == "bootstrap" } == 5)
    }

    @Test func aJobWhoseCopyIsGoneIsRepaired() async throws {
        let program = try helper("1")
        try await service.turnOn(program)
        try FileManager.default.removeItem(at: home.installedProgram)
        #expect(await service.state(carrying: program) == .on(pid: nil))

        try await service.turnOn(program)

        #expect(installed() == "1")
        guard case .on(let pid) = await service.state(carrying: program) else {
            Issue.record("the bridge is not on")
            return
        }
        #expect(pid != nil)
    }

    @Test func anotherAppsBridgeIsLeftAloneUnlessReplaced() async throws {
        let other = try HelperFixture.write(
            at: temporary.url.appending(
                path: "Other.app/Contents/Helpers/Their Bridge.app", directoryHint: .isDirectory),
            contents: "9", identifier: "org.example.other.apple-bridge")
        try launchd.load(other.executable, plist: service.plistFile)
        let program = try helper("1")
        #expect(await service.state(carrying: program) == .carriedByAnother(other))

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(error == .carriedByAnother(other))
        #expect((try job()["ProgramArguments"] as? [String])?.first == other.executable.path)
        #expect(!exists(home.installedProgram))

        try await service.turnOn(program, replacingAnother: true)

        #expect((try job()["ProgramArguments"] as? [String])?.first == installedExecutable.path)
        #expect(launchd.commands.contains("bootout"))
        #expect(await service.state(carrying: program) != .off)
    }

    @Test func turningOffUninstallingAndSettingThePortLeaveAnotherHomesBridgeRunning() async throws {
        let theirs = BridgeHome(folder: temporary.url.appending(path: "Their Home", directoryHint: .isDirectory))
        let other = try HelperFixture.write(at: theirs.installedProgram, contents: "9")
        try launchd.load(other.executable, plist: service.plistFile)
        _ = try HelperFixture.write(at: home.installedProgram, contents: "1")
        launchd.forgetCalls()

        let turnedOff = await refusal { () throws(BridgeServiceError) in try await service.turnOff() }
        let restarted = try await service.setPort(50202)
        let forgot = try await service.uninstall()

        #expect(turnedOff == .carriedByAnother(other))
        #expect(restarted == nil)
        #expect(!forgot)
        #expect(launchd.calls.isEmpty)
        #expect(launchd.isLoaded)
        #expect((try job()["ProgramArguments"] as? [String])?.first == other.executable.path)
        #expect(!exists(home.installedProgram))
        #expect(launchd.forgotten.isEmpty)
        #expect(try BridgeSettings.load(from: home).port == 50202)
    }

    @Test func aCopyAnotherAppInstalledIsLeftAloneUnlessReplaced() async throws {
        let theirs = try HelperFixture.write(
            at: home.installedProgram, contents: "9", identifier: "org.example.other.apple-bridge")
        try launchd.load(installedExecutable, plist: service.plistFile)
        let program = try helper("1")

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(error == .carriedByAnother(theirs))
        #expect(installed() == "9")

        try await service.turnOn(program, replacingAnother: true)

        #expect(installed() == "1")
    }

    @Test func aCopyFromAnotherTeamIsAnothersEvenWithTheSameIdentifier() async throws {
        let theirs = try HelperFixture.write(at: home.installedProgram, contents: "9", team: "OTHER45678")
        let program = try helper("1")
        #expect(await service.state(carrying: program) == .carriedByAnother(theirs))
        try launchd.load(installedExecutable, plist: service.plistFile)
        #expect(await service.state(carrying: program) == .carriedByAnother(theirs))

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(error == .carriedByAnother(theirs))
        #expect(installed() == "9")

        try await service.turnOn(program, replacingAnother: true)

        #expect(installed() == "1")
    }

    @Test func aHelperWithoutATeamReplacesNothingInTheStandardHomeUnlessAsked() async throws {
        var system = launchd.system
        system.standardHome = home.folder
        let standard = BridgeService(home: home, system: system)
        let program = try HelperFixture.write(at: carried, contents: "1", team: nil)

        let error = await refusal { () throws(BridgeServiceError) in try await standard.turnOn(program) }

        #expect(error == .signedWithoutTeam)
        #expect(!exists(home.installedProgram))
        #expect(!exists(service.plistFile))

        try await standard.turnOn(program, replacingAnother: true)

        #expect(installed() == "1")
        #expect(try job()["EnvironmentVariables"] == nil)
        #expect(await standard.state(carrying: program) == .on(pid: 1000))
        try await service.uninstall()
        try await service.turnOn(program)
        #expect(installed() == "1")
    }

    @Test func aHelperWhoseProgramIsNotTheBridgeIsRefused() async throws {
        let program = try HelperFixture.write(at: carried, contents: "1", executable: "Carrier Helper")

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        #expect(error == .notAnApp)
        #expect(!exists(home.installedProgram))
        #expect(!exists(service.plistFile))
    }

    @Test func anOlderHelperKeepsTheNewerCopyUnlessAsked() async throws {
        try await service.turnOn(try helper("2"))
        let newer = try #require(BridgeProgram(helperAt: home.installedProgram))
        let older = try helper("1")
        launchd.forgetCalls()

        try await service.turnOn(older)
        try await service.restart(older)

        #expect(installed() == "2")
        #expect(!launchd.commands.contains("bootout"))
        #expect(await service.state(carrying: older) == .newerInstalled(newer))

        try await service.turnOn(older, replacingNewer: true)

        #expect(installed() == "1")
        guard case .on = await service.state(carrying: older) else {
            Issue.record("the bridge is not on")
            return
        }
    }

    @Test func aNewerBuildOrTheSameBuildChangedReplacesTheCopy() async throws {
        try await service.turnOn(try HelperFixture.write(at: carried, contents: "a", build: "9"))
        try await service.turnOn(try HelperFixture.write(at: carried, contents: "b", build: "10"))
        #expect(installed() == "b")

        try await service.turnOn(try HelperFixture.write(at: carried, contents: "c", build: "10"))
        #expect(installed() == "c")
    }

    @Test func aSwapThatFailsStartsTheOldCopyAgain() async throws {
        try await service.turnOn(try helper("1"))
        let newer = try helper("2")
        // Locked only once the bridge stops, because a copy of a locked app is locked too.
        let app = home.installedProgram.path
        var system = launchd.system
        system.launchctl = { [launchctl = system.launchctl] arguments in
            if arguments[0] == "bootout" { chflags(app, UInt32(UF_IMMUTABLE)) }
            return launchctl(arguments)
        }
        defer { chflags(app, 0) }
        let locked = BridgeService(home: home, system: system)

        let error = await refusal { () throws(BridgeServiceError) in try await locked.turnOn(newer) }

        guard case .file(.system("rename", _, _)) = error else {
            Issue.record("the swap didn't fail: \(String(describing: error))")
            return
        }
        #expect(installed() == "1")
        #expect(launchd.isLoaded)
        #expect(leftovers().isEmpty)
    }

    @Test func aJobWhoseProgramIsGoneIsTakenOverWithoutAsking() async throws {
        try launchd.load(
            temporary.url.appending(path: "Gone.app/Contents/MacOS/apple-bridge"), plist: service.plistFile)
        let program = try helper("1")
        #expect(await service.state(carrying: program) == .carriedByAnother(nil))

        try await service.turnOn(program)

        #expect(installed() == "1")
        #expect((try job()["ProgramArguments"] as? [String])?.first == installedExecutable.path)
    }

    @Test func aJobTurnedOffInLoginItemsIsNotStarted() async throws {
        let program = try helper("1")
        try await service.turnOn(program)
        launchd.refuseInLoginItems(true)
        launchd.forgetCalls()

        #expect(await service.state(carrying: program) == .turnedOffInLoginItems)
        let error = await refusal { () throws(BridgeServiceError) in try await service.restart(program) }

        #expect(error == .turnedOffInLoginItems)
        #expect(launchd.commands.allSatisfy { $0 == "print" })
    }

    @Test func restartingNeedsTheBridgeOn() async throws {
        let program = try helper("1")

        let error = await refusal { () throws(BridgeServiceError) in try await service.restart(program) }

        #expect(error == .notOn)
        #expect(!exists(home.installedProgram))

        try await service.turnOn(program)
        launchd.forgetCalls()
        try await service.restart(program)
        #expect(launchd.calls.map(\.arguments).contains(target))
    }

    @Test func turningOffRemovesTheJobAndKeepsTheCopy() async throws {
        let program = try helper("1")
        try await service.turnOn(program)

        try await service.turnOff()

        #expect(!launchd.isLoaded)
        #expect(!exists(service.plistFile))
        #expect(installed() == "1")
        #expect(await service.state(carrying: program) == .off)
        try await service.turnOff()
    }

    @Test func uninstallingRemovesTheCopyAndItsLinkAndKeepsTheHome() async throws {
        try await service.turnOn(try helper("1"))
        try HelperFixture.write(at: home.previousProgram, contents: "0")
        _ = try Approvals(home: home).approve(.appleReminders)

        let forgot = try await service.uninstall()

        #expect(forgot)
        #expect(!exists(home.installedProgram))
        #expect(!exists(home.previousProgram))
        #expect(!exists(service.plistFile))
        #expect(!exists(link))
        #expect(!launchd.isLoaded)
        #expect(launchd.forgotten == [.init(identifier: "com.example.carrier.apple-bridge", copyThere: true)])
        #expect(try Approvals(home: home).load()[.appleReminders] != nil)
    }

    @Test func aJobThatCantBeWrittenAfterTheSwapPutsTheOldCopyBack() async throws {
        try HelperFixture.write(at: home.installedProgram, contents: "1")
        try launchd.load(installedExecutable, plist: service.plistFile)
        let program = try helper("2")
        launchd.forgetCalls()
        let launchAgents = launchd.system.launchAgents
        chmod(launchAgents.path, 0o555)
        defer { chmod(launchAgents.path, 0o755) }

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(program) }

        let unwritten = BridgeServiceError.file(.invalid(service.plistFile.path, "it can't be written"))
        #expect(error == .putBack(after: unwritten, runs: true))
        #expect(installed() == "1")
        #expect(launchd.isLoaded)
    }

    @Test func uninstallingKeepsALinkTheOwnerPointedElsewhere() async throws {
        try await service.turnOn(try helper("1"))
        unlink(link.path)
        symlink("/usr/bin/true", link.path)

        try await service.uninstall()

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "/usr/bin/true")
    }

    @Test func theLinkTakesNothingOfTheOwners() async throws {
        let program = try helper("1")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("mine".utf8).write(to: link)
        try await service.turnOn(program)
        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")

        unlink(link.path)
        symlink("/usr/bin/true", link.path)
        try await service.turnOn(program)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "/usr/bin/true")

        unlink(link.path)
        symlink(temporary.url.appending(path: "gone").path, link.path)
        try await service.turnOn(program)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == installedExecutable.path)
    }

    @Test func aPortSetWhileOffWaitsForTheNextStart() async throws {
        #expect(try await service.setPort(50200) == nil)

        #expect(try BridgeSettings.load(from: home).port == 50200)
        #expect(!launchd.commands.contains("kickstart"))
    }

    @Test func aPortReplacesSettingsThatCantBeRead() async throws {
        try home.prepare()
        try home.writeAtomically(Data("{".utf8), to: home.settingsFile)

        try await service.setPort(50_203)

        #expect(try BridgeSettings.load(from: home).port == 50_203)
    }

    @Test func aPortSetWhileOnRestartsTheBridge() async throws {
        try await service.turnOn(try helper("1"))
        launchd.forgetCalls()

        let status = try await service.setPort(50201)

        #expect(status != nil)
        #expect(try BridgeSettings.load(from: home).port == 50201)
        #expect(launchd.calls.map(\.arguments).contains(target))
    }

    @Test func twoAppsTurningItOnAtOnceInstallAndStartItOnce() async throws {
        let program = try helper("1")
        let first = service
        let second = BridgeService(home: home, system: launchd.system)

        async let one: BridgeStatus? = first.turnOn(program)
        async let other: BridgeStatus? = second.turnOn(program)
        _ = try await (one, other)

        #expect(launchd.commands.count { $0 == "bootstrap" } == 1)
        #expect(launchd.registered.count == 1)
        #expect(installed() == "1")
        #expect(leftovers().isEmpty)
    }

    private func approvedAndOn(_ contents: String) async throws -> BridgeKey {
        try await service.turnOn(try helper(contents))
        return try Approvals(home: home).approve(.appleReminders)
    }

    @Test func installingWhileOnRunsTheNewCopyFromTheSamePathWithItsApprovals() async throws {
        let key = try await approvedAndOn("1")
        let before = try Data(contentsOf: service.plistFile)

        #expect(try await service.install(try helper("2")) == .installed)

        #expect(installed() == "2")
        #expect(service.installedCopy?.build == "2")
        #expect(try Data(contentsOf: service.plistFile) == before)
        #expect(launchd.isLoaded)
        #expect(try Approvals(home: home).load()[.appleReminders]?.key == key)
        #expect(leftovers().isEmpty)
        #expect(try await service.install(try helper("2")) == .current)
    }

    @Test(arguments: [false, true])
    func aNewCopyThatDoesntStartIsReplacedByTheOneBefore(launchdRefuses: Bool) async throws {
        _ = try await approvedAndOn("1")
        if launchdRefuses { launchd.refuseBootstraps(5) } else { launchd.breaks("2") }
        let newer = try helper("2")

        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(newer) }

        guard case .putBack(let cause, runs: true) = error else {
            Issue.record("it wasn't put back: \(String(describing: error))")
            return
        }
        #expect(cause == (launchdRefuses ? .launchd("Bootstrap failed: 5: Input/output error") : .didNotReport))
        #expect(installed() == "1")
        #expect(launchd.isLoaded)
        #expect(BridgeStatus.read(home: home)?.isCurrent() == true)
        #expect(leftovers().isEmpty)
    }

    @Test func aBridgeThatIsSlowToStopIsStartedAgainWhetherOrNotTheNewCopyReports() async throws {
        _ = try await approvedAndOn("1")
        launchd.takesToStop(0.6)

        #expect(try await service.install(try helper("2")) == .installed)
        #expect(installed() == "2" && launchd.isLoaded)

        launchd.breaks("3")
        let newer = try helper("3")
        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(newer) }

        #expect(error == .putBack(after: .didNotReport, runs: true))
        #expect(installed() == "2" && launchd.isLoaded)
    }

    @Test func aBridgeThatNeverStopsKeepsItsCopy() async throws {
        _ = try await approvedAndOn("1")
        launchd.takesToStop(60)
        let newer = try helper("2")

        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(newer) }

        #expect(error == .didNotStop)
        #expect(installed() == "1")
        #expect(leftovers().isEmpty)
    }

    @Test func turningOnAndRestartingPutTheOldCopyBackToo() async throws {
        _ = try await approvedAndOn("1")
        launchd.breaks("2")
        let newer = try helper("2")

        for start in [
            { () async throws(BridgeServiceError) in _ = try await service.turnOn(newer) },
            { () async throws(BridgeServiceError) in _ = try await service.restart(newer) },
        ] {
            #expect(await refusal(start) == .putBack(after: .didNotReport, runs: true))
            #expect(installed() == "1")
        }
    }

    @Test func installingWhileOffOnlyPlacesTheCopy() async throws {
        #expect(try await service.install(try helper("1")) == .installed)
        #expect(installed() == "1")

        try await service.turnOn(try helper("1"))
        try await service.turnOff()
        launchd.forgetCalls()
        #expect(try await service.install(try helper("2")) == .installed)
        #expect(try await service.install(try helper("1")) == .keptNewer)

        #expect(installed() == "2")
        #expect(leftovers().isEmpty)
        #expect(!launchd.commands.contains("bootstrap"))
        #expect(!exists(service.plistFile))
        #expect(await service.state() == .off)
    }

    @Test func installingWhileTurnedOffInLoginItemsStopsABridgeThatStillRuns() async throws {
        try await service.turnOn(try helper("1"))
        launchd.refuseInLoginItems(true)
        launchd.forgetCalls()

        #expect(try await service.install(try helper("2")) == .installed)

        let changes = launchd.calls.filter { $0.arguments[0] != "print" }
        #expect(changes.map(\.arguments.first) == ["bootout"])
        #expect(changes.map(\.installed) == ["1"])
        #expect(!launchd.isLoaded)
        #expect(installed() == "2")
    }

    @Test func installingAndRemovingNeedNoLoginSession() async throws {
        launchd.logOut()

        #expect(try await service.install(try helper("1")) == .installed)
        #expect(installed() == "1")

        try await service.turnOff()
        try await service.uninstall()
        #expect(!exists(home.installedProgram))
    }

    @Test func anInstallStoppedBeforeItsSwapLeavesAWholeCopyAndTheNextOneFinishes() async throws {
        try await service.turnOn(try helper("1"))
        // What it leaves when it is stopped then: the job unloaded but still written, and a part of the new copy.
        _ = launchd.system.launchctl(["bootout", "gui/test/\(BridgeService.label)"])
        let part = home.folder.appending(path: ".Marfa Apple Bridge.\(UUID().uuidString).app/Contents")
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
        #expect(installed() == "1")

        #expect(try await service.install(try helper("2")) == .installed)

        #expect(installed() == "2")
        #expect(launchd.isLoaded)
        #expect(leftovers().isEmpty)
    }

    private func keptContents() -> String? {
        try? String(
            contentsOf: home.previousProgram.appending(path: "Contents/MacOS/apple-bridge"), encoding: .utf8)
    }

    // What an install of "2" over "1" leaves when it is stopped after the swap: the job unloaded but still written.
    private func stopAnInstallAfterItsSwap() async throws {
        try await service.turnOn(try helper("1"))
        _ = launchd.system.launchctl(["bootout", "gui/test/\(BridgeService.label)"])
        try await Task.sleep(for: .milliseconds(200))
        try FileManager.default.moveItem(at: home.installedProgram, to: home.previousProgram)
        try HelperFixture.write(at: home.installedProgram, contents: "2")
    }

    private func finishers(_ program: BridgeProgram) -> [() async throws(BridgeServiceError) -> Void] {
        [
            { () async throws(BridgeServiceError) in _ = try await service.install(program) },
            { () async throws(BridgeServiceError) in _ = try await service.turnOn(program) },
            { () async throws(BridgeServiceError) in _ = try await service.restart(program) },
        ]
    }

    @Test(arguments: 0..<3)
    func anUpdateStoppedAfterItsSwapIsFinishedByTheNextCommand(command: Int) async throws {
        try await stopAnInstallAfterItsSwap()

        try await finishers(try helper("2"))[command]()

        #expect(installed() == "2" && launchd.isLoaded)
        #expect(!exists(home.previousProgram))
    }

    @Test(arguments: 0..<3)
    func anUpdateStoppedAfterItsSwapIsPutBackWhenItDoesntReport(command: Int) async throws {
        try await stopAnInstallAfterItsSwap()
        launchd.breaks("2")
        let newer = try helper("2")

        #expect(await refusal(finishers(newer)[command]) == .putBack(after: .didNotReport, runs: true))

        #expect(installed() == "1" && launchd.isLoaded)
        #expect(!exists(home.previousProgram))
        #expect(leftovers().isEmpty)
    }

    @Test func aBridgeThatAStoppedUpdateWasStoppingIsStartedAgain() async throws {
        try await service.turnOn(try helper("1"))
        try HelperFixture.write(at: home.previousProgram, contents: "0")
        launchd.takesToStop(0.5)
        _ = launchd.system.launchctl(["bootout", "gui/test/\(BridgeService.label)"])

        #expect(try await service.turnOn(try helper("1")) != nil)

        #expect(installed() == "1" && launchd.isLoaded)
    }

    @Test func aCopyThatNeverReportedIsNotTheOneToGoBackTo() async throws {
        try await stopAnInstallAfterItsSwap()
        launchd.breaks("2")
        launchd.breaks("3")
        let newest = try helper("3")

        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(newest) }

        #expect(error == .putBack(after: .didNotReport, runs: true))
        #expect(installed() == "1" && launchd.isLoaded)
    }

    @Test func aCopyThatReportedSinceIsTheOneToGoBackTo() async throws {
        try await stopAnInstallAfterItsSwap()
        _ = launchd.system.launchctl(["bootstrap", "gui/test", service.plistFile.path])
        launchd.breaks("3")
        let newest = try helper("3")

        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(newest) }

        #expect(error == .putBack(after: .didNotReport, runs: true))
        #expect(installed() == "2" && launchd.isLoaded)
    }

    @Test func aCopyPlacedWhileOffHasTheOneBeforeToGoBackToOnceItIsTurnedOn() async throws {
        try await service.turnOn(try helper("1"))
        try await service.turnOff()
        _ = try await service.install(try helper("2"))
        _ = try await service.install(try helper("3"))
        #expect(installed() == "3" && keptContents() == "1")
        launchd.breaks("3")
        let copy = try #require(service.installedCopy)

        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(copy) }

        #expect(error == .putBack(after: .didNotReport, runs: true))
        #expect(installed() == "1" && launchd.isLoaded)
        #expect(!exists(home.previousProgram))
    }

    @Test func anInstalledCopyIsTurnedOnWithNoHelperCarried() async throws {
        #expect(service.installedCopy == nil)
        _ = try await service.install(try helper("1"))
        try FileManager.default.removeItem(at: carried)

        #expect(try await service.turnOn(try #require(service.installedCopy)) != nil)

        #expect(await service.state() == .on(pid: 1000))
        #expect(installed() == "1")
    }

    @Test func aFirstInstallTakesOnlyTheTeamsProgram() async throws {
        launchd.takesFirst(from: "EXAMPLE123")
        for team in [nil, "OTHER45678"] {
            let program = try HelperFixture.write(at: carried, contents: "1", team: team)
            for install in [
                { () async throws(BridgeServiceError) in _ = try await service.install(program) },
                { () async throws(BridgeServiceError) in _ = try await service.turnOn(program, replacingAnother: true)
                },
            ] {
                #expect(await refusal(install) == .notSignedByTeam(team))
                #expect(!exists(home.installedProgram))
            }
        }

        #expect(try await service.install(try helper("1")) == .installed)
    }

    @Test func installingLeavesACopyAnotherTeamSigned() async throws {
        let theirs = try HelperFixture.write(at: home.installedProgram, contents: "0", team: "OTHER45678")
        let program = try helper("1")

        let error = await refusal { () throws(BridgeServiceError) in _ = try await service.install(program) }

        #expect(error == .carriedByAnother(theirs))
        #expect(installed() == "0")
    }

    @Test func aQuarantinedDownloadInAFolderWithSpacesIsInstalledWithoutItsQuarantine() async throws {
        let downloaded = temporary.url.appending(
            path: "My Downloads/New folder (2)/Marfa Apple Bridge.app", directoryHint: .isDirectory)
        let program = try HelperFixture.write(at: downloaded, contents: "1")
        let mark = Array("0083;00000000;Browser;".utf8)
        for file in [downloaded, program.executable] {
            #expect(setxattr(file.path, "com.apple.quarantine", mark, mark.count, 0, 0) == 0)
        }

        #expect(try await service.install(program) == .installed)

        for file in [home.installedProgram, installedExecutable] {
            #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) == -1 && errno == ENOATTR)
        }
        #expect(getxattr(downloaded.path, "com.apple.quarantine", nil, 0, 0, 0) == mark.count)
    }

    // Ad hoc, so no identity or keychain is involved.
    private func signedHelper(running tool: String) throws -> BridgeProgram {
        let program = try helper("1")
        try FileManager.default.removeItem(at: program.executable)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: tool), to: program.executable)
        let signing = try Process.run(
            URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["--force", "-s", "-", carried.path])
        signing.waitUntilExit()
        #expect(signing.terminationStatus == 0)
        return program
    }

    private var signingService: BridgeService {
        var system = launchd.system
        system.checkCode = ServiceSystem.checkSignature
        system.sameSigner = ServiceSystem.satisfiesDesignatedRequirement
        return BridgeService(home: home, system: system)
    }

    @Test func theCopyKeepsTheHelpersRealSignatureAndATamperedHelperIsRefused() async throws {
        let program = try signedHelper(running: "/usr/bin/true")
        let service = signingService
        let signed = ServiceSystem.checkSignature(carried)
        guard case .valid = signed else {
            Issue.record("the helper didn't check out: \(signed)")
            return
        }

        try await service.turnOn(program)

        #expect(ServiceSystem.checkSignature(home.installedProgram) == signed)
        #expect(!ServiceSystem.isSigned(carried, byTeam: BridgeProgram.teamIdentifier))

        try Data("added".utf8).write(to: carried.appending(path: "Contents/added.txt"))
        let error = await refusal { () throws(BridgeServiceError) in try await service.restart(program) }

        #expect(isSignature(error))
        #expect(ServiceSystem.checkSignature(home.installedProgram) == signed)
    }

    @Test func anotherAdHocBuildIsAnothersByItsRealSignature() async throws {
        let service = signingService
        try await service.turnOn(try signedHelper(running: "/usr/bin/true"))
        let copy = try #require(BridgeProgram(helperAt: home.installedProgram))
        let other = try signedHelper(running: "/usr/bin/false")

        #expect(await service.state(carrying: other) == .carriedByAnother(copy))
        let error = await refusal { () throws(BridgeServiceError) in try await service.turnOn(other) }

        #expect(error == .carriedByAnother(copy))
    }
}
