import CoreServices
import Darwin
import Foundation
import Security
import ServiceManagement

/// The per-user launchd job that runs the bridge from a copy of its helper app in the bridge's home.
///
/// macOS credits a permission to the outermost app around a program, so the copy, outside the app that carries it,
/// holds its own permissions, and it keeps running when that app quits.
public struct BridgeService: Sendable {
    public static let label = "so.marfa.apple-bridge"

    public enum State: Sendable, Equatable {
        case off
        /// The job is set to run; `pid` is `nil` while it isn't running.
        case on(pid: Int32?)
        /// The person turned it off in System Settings > General > Login Items.
        case turnedOffInLoginItems
        /// The job runs another app's bridge, or `nil` when that program is gone.
        case carriedByAnother(BridgeProgram?)
    }

    public let home: BridgeHome
    let system: ServiceSystem

    public init(home: BridgeHome = .resolve()) {
        self.init(home: home, system: .live)
    }

    package init(home: BridgeHome, system: ServiceSystem) {
        self.home = home
        self.system = system
    }

    public var plistFile: URL {
        system.launchAgents.appending(path: "\(Self.label).plist", directoryHint: .notDirectory)
    }

    public func state(carrying program: BridgeProgram? = nil) async -> State {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: currentState(carrying: program))
            }
        }
    }

    /// Installs or updates the copy of `program`, writes the job, and starts it unless it runs.
    ///
    /// Refuses while the job runs another app's bridge, unless `replacingAnother`. Never runs a copy whose signature
    /// does not check out. Returns the bridge's status once it reports, or `nil` when it doesn't within 15 seconds.
    @discardableResult
    public func turnOn(_ program: BridgeProgram, replacingAnother: Bool = false) async throws(BridgeServiceError)
        -> BridgeStatus?
    {
        try await detached { () throws(BridgeServiceError) in
            try start(program, replacingAnother: replacingAnother, restarting: false)
        }
    }

    /// Updates the copy of `program` as ``turnOn(_:replacingAnother:)`` does, then starts the bridge again.
    @discardableResult
    public func restart(_ program: BridgeProgram) async throws(BridgeServiceError) -> BridgeStatus? {
        try await detached { () throws(BridgeServiceError) in
            try start(program, replacingAnother: false, restarting: true)
        }
    }

    /// Stops the job and removes it, so it doesn't start at login; the copy and the home's files stay.
    ///
    /// Refuses while the job runs a bridge with another home.
    public func turnOff() async throws(BridgeServiceError) {
        try await detached { () throws(BridgeServiceError) in
            try withServiceLock { () throws(BridgeServiceError) in
                if let other = anotherHomesBridge() { throw .carriedByAnother(other) }
                try stopAndRemoveJob()
            }
        }
    }

    /// Turns the bridge off and removes its copy and the command line's link to it.
    ///
    /// Approvals, settings and journals stay in the home. A job that runs a bridge with another home keeps running.
    public func uninstall() async throws(BridgeServiceError) {
        try await detached { () throws(BridgeServiceError) in
            try withServiceLock { () throws(BridgeServiceError) in
                if anotherHomesBridge() == nil { try stopAndRemoveJob() }
                let copy = home.installedProgram
                if linkTarget(system.commandLink) == executable(in: copy) { unlink(system.commandLink.path) }
                removeTemporaries()
                do {
                    if FileManager.default.fileExists(atPath: copy.path) {
                        try FileManager.default.removeItem(at: copy)
                    }
                } catch {
                    throw .file(.invalid(copy.path, "it can't be removed"))
                }
            }
        }
    }

    /// Saves the port and restarts the bridge when it runs, so it listens there.
    @discardableResult
    public func setPort(_ port: Int) async throws(BridgeServiceError) -> BridgeStatus? {
        try await detached { () throws(BridgeServiceError) in
            let began = Date()
            do {
                var settings = try BridgeSettings.load(from: home)
                settings.port = port
                try settings.save(to: home)
            } catch let error as BridgeFileError {
                throw .file(error)
            } catch {
                throw .file(.invalid(home.settingsFile.path, "it can't be written"))
            }
            guard jobProgram() == executable(in: home.installedProgram), isLoaded() else { return nil }
            try launchctl(["kickstart", "-k", target])
            return waitForStatus(since: began)
        }
    }

    public static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    var target: String { "\(system.domain)/\(Self.label)" }

    func currentState(carrying program: BridgeProgram?) -> State {
        guard readJob() != nil else { return .off }
        if system.loginItemsRefuse(plistFile) { return .turnedOffInLoginItems }
        let runs = jobProgram()
        guard let runs, runs == executable(in: home.installedProgram) else {
            return .carriedByAnother(runs.flatMap(Self.program(running:)))
        }
        if let program, let copy = BridgeProgram(helperAt: home.installedProgram),
            copy.bundleIdentifier != program.bundleIdentifier
        {
            return .carriedByAnother(copy)
        }
        return .on(pid: runningPID())
    }

    private func start(_ program: BridgeProgram, replacingAnother: Bool, restarting: Bool) throws(BridgeServiceError)
        -> BridgeStatus?
    {
        guard program.bundle != nil else { throw .notAnApp }
        let began = Date()
        let started = try withServiceLock { () throws(BridgeServiceError) -> Bool in
            switch currentState(carrying: program) {
            case .carriedByAnother(let other?) where !replacingAnother: throw .carriedByAnother(other)
            case .turnedOffInLoginItems: throw .turnedOffInLoginItems
            case .off where restarting: throw .notOn
            default: break
            }
            var loaded = isLoaded()
            if try install(
                program,
                stopping: { () throws(BridgeServiceError) in
                    if loaded { try bootout() }
                    loaded = false
                })
            {
                system.register(home.installedProgram)
            }
            guard let copy = BridgeProgram(helperAt: home.installedProgram) else { throw .notAnApp }
            let jobChanged = try writeJob(for: copy)
            linkCommand(to: copy.executable)
            if loaded, jobChanged {
                try bootout()
                loaded = false
            }
            if !loaded {
                try bootstrap()
                return true
            }
            if restarting {
                try launchctl(["kickstart", "-k", target])
                return true
            }
            if runningPID() == nil {
                try launchctl(["kickstart", target])
                return true
            }
            return false
        }
        if started { return waitForStatus(since: began) }
        return BridgeStatus.read(home: home).flatMap { $0.isCurrent() ? $0 : nil }
    }

    // Copies `program` beside the installed copy, checks the copy's signature, and swaps it in with one rename,
    // so the installed copy is always either the old one or the new one, whole. Returns whether it changed.
    func install(_ program: BridgeProgram, stopping: () throws(BridgeServiceError) -> Void) throws(BridgeServiceError)
        -> Bool
    {
        guard let source = program.bundle else { throw .notAnApp }
        removeTemporaries()
        let installed = home.installedProgram
        let wanted: Data
        switch system.checkCode(source) {
        case .valid(let hash): wanted = hash
        case .invalid(let reason): throw .signature("\(source.path): \(reason)")
        }
        if source.resolvingSymlinksInPath() == installed.resolvingSymlinksInPath() { return false }
        let exists = FileManager.default.fileExists(atPath: installed.path)
        if exists, system.checkCode(installed) == .valid(cdhash: wanted) { return false }
        try prepareHome()
        let copy = home.folder.appending(
            path: "\(Self.temporaryPrefix)\(UUID().uuidString).app", directoryHint: .isDirectory)
        guard copyfile(source.path, copy.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_RECURSIVE)) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: copy)
            throw .file(.system("copyfile", copy.path, code))
        }
        guard system.checkCode(copy) == .valid(cdhash: wanted) else {
            try? FileManager.default.removeItem(at: copy)
            throw .signature("\(copy.path): the copy doesn't match the signed helper it was copied from")
        }
        try stopping()
        let swapped =
            exists
            ? renamex_np(copy.path, installed.path, UInt32(RENAME_SWAP)) : rename(copy.path, installed.path)
        guard swapped == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: copy)
            throw .file(.system("rename", installed.path, code))
        }
        if exists { try? FileManager.default.removeItem(at: copy) }
        return true
    }

    static let temporaryPrefix = ".Marfa Apple Bridge."

    // A copy or an old copy that a stopped install left behind; the installed copy itself never matches.
    private func removeTemporaries() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.folder.path)) ?? []
        for name in names where name.hasPrefix(Self.temporaryPrefix) && name.hasSuffix(".app") {
            try? FileManager.default.removeItem(at: home.folder.appending(path: name, directoryHint: .isDirectory))
        }
    }

    private func readJob() -> [String: Any]? {
        guard let data = try? Data(contentsOf: plistFile) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private func jobProgram() -> URL? {
        (readJob()?["ProgramArguments"] as? [String])?.first.map { URL(fileURLWithPath: $0).standardizedFileURL }
    }

    // A job whose program is gone is nobody's, so it isn't another home's.
    private func anotherHomesBridge() -> BridgeProgram? {
        guard let runs = jobProgram(), runs != executable(in: home.installedProgram) else { return nil }
        return Self.program(running: runs)
    }

    func jobContents(for copy: BridgeProgram) -> Data {
        var job: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [copy.executable.path, "serve"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Standard",
            "ExitTimeOut": 30,
        ]
        if let identifier = copy.bundleIdentifier { job["AssociatedBundleIdentifiers"] = [identifier] }
        if home.folder.standardizedFileURL != BridgeHome.resolve(environment: [:]).folder.standardizedFileURL {
            job["EnvironmentVariables"] = [BridgeHome.environmentVariable: home.folder.path]
        }
        // An XML dictionary of strings, numbers and booleans always serializes.
        return (try? PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)) ?? Data()
    }

    private func writeJob(for copy: BridgeProgram) throws(BridgeServiceError) -> Bool {
        let contents = jobContents(for: copy)
        if (try? Data(contentsOf: plistFile)) == contents { return false }
        do {
            try FileManager.default.createDirectory(at: system.launchAgents, withIntermediateDirectories: true)
            try contents.write(to: plistFile, options: .atomic)
        } catch {
            throw .file(.invalid(plistFile.path, "it can't be written"))
        }
        chmod(plistFile.path, 0o644)
        return true
    }

    private func stopAndRemoveJob() throws(BridgeServiceError) {
        try bootout()
        guard unlink(plistFile.path) == 0 || errno == ENOENT else {
            throw .file(.system("unlink", plistFile.path, errno))
        }
    }

    // Exit 3 (ESRCH) and 113 ("Could not find specified service", macOS 27) mean the job wasn't loaded.
    private func bootout() throws(BridgeServiceError) {
        let result = system.launchctl(["bootout", target])
        guard [0, 3, 113].contains(result.status) else { throw .launchd(result.output) }
    }

    // launchd can refuse a bootstrap with error 5 for a moment just after a bootout.
    private func bootstrap() throws(BridgeServiceError) {
        var result = system.launchctl(["bootstrap", system.domain, plistFile.path])
        var tries = 1
        while result.status != 0, tries < system.bootstrapTries {
            Thread.sleep(forTimeInterval: system.bootstrapWait)
            tries += 1
            result = system.launchctl(["bootstrap", system.domain, plistFile.path])
        }
        guard result.status == 0 else {
            if system.loginItemsRefuse(plistFile) { throw .turnedOffInLoginItems }
            throw .launchd(result.output)
        }
    }

    private func launchctl(_ arguments: [String]) throws(BridgeServiceError) {
        let result = system.launchctl(arguments)
        guard result.status == 0 else { throw .launchd(result.output) }
    }

    private func isLoaded() -> Bool {
        system.launchctl(["print", target]).status == 0
    }

    private func runningPID() -> Int32? {
        let result = system.launchctl(["print", target])
        guard result.status == 0 else { return nil }
        for line in result.output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = "), let pid = Int32(trimmed.dropFirst("pid = ".count)) { return pid }
        }
        return nil
    }

    private func waitForStatus(since began: Date) -> BridgeStatus? {
        let deadline = Date().addingTimeInterval(system.statusWait)
        while true {
            if let status = BridgeStatus.read(home: home), status.isCurrent(),
                status.startedAt >= began.addingTimeInterval(-1)
            {
                return status
            }
            guard Date() < deadline else { return nil }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    // The link is made only where it takes nothing of the owner's: a free path, a dangling link, or one already here.
    private func linkCommand(to executable: URL) {
        let link = system.commandLink
        var info = stat()
        if lstat(link.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFLNK else { return }
            let current = linkTarget(link)
            if current == executable { return }
            guard access(link.path, F_OK) != 0 else { return }
            unlink(link.path)
        }
        try? FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        symlink(executable.path, link.path)
    }

    private func linkTarget(_ link: URL) -> URL? {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else {
            return nil
        }
        return URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
    }

    private func executable(in bundle: URL) -> URL {
        bundle.appending(path: "Contents/MacOS/\(BridgeProgram.executableName)", directoryHint: .notDirectory)
            .standardizedFileURL
    }

    private static func program(running executable: URL) -> BridgeProgram? {
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if bundle.pathExtension == "app", let program = BridgeProgram(helperAt: bundle) { return program }
        guard access(executable.path, X_OK) == 0 else { return nil }
        return BridgeProgram(bareExecutable: executable)
    }

    private func prepareHome() throws(BridgeServiceError) {
        do {
            try home.prepare()
        } catch let error as BridgeFileError {
            throw .file(error)
        } catch {
            throw .file(.invalid(home.folder.path, "the folder can't be made"))
        }
    }

    private func withServiceLock<T>(_ body: () throws(BridgeServiceError) -> T) throws(BridgeServiceError) -> T {
        try prepareHome()
        let lock = home.serviceLockFile
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .file(.system("open", lock.path, errno)) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw .file(.system("flock", lock.path, errno)) }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func detached<T: Sendable>(_ work: @escaping @Sendable () throws(BridgeServiceError) -> T)
        async
        throws(BridgeServiceError) -> T
    {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<T, BridgeServiceError>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(BridgeServiceError) in try work() })
            }
        }
        return try result.get()
    }
}

/// Why ``BridgeService`` could not do what was asked.
public enum BridgeServiceError: Error, Sendable, Equatable {
    /// The job runs another app's bridge.
    case carriedByAnother(BridgeProgram)
    case turnedOffInLoginItems
    /// ``BridgeService/restart(_:)`` found the bridge off.
    case notOn
    /// The program is not a helper app, so it can't be installed.
    case notAnApp
    /// A signature did not check out, so nothing was run.
    case signature(String)
    case launchd(String)
    case file(BridgeFileError)
}

package enum CodeCheck: Sendable, Equatable {
    case valid(cdhash: Data)
    case invalid(String)
}

package struct ServiceSystem: Sendable {
    package var launchctl: @Sendable (_ arguments: [String]) -> (status: Int32, output: String)
    package var loginItemsRefuse: @Sendable (_ plist: URL) -> Bool
    package var register: @Sendable (_ app: URL) -> Void
    package var checkCode: @Sendable (_ bundle: URL) -> CodeCheck
    package var launchAgents: URL
    package var commandLink: URL
    package var domain: String
    package var statusWait: TimeInterval = 15
    package var bootstrapTries = 5
    package var bootstrapWait: TimeInterval = 1

    package init(
        launchctl: @escaping @Sendable (_ arguments: [String]) -> (status: Int32, output: String),
        loginItemsRefuse: @escaping @Sendable (_ plist: URL) -> Bool,
        register: @escaping @Sendable (_ app: URL) -> Void, checkCode: @escaping @Sendable (_ bundle: URL) -> CodeCheck,
        launchAgents: URL, commandLink: URL, domain: String
    ) {
        self.launchctl = launchctl
        self.loginItemsRefuse = loginItemsRefuse
        self.register = register
        self.checkCode = checkCode
        self.launchAgents = launchAgents
        self.commandLink = commandLink
        self.domain = domain
    }

    package static var live: ServiceSystem {
        let home = realHomeDirectory()
        return ServiceSystem(
            launchctl: runLaunchctl,
            loginItemsRefuse: { SMAppService.statusForLegacyPlist(at: $0) == .requiresApproval },
            register: { LSRegisterURL($0 as CFURL, true) },
            checkCode: checkSignature,
            launchAgents: home.appending(path: "Library/LaunchAgents", directoryHint: .isDirectory),
            commandLink: home.appending(
                path: ".local/bin/\(BridgeProgram.executableName)", directoryHint: .notDirectory),
            domain: "gui/\(getuid())")
    }

    package static func checkSignature(_ bundle: URL) -> CodeCheck {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(bundle as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return .invalid(message(status)) }
        let flags = SecCSFlags(
            rawValue: SecCSFlags.RawValue(kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
        status = SecStaticCodeCheckValidity(code, flags, nil)
        guard status == errSecSuccess else { return .invalid(message(status)) }
        var information: CFDictionary?
        status = SecCodeCopySigningInformation(code, [], &information)
        guard status == errSecSuccess, let fields = information as? [String: Any],
            let hash = fields[kSecCodeInfoUnique as String] as? Data
        else { return .invalid("it has no code directory hash") }
        return .valid(cdhash: hash)
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "code signing error \(status)"
    }

    private static func runLaunchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, "launchctl could not start: \(error.localizedDescription)")
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}
