import AppleBridgeControl
import Darwin
import Foundation
import Synchronization

// launchd's per-user domain as `launchctl` shows it, holding one job, with nothing started for real. A job
// runs while the executable its plist names exists, and, when `reports` is on, says so in the home's
// `status.json` as the bridge would.
final class FakeLaunchd: Sendable {
    struct Call: Sendable, Equatable {
        let arguments: [String]
        // What the installed copy's executable held when the call was made.
        let installed: String?
    }

    struct Forgotten: Sendable, Equatable {
        let identifier: String
        let copyThere: Bool
    }

    private struct State {
        var loaded = false
        // While the old process is stopping, the job stays listed and launchd refuses to load it again.
        var stopping: Date?
        var program: URL?
        var pid: Int32?
        var nextPID: Int32 = 1000
        var calls: [Call] = []
        var refusedBootstraps = 0
        var stopTime: TimeInterval = 0.1
        var loginItemsRefuse = false
        var loggedIn = true
        var corruptCopies = false
        var reports = true
        // Programs that stop as soon as they start, by what their executable holds.
        var broken: Set<String> = []
        var firstInstallTeam: String?
        var registered: [URL] = []
        var forgotten: [Forgotten] = []
    }

    let home: BridgeHome
    let root: URL
    private let state = Mutex(State())

    init(home: BridgeHome, root: URL) {
        self.home = home
        self.root = root
    }

    var system: ServiceSystem {
        var system = ServiceSystem(
            launchctl: { self.launchctl($0) }, loginItemsRefuse: { _ in self.state.withLock(\.loginItemsRefuse) },
            register: { url in self.state.withLock { $0.registered.append(url) } },
            checkCode: { bundle in
                let temporary = bundle.lastPathComponent.hasPrefix(".Marfa Apple Bridge.")
                return self.state.withLock(\.corruptCopies) && temporary ? .invalid("tampered") : Self.check(bundle)
            },
            sameSigner: Self.sameSigner,
            acceptsFirstInstall: { bundle in
                guard let team = self.state.withLock(\.firstInstallTeam) else { return true }
                return HelperFixture.info(bundle)?[HelperFixture.teamKey] as? String == team
            },
            forgetPermissions: { identifier in
                let copyThere = FileManager.default.fileExists(atPath: self.home.installedProgram.path)
                self.state.withLock { $0.forgotten.append(Forgotten(identifier: identifier, copyThere: copyThere)) }
            },
            standardHome: root.appending(path: "Standard Home", directoryHint: .isDirectory),
            launchAgents: root.appending(path: "LaunchAgents", directoryHint: .isDirectory),
            commandLink: root.appending(path: "bin/apple-bridge", directoryHint: .notDirectory),
            domain: "gui/test")
        system.statusWait = 2
        system.bootstrapWait = 0.01
        system.stopWait = 2
        return system
    }

    var calls: [Call] { state.withLock(\.calls) }
    var commands: [String] { calls.map { $0.arguments.first ?? "" } }
    var registered: [URL] { state.withLock(\.registered) }
    var forgotten: [Forgotten] { state.withLock(\.forgotten) }
    var isLoaded: Bool { state.withLock(\.loaded) }

    func takesToStop(_ seconds: TimeInterval) { state.withLock { $0.stopTime = seconds } }
    func refuseBootstraps(_ count: Int) { state.withLock { $0.refusedBootstraps = count } }
    func refuseInLoginItems(_ refuse: Bool) { state.withLock { $0.loginItemsRefuse = refuse } }
    func logOut() { state.withLock { ($0.loggedIn, $0.loaded, $0.pid) = (false, false, nil) } }
    func corruptCopies(_ corrupt: Bool) { state.withLock { $0.corruptCopies = corrupt } }
    func reports(_ reports: Bool) { state.withLock { $0.reports = reports } }
    func breaks(_ contents: String) { state.withLock { _ = $0.broken.insert(contents) } }
    func takesFirst(from team: String) { state.withLock { $0.firstInstallTeam = team } }
    func forgetCalls() { state.withLock { $0.calls = [] } }

    // A job another program loaded, running `executable`.
    func load(_ executable: URL, plist: URL) throws {
        let job: [String: Any] = ["Label": BridgeService.label, "ProgramArguments": [executable.path, "serve"]]
        try FileManager.default.createDirectory(
            at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
        state.withLock {
            $0.loaded = true
            $0.program = executable
            $0.pid = $0.nextPID
            $0.nextPID += 1
        }
    }

    private func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let installed = try? String(
            contentsOf: home.installedProgram.appending(path: "Contents/MacOS/apple-bridge"), encoding: .utf8)
        let (result, started) = state.withLock { state -> ((status: Int32, output: String), Bool) in
            state.calls.append(Call(arguments: arguments, installed: installed))
            if let stopping = state.stopping, stopping <= Date() {
                state.stopping = nil
                state.loaded = false
                state.pid = nil
            }
            guard state.loggedIn else { return ((112, "Could not find domain for user gui: 501"), false) }
            switch arguments.first {
            case "print":
                guard state.loaded else { return ((113, "Could not find service"), false) }
                let running = state.program.map { access($0.path, X_OK) == 0 } ?? false
                let pid = running ? "\tpid = \(state.pid ?? 0)\n" : ""
                return ((0, "\(BridgeService.label) = {\n\tstate = running\n\(pid)}\n"), false)
            case "bootout":
                guard state.loaded else { return ((113, "Could not find service"), false) }
                if state.stopping == nil { state.stopping = Date().addingTimeInterval(state.stopTime) }
                // As the bridge does when it stops.
                unlink(home.statusFile.path)
                return ((0, ""), false)
            case "bootstrap":
                if state.refusedBootstraps > 0 || state.loaded {
                    state.refusedBootstraps = max(state.refusedBootstraps - 1, 0)
                    return ((5, "Bootstrap failed: 5: Input/output error"), false)
                }
                state.loaded = true
                state.program = Self.program(in: URL(fileURLWithPath: arguments[2]))
                return ((0, ""), Self.start(&state))
            case "kickstart":
                guard state.loaded else { return ((113, "Could not find service"), false) }
                return ((0, ""), Self.start(&state))
            default:
                return ((64, "Unrecognized subcommand"), false)
            }
        }
        if started { writeStatus() }
        return result
    }

    private static func start(_ state: inout State) -> Bool {
        guard let program = state.program, access(program.path, X_OK) == 0 else { return false }
        state.pid = state.nextPID
        state.nextPID += 1
        return state.reports && !state.broken.contains((try? String(contentsOf: program, encoding: .utf8)) ?? "")
    }

    private func writeStatus() {
        let now = Date()
        try? BridgeStatus(
            pid: getpid(), startedAt: now, updatedAt: now, recentStarts: [now], program: .running(), port: 54321,
            server: .running(port: 54321), permissions: [:], musicSignedIn: nil, approved: []
        ).write(to: home)
    }

    private static func program(in plist: URL) -> URL? {
        guard let data = try? Data(contentsOf: plist),
            let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let path = (job["ProgramArguments"] as? [String])?.first
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    // A stand-in for a signature: the executable and Info.plist together as the cdhash, and the team the
    // fixture wrote; refused when the bundle holds `broken`.
    private static func check(_ bundle: URL) -> CodeCheck {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: contents.appending(path: "broken").path) {
            return .invalid("a sealed resource is missing or invalid")
        }
        guard let info = HelperFixture.info(bundle), let name = info["CFBundleExecutable"] as? String,
            let executable = try? Data(contentsOf: contents.appending(path: "MacOS/\(name)")),
            let plist = try? Data(contentsOf: contents.appending(path: "Info.plist"))
        else { return .invalid("code object is not signed at all") }
        return .valid(cdhash: executable + plist, team: info[HelperFixture.teamKey] as? String)
    }

    // A designated requirement as Xcode writes one: the identifier and the team, or the cdhash when there is
    // no team.
    private static func sameSigner(_ candidate: URL, _ installed: URL) -> Bool {
        guard let theirs = HelperFixture.info(installed), let ours = HelperFixture.info(candidate),
            case .valid(let hash, let team) = check(installed)
        else { return false }
        guard let team else { return check(candidate) == .valid(cdhash: hash, team: nil) }
        return ours[HelperFixture.teamKey] as? String == team
            && ours["CFBundleIdentifier"] as? String == theirs["CFBundleIdentifier"] as? String
    }
}

enum HelperFixture {
    static let teamKey = "FixtureTeam"

    // A helper app at `bundle` whose executable holds `contents`, of build `contents` unless `build` is given.
    @discardableResult
    static func write(
        at bundle: URL, contents: String, identifier: String = "com.example.carrier.apple-bridge",
        team: String? = "EXAMPLE123", build: String? = nil, executable name: String = "apple-bridge"
    ) throws -> BridgeProgram {
        let macOS = bundle.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        var info: [String: Any] = [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": name, "CFBundleName": "Marfa Apple Bridge",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0", "CFBundleVersion": build ?? contents,
        ]
        info[teamKey] = team
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appending(path: "Contents/Info.plist"))
        let executable = macOS.appending(path: name)
        try Data(contents.utf8).write(to: executable)
        chmod(executable.path, 0o755)
        guard let program = BridgeProgram(helperAt: bundle) else { throw FixtureError("not a helper: \(bundle.path)") }
        return program
    }

    static func info(_ bundle: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: bundle.appending(path: "Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}
