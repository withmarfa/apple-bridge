import AppleBridgeControl
import Darwin
import Foundation
import Synchronization

final class BridgeHost: Sendable {
    enum Outcome: Sendable, Equatable {
        case stopped
        // Exits so launchd starts it again, since a permission granted since the start needs a new process.
        case restart
        case failed
    }

    // Why it holds the home and answers requests without serving, so launchd doesn't start it again and again.
    enum Failure: Sendable {
        case settings(String)
        case anotherHome(String)

        var reason: String {
            switch self {
            case .settings(let reason), .anotherHome(let reason): reason
            }
        }
    }

    enum Refusal: Error, Equatable {
        case anotherRunning
        case file(BridgeFileError)
    }

    let configuration: BridgeConfiguration
    let program: BridgeProgram
    let system: HostSystem
    let say: @Sendable (String) -> Void
    let startedAt = Date()
    var home: BridgeHome { configuration.home }

    private struct Seen {
        var server: BridgeStatus.Server = .starting
        var probe = AccessProbe()
        var recentStarts: [Date] = []
        var told: Set<BridgePermission> = []
        var answered = 0
    }

    private let seen = Mutex(Seen())

    init(
        configuration: BridgeConfiguration, program: BridgeProgram, system: HostSystem,
        say: @escaping @Sendable (String) -> Void
    ) {
        self.configuration = configuration
        self.program = program
        self.system = system
        self.say = say
    }

    func run(failing failure: Failure? = nil) async throws(Refusal) -> Outcome {
        guard let lock = try await holdRunningLock() else { return .stopped }
        // A child process being started can briefly hold a copy of the descriptor, so closing alone may not unlock.
        defer {
            flock(lock, LOCK_UN)
            close(lock)
        }
        let earlier = BridgeStatus.read(home: home)?.recentStarts ?? []
        seen.withLock { seen in
            seen.recentStarts = Array((earlier + [startedAt]).suffix(10))
            if let failure { seen.server = .failed(reason: failure.reason) }
        }
        writeStatus()
        let server =
            failure == nil ? BridgeServer(configuration: configuration) { [self] state in serverChanged(state) } : nil
        let outcome = await withTaskGroup(of: Outcome?.self) { group in
            if let server {
                group.addTask {
                    do {
                        try await server.run()
                        return Task.isCancelled ? nil : .stopped
                    } catch {
                        return .failed
                    }
                }
            } else if case .settings = failure {
                group.addTask { await self.waitForSettings() }
            }
            group.addTask { await self.answerRequests(server, failing: failure?.reason) }
            group.addTask { await self.keepChecking() }
            for await outcome in group {
                guard let outcome else { continue }
                group.cancelAll()
                return outcome
            }
            return Outcome.stopped
        }
        if outcome == .stopped, BridgeStatus.read(home: home)?.pid == getpid() { unlink(home.statusFile.path) }
        return outcome
    }

    // Under launchd, a bridge whose home another bridge holds waits for it to stop instead of exiting, so launchd
    // doesn't start it again and again. Returns `nil` when cancelled while waiting.
    private func holdRunningLock() async throws(Refusal) -> Int32? {
        let file = home.folder.appending(path: ".running", directoryHint: .notDirectory)
        do {
            try home.prepare()
        } catch let error as BridgeFileError {
            throw .file(error)
        } catch {
            throw .file(.invalid(home.folder.path, "the folder can't be made"))
        }
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .file(.system("open", file.path, errno)) }
        var told = false
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            guard code == EWOULDBLOCK, system.startedByLaunchd() else {
                close(descriptor)
                if code == EWOULDBLOCK { throw .anotherRunning }
                throw .file(.system("flock", file.path, code))
            }
            if !told {
                say(
                    "apple-bridge: another bridge runs with the folder \(home.folder.path). This one serves once it "
                        + "stops.\n")
                told = true
            }
            try? await Task.sleep(for: configuration.checkInterval)
            if Task.isCancelled {
                close(descriptor)
                return nil
            }
        }
        return descriptor
    }

    // Settings that can be read again end the bridge, so launchd starts it again to serve.
    private func waitForSettings() async -> Outcome? {
        while true {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return nil }
            if (try? BridgeSettings.load(from: home)) != nil { return .restart }
        }
    }

    private func answerRequests(_ server: BridgeServer?, failing reason: String?) async -> Outcome? {
        let requests = BridgeRequests(home: home)
        var swept = Date.distantPast
        while !Task.isCancelled {
            if Date().timeIntervalSince(swept) > 60 {
                requests.sweep()
                swept = Date()
            }
            guard let request = requests.takeNext() else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            var selfTest: SelfTestReport?
            var message: String?
            switch request.ask {
            case .permission(let permission): message = await system.ask(permission, program)
            case .selfTest(let app):
                if let server {
                    selfTest = await server.selfTest(app, request: request.id)
                } else {
                    message = "the bridge isn't serving: \(reason ?? "it stopped")"
                }
            case .refresh: break
            }
            let restart = await check(BridgePermission.allCases)
            seen.withLock { $0.answered += 1 }
            do {
                try requests.answer(request, with: .init(status: status(), selfTest: selfTest, message: message))
            } catch {
                Log.server.error("A reply couldn't be written: \(String(describing: error), privacy: .public)")
            }
            if restart { return .restart }
        }
        return nil
    }

    // Each check starts a process, so while nothing asks, the wait between checks doubles. After a request it stays
    // short for as long as a person is likely to take to answer.
    private func keepChecking() async -> Outcome? {
        let first = configuration.checkInterval
        var wait = first
        var next = ContinuousClock.now
        var closelyUntil = next
        var answered = 0
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let answeredNow = seen.withLock(\.answered)
            if answeredNow != answered {
                answered = answeredNow
                wait = first
                next = now + wait
                closelyUntil = now + first * 60
            }
            if now >= next {
                if await check(BridgePermission.allCases) { return .restart }
                next = ContinuousClock.now + wait
                if now >= closelyUntil { wait = min(wait * 2, first * 360) }
            }
            writeStatus()
            try? await Task.sleep(for: first)
        }
        return nil
    }

    // Returns whether a permission is granted that this process can't use until it starts again.
    private func check(_ permissions: [BridgePermission]) async -> Bool {
        guard let fresh = await system.probe(permissions) else { return false }
        seen.withLock { seen in
            seen.probe.permissions.merge(fresh.permissions) { $1 }
            if permissions.contains(.mediaLibrary) { seen.probe.musicSignedIn = fresh.musicSignedIn }
        }
        writeStatus()
        let waiting = [BridgePermission.fullDiskAccess, .remindersFullAccess].filter { permission in
            fresh.permissions[permission] == .granted
                && system.probeHere([permission]).permissions[permission] != .granted
        }
        guard !waiting.isEmpty else { return false }
        if system.startedByLaunchd() { return true }
        let untold = seen.withLock { seen in
            defer { seen.told.formUnion(waiting) }
            return waiting.filter { !seen.told.contains($0) }
        }
        if !untold.isEmpty {
            say("A permission is on now that this bridge uses only once it starts again. Stop it and run it again.\n")
        }
        return false
    }

    private func serverChanged(_ state: BridgeServer.State) {
        let shown: BridgeStatus.Server
        switch state {
        case .starting: shown = .starting
        case .running(let port): shown = .running(port: port)
        case .portInUse(let port): shown = .portInUse(port: port, byBridge: false)
        case .failed(let reason): shown = .failed(reason: reason)
        case .stopped: return
        }
        let changed = seen.withLock { seen in
            defer { seen.server = shown }
            return switch (seen.server, shown) {
            case (.portInUse(let before, _), .portInUse(let now, _)): before != now
            default: seen.server != shown
            }
        }
        guard changed else { return }
        writeStatus()
        switch shown {
        case .running(let port): say("Serving on 127.0.0.1:\(port). Press Control-C to stop.\n")
        case .portInUse(let port, _):
            say(
                "apple-bridge: port \(port) is in use by another program. The bridge tries it again every "
                    + "\(configuration.portRetryInterval.components.seconds) seconds.\n")
            Task { await self.checkWhoHolds(port) }
        case .failed(let reason): say("apple-bridge: the server stopped: \(reason)\n")
        case .starting, .unknown: break
        }
    }

    private func checkWhoHolds(_ port: Int) async {
        guard (try? await BridgeClient(port: port, timeout: .seconds(5)).hello()) != nil else { return }
        let changed = seen.withLock { seen in
            guard case .portInUse(port, false) = seen.server else { return false }
            seen.server = .portInUse(port: port, byBridge: true)
            return true
        }
        if changed { writeStatus() }
    }

    func status() -> BridgeStatus {
        let approved = approvedPlugins()
        return seen.withLock { status(of: $0, approved: approved) }
    }

    // Under the lock, so an older status never replaces a newer one.
    private func writeStatus() {
        let approved = approvedPlugins()
        seen.withLock { seen in
            do {
                try status(of: seen, approved: approved).write(to: home)
            } catch {
                Log.server.error("The status couldn't be written: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func status(of seen: Seen, approved: [BridgePlugin]) -> BridgeStatus {
        BridgeStatus(
            pid: getpid(), startedAt: startedAt, updatedAt: Date(), recentStarts: seen.recentStarts, program: program,
            port: configuration.port, server: seen.server, permissions: seen.probe.permissions,
            musicSignedIn: seen.probe.musicSignedIn, approved: approved)
    }

    private func approvedPlugins() -> [BridgePlugin] {
        ((try? Approvals(home: home).load()) ?? [:]).keys.sorted { $0.rawValue < $1.rawValue }
    }
}
