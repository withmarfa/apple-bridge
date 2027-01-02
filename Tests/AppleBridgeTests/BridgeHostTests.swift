import AppleBridgeControl
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

// What the bridge sees of the Mac, set by the test: `fresh` is what a new process sees, `here` what the
// running one does.
final class FakeHost: Sendable {
    struct State {
        var fresh: [BridgePermission: PermissionState] = [:]
        var here: [BridgePermission: PermissionState] = [:]
        var startedByLaunchd = false
        var answer: String?
        var probed: [[BridgePermission]] = []
        var asked: [(BridgePermission, BridgeProgram)] = []
        var said: [String] = []
    }

    let state = Mutex(State())

    var system: HostSystem {
        HostSystem(
            probe: { asked in
                self.state.withLock { state in
                    state.probed.append(asked)
                    return AccessProbe(permissions: state.fresh.filter { asked.contains($0.key) })
                }
            },
            probeHere: { asked in
                AccessProbe(permissions: self.state.withLock { $0.here }.filter { asked.contains($0.key) })
            },
            ask: { permission, program in
                self.state.withLock { state in
                    state.asked.append((permission, program))
                    return state.answer
                }
            },
            startedByLaunchd: { self.state.withLock(\.startedByLaunchd) })
    }

    var said: [String] { state.withLock(\.said) }

    func say(_ text: String) {
        state.withLock { $0.said.append(text) }
    }
}

@Suite struct BridgeHostTests {
    let temporary: TemporaryFolder
    let home: BridgeHome
    let stores: URL
    let fake = FakeHost()

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: temporary.url.appending(path: "Home", directoryHint: .isDirectory))
        stores = try temporary.folder("Stores")
    }

    private func host(port: Int = 0, home: BridgeHome? = nil, checkInterval: Duration = .seconds(10)) -> BridgeHost {
        var configuration = BridgeConfiguration(
            home: home ?? self.home, port: port, programName: "Test Bridge", remindersStores: stores,
            notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory),
            voiceMemosFolder: stores.appending(path: "No Voice Memos", directoryHint: .isDirectory))
        configuration.portRetryInterval = .milliseconds(200)
        configuration.checkInterval = checkInterval
        let fake = fake
        return BridgeHost(configuration: configuration, program: .running(), system: fake.system) { fake.say($0) }
    }

    private func start(_ host: BridgeHost, failing: BridgeHost.Failure? = nil) -> Task<BridgeHost.Outcome, any Error> {
        Task { try await host.run(failing: failing) }
    }

    // A host that wrongly keeps running would serve until stopped, so it is stopped after 10 seconds.
    private func outcome(of host: BridgeHost) async throws -> BridgeHost.Outcome {
        let running = start(host)
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            running.cancel()
        }
        defer { limit.cancel() }
        return try await running.value
    }

    // The status once `ready` holds for it, waiting up to 10 seconds.
    private func status(where ready: (BridgeStatus) -> Bool) async throws -> BridgeStatus {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            if let status = BridgeStatus.read(home: home), ready(status) { return status }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FixtureError("no status: \(String(describing: BridgeStatus.read(home: home)))")
    }

    private func serving() async throws -> BridgeStatus {
        try await status { if case .running = $0.server { true } else { false } }
    }

    @Test func theStatusSaysWhoServesWhereAndWithWhatAndGoesWhenItStops() async throws {
        _ = try Approvals(home: home).approve(.appleReminders)
        fake.state.withLock { $0.fresh = [.remindersFullAccess: .granted, .fullDiskAccess: .denied] }
        let running = start(host())

        let status = try await status { status in
            guard case .running = status.server else { return false }
            return status.permissions[.remindersFullAccess] != nil
        }

        #expect(status.pid == getpid())
        #expect(status.isCurrent())
        #expect(status.program == .running())
        #expect(status.permissions == [.remindersFullAccess: .granted, .fullDiskAccess: .denied])
        #expect(status.approved == [.appleReminders])
        #expect(fake.said.contains { $0.hasPrefix("Serving on 127.0.0.1:") })

        running.cancel()

        #expect(try await running.value == .stopped)
        #expect(!FileManager.default.fileExists(atPath: home.statusFile.path))
    }

    @Test func theLastTenStartsAreKept() async throws {
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let earlier = (0..<10).map { now.addingTimeInterval(TimeInterval(-60 * (10 - $0))) }
        try BridgeHome.preparePrivateFolder(home.folder)
        try BridgeStatus.current(updatedAt: now, recentStarts: earlier).write(to: home)
        let host = host()
        let running = start(host)

        let status = try await status { $0.port == host.configuration.port }
        running.cancel()
        _ = try await running.value

        #expect(status.recentStarts.count == 10)
        #expect(status.recentStarts.dropLast() == earlier.dropFirst())
        #expect(status.recentStarts.last.map { abs($0.timeIntervalSince(host.startedAt)) < 1 } == true)
    }

    @Test func aRefreshIsAnsweredFromAFreshProcess() async throws {
        fake.state.withLock {
            $0.fresh = [.remindersFullAccess: .granted, .mediaLibrary: .denied]
            $0.here = [.remindersFullAccess: .granted]
        }
        let running = start(host())
        _ = try await serving()

        let reply = try await BridgeRequests(home: home).ask(.refresh, waitingUpTo: .seconds(10))

        #expect(reply.status.permissions == [.remindersFullAccess: .granted, .mediaLibrary: .denied])
        #expect(reply.message == nil)
        #expect(fake.state.withLock(\.probed).last == BridgePermission.allCases)
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func aPermissionIsAskedForByTheBridgeItself() async throws {
        fake.state.withLock { $0.answer = "Reminders didn't answer. Try again." }
        let running = start(host())
        _ = try await serving()

        let reply = try await BridgeRequests(home: home).ask(
            .permission(.remindersFullAccess), waitingUpTo: .seconds(10))

        #expect(reply.message == "Reminders didn't answer. Try again.")
        let asked = fake.state.withLock(\.asked)
        #expect(asked.map(\.0) == [.remindersFullAccess])
        #expect(asked.map(\.1) == [.running()])
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func aGrantOnlyANewProcessCanUseEndsTheBridgeForLaunchdToStartAgain() async throws {
        fake.state.withLock {
            $0.fresh = [.remindersFullAccess: .granted]
            $0.here = [.remindersFullAccess: .notAsked]
            $0.startedByLaunchd = true
        }

        #expect(try await outcome(of: host()) == .restart)
        #expect(BridgeStatus.read(home: home)?.permissions[.remindersFullAccess] == .granted)
    }

    @Test func aGrantOnlyANewProcessCanUseIsSaidOnceInATerminal() async throws {
        fake.state.withLock {
            $0.fresh = [.remindersFullAccess: .granted]
            $0.here = [.remindersFullAccess: .notAsked]
        }
        let running = start(host())
        _ = try await serving()

        _ = try await BridgeRequests(home: home).ask(.refresh, waitingUpTo: .seconds(10))
        running.cancel()

        #expect(try await running.value == .stopped)
        #expect(fake.said.count { $0.contains("uses only once it starts again") } == 1)
    }

    @Test func aSelfTestIsRunByTheBridge() async throws {
        let running = start(host())
        _ = try await serving()

        let reply = try await BridgeRequests(home: home).ask(.selfTest(.voiceMemos), waitingUpTo: .seconds(10))

        let report = try #require(reply.selfTest)
        #expect(!report.passed)
        #expect(report.checks.map(\.name) == ["Writes"])
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func oneBridgeServesAHomeAtATime() async throws {
        let first = start(host())
        _ = try await serving()

        await #expect(throws: BridgeHost.Refusal.anotherRunning) { try await outcome(of: host()) }

        first.cancel()
        #expect(try await first.value == .stopped)
        let second = start(host())
        _ = try await serving()
        second.cancel()
        #expect(try await second.value == .stopped)
    }

    @Test func underLaunchdASecondBridgeWaitsForTheFirstToStop() async throws {
        let serving = start(host())
        _ = try await self.serving()
        fake.state.withLock { $0.startedByLaunchd = true }
        let free = try PortHolder()
        free.close()
        let waiting = start(host(port: free.port, checkInterval: .milliseconds(50)))
        try await Task.sleep(for: .milliseconds(300))

        #expect(BridgeStatus.read(home: home)?.port == 0)
        serving.cancel()
        #expect(try await serving.value == .stopped)

        #expect(try await status { $0.server == .running(port: free.port) }.isCurrent())
        waiting.cancel()
        #expect(try await waiting.value == .stopped)
    }

    @Test func aBridgeThatCantServeSaysWhyUntilItsSettingsAreFixed() async throws {
        try home.prepare()
        try home.writeAtomically(Data("{".utf8), to: home.settingsFile)
        let reason = "\(home.settingsFile.path) is not valid: not the JSON the bridge writes"
        let running = start(host(), failing: .settings(reason))

        let status = try await status { $0.server == .failed(reason: reason) }
        let reply = try await BridgeRequests(home: home).ask(.selfTest(.reminders), waitingUpTo: .seconds(10))

        #expect(status.isCurrent())
        #expect(reply.selfTest == nil)
        #expect(reply.message?.contains(reason) == true)
        try BridgeSettings(port: 50_123).save(to: home)
        #expect(try await running.value == .restart)
    }

    @Test func aBridgeGivenAnotherHomeSaysWhyUntilItIsStopped() async throws {
        try BridgeSettings(port: 50_123).save(to: home)
        let reason = "the job names another folder"
        let running = start(host(), failing: .anotherHome(reason))

        #expect(try await status { $0.server == .failed(reason: reason) }.isCurrent())
        // Longer than the one-second wait after which settings that can be read end a bridge that can't serve.
        try await Task.sleep(for: .seconds(1.5))
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func aPortAnotherProgramHoldsIsReportedAndTriedAgain() async throws {
        let holder = try PortHolder()
        let running = start(host(port: holder.port))

        let held = try await status { $0.server == .portInUse(port: holder.port, byBridge: false) }
        #expect(held.port == holder.port)
        #expect(fake.said.contains { $0.contains("port \(holder.port) is in use by another program") })

        holder.close()

        #expect(try await serving().server == .running(port: holder.port))
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func aPortAnotherBridgeHoldsIsSaidToBeABridge() async throws {
        let other = try await RunningBridge.start(
            BridgeConfiguration(
                home: BridgeHome(folder: try temporary.folder("Other Home")), port: 0, programName: "Other Bridge",
                remindersStores: stores, notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory)))
        let running = start(host(port: other.port))

        let held = try await status { $0.server == .portInUse(port: other.port, byBridge: true) }

        running.cancel()
        _ = try await running.value
        await other.stop()
        #expect(held.port == other.port)
    }

    @Test func withoutFullDiskAccessTheBridgeChecksLessOftenUntilAsked() async throws {
        let running = start(host(checkInterval: .milliseconds(20)))
        _ = try await serving()
        try await Task.sleep(for: .seconds(1))

        let quiet = fake.state.withLock(\.probed).count
        _ = try await BridgeRequests(home: home).ask(.refresh, waitingUpTo: .seconds(10))
        let asked = fake.state.withLock(\.probed).count
        try await Task.sleep(for: .milliseconds(200))

        #expect(quiet <= 8)
        #expect(fake.state.withLock(\.probed).count > asked)
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func afterARequestTheBridgeKeepsCheckingWhileAPersonDecides() async throws {
        let running = start(host(checkInterval: .milliseconds(100)))
        _ = try await serving()
        _ = try await BridgeRequests(home: home).ask(.refresh, waitingUpTo: .seconds(10))
        let asked = fake.state.withLock(\.probed).count

        try await Task.sleep(for: .seconds(4))

        #expect(fake.state.withLock(\.probed).count >= asked + 10)
        running.cancel()
        #expect(try await running.value == .stopped)
    }

    @Test func onlyTheJobsOwnProcessIsStartedByLaunchd() {
        #expect(HostSystem.startedByLaunchd(environment: ["XPC_SERVICE_NAME": BridgeService.label]))
        #expect(!HostSystem.startedByLaunchd(environment: ["XPC_SERVICE_NAME": "0"]))
        #expect(!HostSystem.startedByLaunchd(environment: [:]))
    }

    @Test func aHomeThatIsALinkIsRefused() async throws {
        let elsewhere = try temporary.folder("Elsewhere")
        try FileManager.default.createSymbolicLink(at: home.folder, withDestinationURL: elsewhere)

        await #expect(throws: BridgeHost.Refusal.self) { try await outcome(of: host()) }

        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }
}
