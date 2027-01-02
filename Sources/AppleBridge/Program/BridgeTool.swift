import AppleBridgeControl
import Foundation

struct BridgeTool: Sendable {
    enum Exit: Int32 {
        case success = 0
        case failure = 1
        case usage = 2
        // The program isn't one the bridge takes, or the bridge is another app's.
        case refused = 3
        case putBack = 4
        case turnedOffInLoginItems = 5
        // launchd starts the bridge again after it exits with anything but 0.
        case restart = 75
    }

    static let usage = """
        usage: apple-bridge <command>

        Commands:
          approve <plugin>   Approve a plugin and print its new key, once, on standard output.
          revoke <plugin>    Delete a plugin's key.
          plugins            List the plugins the bridge knows and which are approved.
          status             Show the bridge's folder, service, port, permissions and approvals, and what a
                             running bridge reports.
          status --json      Print where the bridge stands as JSON, for a program.
          port [<number>]    Show the port, or set it (1024 to 65535) and restart a bridge that runs as a service.
          allow <permission> Ask the running bridge to request a permission, or open where to give it.
          limit apple-reminders --lists <id>...
                             Let the plugin write only these lists.
          limit apple-notes --folders <id>...
                             Let the plugin write only these folders.
          limit apple-music --playlists <id>...
                             Let the plugin write only these playlists.
          limit <plugin> --clear
                             Let the plugin write every list, folder or playlist it may change.
          limit <plugin>     Show the plugin's write limit.
          test reminders     Run the running bridge's self-test of every Reminders write.
          test notes         Run the running bridge's self-test of every Notes write.
          test music         Run the running bridge's self-test of every Music write.
          accept music       Serve the Music library at its size now, after songs were removed on purpose.
          install            Install or update the bridge's copy from this app. Never turns the bridge on.
          service on [--replace]
                             Run the bridge from its own copy as a service that starts at login. With
                             --replace, take over from another app's bridge or replace a newer one.
          service off        Stop the service and keep it from starting at login.
          service restart    Start the service again.
          uninstall          Turn the service off and remove the bridge's copy. Approvals stay.
          serve              Run the bridge in this terminal until it is stopped.

        Plugins: \(BridgePlugin.allCases.map(\.rawValue).joined(separator: ", "))
        Permissions: \(BridgePermission.allCases.map(\.rawValue).joined(separator: ", "))
        The bridge's folder is \(BridgeHome.environmentVariable) when it is set, except in a release build.

        """

    let environment: [String: String]
    let output: @Sendable (String) -> Void
    let errors: @Sendable (String) -> Void
    var host = HostSystem.live
    var serviceSystem = ServiceSystem.live
    var program = BridgeProgram.running()
    var stops = StopSignal()
    #if DEBUG
    var debugBuild = true
    #else
    var debugBuild = false
    #endif

    // A release build may hold the person's permissions, so it lends them to no other folder.
    var home: BridgeHome {
        debugBuild ? BridgeHome.resolve(environment: environment) : BridgeHome.resolve(environment: [:])
    }
    var service: BridgeService { BridgeService(home: home, system: serviceSystem) }

    // launchd's job names the folder the bridge serves, so a release build given another serves none.
    var launchdFailure: BridgeHost.Failure? {
        let given = BridgeHome.resolve(environment: environment)
        guard given != home, host.startedByLaunchd() else { return nil }
        return .anotherHome(
            "the job names the folder \(given.folder.path), and a release build of the bridge serves only "
                + home.folder.path)
    }

    func run(_ arguments: [String]) async -> Exit {
        // Launch Services can add a process serial number when it opens an app.
        let arguments = arguments.filter { !$0.hasPrefix("-psn_") }
        guard let command = arguments.first else { return await opened() }
        if home != BridgeHome.resolve(environment: environment) {
            errors(
                "apple-bridge: a release build of the bridge ignores \(BridgeHome.environmentVariable) and "
                    + "uses \(home.folder.path).\n")
        }
        let operands = Array(arguments.dropFirst())
        switch (command, operands.count) {
        case ("approve", 1): return approve(operands[0])
        case ("revoke", 1): return revoke(operands[0])
        case ("plugins", 0): return plugins()
        case ("status", 0): return await status()
        case ("status", 1) where operands[0] == "--json": return await statusJSON()
        case ("port", 0): return showPort()
        case ("port", 1): return await setPort(operands[0])
        case ("serve", 0): return await serve()
        case ("limit", 1...): return limit(operands)
        case ("test", 1) where operands[0] == "reminders": return await selfTest(.reminders)
        case ("test", 1) where operands[0] == "notes": return await selfTest(.notes)
        case ("test", 1) where operands[0] == "music": return await selfTest(.music)
        case ("accept", 1) where operands[0] == "music": return acceptMusic()
        case ("allow", 1): return await allow(operands[0])
        case ("install", 0): return await install()
        case ("service", 1...): return await service(operands)
        case ("uninstall", 0): return await uninstall()
        case ("probe-access", _): return probeAccess(operands)
        case ("help", 0), ("--help", 0), ("-h", 0):
            output(Self.usage)
            return .success
        default:
            errors(Self.usage)
            return .usage
        }
    }

    // System Settings opens the helper with no arguments after it quits the bridge to apply a permission.
    private func opened() async -> Exit {
        do {
            if try await service.startIfStopped(program) { return .success }
        } catch {
            errors("apple-bridge: \(describe(error))\n")
            return .failure
        }
        errors(Self.usage)
        return .usage
    }

    private func plugin(named name: String) -> BridgePlugin? {
        if let plugin = BridgePlugin(rawValue: name) { return plugin }
        errors(
            "apple-bridge: \"\(name)\" is not a plugin the bridge knows. "
                + "Known plugins: \(BridgePlugin.allCases.map(\.rawValue).joined(separator: ", ")).\n")
        return nil
    }

    // Standard output carries the key and nothing else, so it pipes straight into `marfa plugins secret`.
    private func approve(_ name: String) -> Exit {
        guard let plugin = plugin(named: name) else { return .usage }
        do {
            let key = try Approvals(home: home).approve(plugin)
            output(key.text + "\n")
            errors(
                "Approved \(plugin.rawValue) for \(plugin.app.displayName). Store the key in Marfa as the plugin's "
                    + "apple_bridge_key setting; approving again replaces it.\n")
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func revoke(_ name: String) -> Exit {
        guard let plugin = plugin(named: name) else { return .usage }
        do {
            if try Approvals(home: home).revoke(plugin) {
                errors("Revoked \(plugin.rawValue). A running bridge refuses its next request.\n")
            } else {
                errors("\(plugin.rawValue) was not approved.\n")
            }
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func plugins() -> Exit {
        let approvals: [BridgePlugin: Approval]
        do {
            approvals = try Approvals(home: home).load()
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
        for plugin in BridgePlugin.allCases {
            let state = approvals[plugin].map { "approved \($0.approvedAt.ISO8601Format())" } ?? "not approved"
            output("\(plugin.rawValue)\t\(plugin.app.displayName)\t\(state)\n")
        }
        return .success
    }

    private func acceptMusic() -> Exit {
        do {
            try MusicBaseline.forget(in: home)
            errors("The bridge serves the Music library at the size its next read finds.\n")
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func showPort() -> Exit {
        do {
            output("\(try BridgeSettings.load(from: home).port)\n")
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func setPort(_ text: String) async -> Exit {
        guard let port = Int(text), BridgeSettings.portRange.contains(port) else {
            errors("apple-bridge: the port must be a number from 1024 to 65535.\n")
            return .usage
        }
        let wasOn = if case .on = await service.state() { true } else { false }
        do {
            let status = try await service.setPort(port)
            if let status {
                errors("The bridge restarted, and it uses port \(status.port).\n")
            } else if wasOn {
                errors("The bridge uses port \(port) once it restarts. It didn't report within 30 seconds.\n")
            } else {
                errors(
                    "The bridge uses port \(port) from its next start. A bridge in a terminal uses it once it's run "
                        + "again.\n")
            }
            return .success
        } catch {
            errors("apple-bridge: \(describe(error))\n")
            return .failure
        }
    }

    private var currentStatus: BridgeStatus? {
        BridgeStatus.read(home: home).flatMap { $0.isCurrent() ? $0 : nil }
    }

    private func statusJSON() async -> Exit {
        let report = StatusReport(
            home: home, state: await service.state(), installed: service.installedCopy, status: currentStatus)
        do {
            output(try report.json())
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func status() async -> Exit {
        var healthy = true
        output("Folder: \(home.folder.path)\n")
        switch await service.state() {
        case .off: output("Service: off\n")
        case .on(let pid?): output("Service: on, running as process \(pid)\n")
        case .on(nil): output("Service: on, not running\n")
        case .newerInstalled: output("Service: on\n")
        case .turnedOffInLoginItems:
            output("Service: turned off in System Settings > General > Login Items\n")
            healthy = false
        case .carriedByAnother(let program):
            output(
                "Service: runs \(program.map { $0.bundle?.path ?? $0.executable.path } ?? "a program that's gone")\n")
        }
        let status = currentStatus
        if let status {
            let version = [status.program.version, status.program.build.map { "(\($0))" }].compactMap(\.self)
            output(
                "Program: \(([status.program.displayName] + version).joined(separator: " ")), "
                    + "\(status.program.bundle?.path ?? status.program.executable.path)\n")
            for permission in BridgePermission.allCases {
                output(
                    "  \(permission.rawValue): \(status.permissions[permission].map(\.rawValue) ?? "not checked yet")\n"
                )
            }
            if let signedIn = status.musicSignedIn {
                output("  Music: \(signedIn ? "signed in" : "not signed in to an Apple Account")\n")
            }
            if status.keepsStopping() {
                output("The bridge stopped and started \(status.recentStarts.count) times lately.\n")
                healthy = false
            }
        }

        do {
            output("Port: \(try BridgeSettings.load(from: home).port)\n")
        } catch {
            output("Port: \(BridgeProtocol.defaultPort), because the settings file is not valid: \(error)\n")
            healthy = false
        }

        var approvals: [BridgePlugin: Approval] = [:]
        do {
            approvals = try Approvals(home: home).load()
            let names = BridgePlugin.allCases.filter { approvals[$0] != nil }.map(\.rawValue)
            output("Approved plugins: \(names.isEmpty ? "none" : names.joined(separator: ", "))\n")
        } catch {
            output("Approved plugins: none, because the approvals file is not valid: \(error)\n")
            healthy = false
        }

        // Only a bridge that says it serves is asked anything: what answers on a port it doesn't hold isn't it.
        let port: Int
        switch status?.server {
        case nil:
            output("Bridge: not running\n")
            return .failure
        case .starting?:
            output("Bridge: starting\n")
            return .failure
        case .portInUse(let held, let byBridge)?:
            output(
                "Bridge: not serving, because port \(held) is in use by another \(byBridge ? "Apple bridge" : "program")\n"
            )
            return .failure
        case .failed(let reason)?:
            output("Bridge: not serving: \(reason)\n")
            return .failure
        case .unknown?:
            output("Bridge: running, in a state this version doesn't know\n")
            return .failure
        case .running(let serving)?:
            port = serving
        }
        let client = BridgeClient(port: port, timeout: .seconds(5))
        do {
            let version = try await client.hello()
            output("Bridge: running on 127.0.0.1:\(port), protocol \(version)\n")
        } catch .unreachable {
            output("Bridge: not answering on 127.0.0.1:\(port)\n")
            return .failure
        } catch {
            output("Bridge: another program answers on 127.0.0.1:\(port)\n")
            return .failure
        }

        for plugin in BridgePlugin.allCases {
            guard let approval = approvals[plugin] else { continue }
            output("\(plugin.rawValue): \(await appStatus(client: client, approval: approval, healthy: &healthy))\n")
        }
        return healthy ? .success : .failure
    }

    private func appStatus(client: BridgeClient, approval: Approval, healthy: inout Bool) async -> String {
        let reply: BridgeClient.Reply
        do {
            reply = try await client.get("/v1/status", plugin: approval.plugin, key: approval.key)
        } catch .refused {
            healthy = false
            return "refused; the running bridge has another key. Approve the plugin again."
        } catch {
            healthy = false
            return "the answer was not signed by the bridge"
        }
        guard reply.status == 200, let status = try? JSONDecoder().decode(AppStatus.self, from: reply.body) else {
            healthy = false
            return "the bridge answered \(reply.status)"
        }
        var line = "\(status.app.displayName) \(status.available ? "available" : "unavailable")"
        if let message = status.message { line += ". \(message)" }
        var permissions: [String] = []
        if let folders = status.permissions.fullDiskAccess {
            permissions.append("Full Disk Access: \(folders.rawValue)")
        }
        if let reminders = status.permissions.reminders {
            permissions.append("Reminders access: \(reminders.rawValue)")
        }
        if let automation = status.permissions.automation {
            permissions.append("control of \(status.app.displayName): \(automation.rawValue)")
        }
        line += "\n  " + permissions.joined(separator: "; ")
        if let shortcut = status.shortcut {
            line += "\n  Shortcut \"\(shortcut.name)\": \(shortcut.installed ? "added" : "not added")"
            if shortcut.installed { line += shortcut.hasRun ? ", has run" : ", hasn't run yet" }
        }
        for name in status.capabilities.keys.sorted() {
            let message = status.capabilityMessages[name].map { ". \($0)" } ?? ""
            line += "\n  Writes \(name): \(status.capabilities[name] == true ? "on" : "off")\(message)"
        }
        if let limit = status.writeLimit {
            let held =
                limit.folders.map { "\($0.count) folders" } ?? limit.lists.map { "\($0.count) lists" }
                ?? limit.playlists.map { "\($0.count) playlists" } ?? "none"
            let shown = limit.readable ? held : "can't be read, so every write is refused"
            line += "\n  Write limit: \(shown), \(limit.refused) refused"
        }
        if !status.available { healthy = false }
        return line
    }

    private func limit(_ operands: [String]) -> Exit {
        guard let plugin = plugin(named: operands[0]) else { return .usage }
        let (option, noun, form, open): (String, String, String, String)
        switch plugin.app {
        case .reminders: (option, noun, form, open) = ("--lists", "lists", "an uppercase UUID", "that isn't shared")
        case .notes: (option, noun, form, open) = ("--folders", "folders", "an identifier", "that isn't shared")
        case .music:
            (option, noun, form, open) = (
                "--playlists", "playlists", "a persistent ID of 16 hexadecimal digits", "that isn't read only"
            )
        case .voiceMemos:
            errors(
                "apple-bridge: only apple-reminders, apple-notes and apple-music write, so only they take a write "
                    + "limit.\n")
            return .usage
        }
        let limits = WriteLimits(home: home)
        let options = Array(operands.dropFirst())
        do {
            switch options.first {
            case nil:
                if let held = try limits.lists(for: plugin) {
                    output(held.sorted().joined(separator: "\n") + (held.isEmpty ? "" : "\n"))
                    errors("\(plugin.rawValue) may write \(held.count) \(noun).\n")
                } else {
                    errors("\(plugin.rawValue) may write every one of its \(noun) \(open).\n")
                }
            case "--clear" where options.count == 1:
                try limits.set(nil, for: plugin)
                errors("\(plugin.rawValue) may now write every one of its \(noun) \(open).\n")
            case option where options.count > 1:
                let held = Array(options.dropFirst())
                guard held.allSatisfy({ WriteLimits.isIdentifier($0, for: plugin) }) else {
                    errors("apple-bridge: each of the \(noun) is \(form), as the bridge serves it.\n")
                    return .usage
                }
                try limits.set(Set(held), for: plugin)
                errors("\(plugin.rawValue) may now write only these \(Set(held).count) \(noun).\n")
            default:
                errors(Self.usage)
                return .usage
            }
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func selfTest(_ app: BridgedApp) async -> Exit {
        let minutes = app == .reminders ? 3 : 5
        switch app {
        case .music:
            errors(
                "Asking the running bridge for its self-test of Music. It makes a playlist and a folder whose names "
                    + "start with \"Apple Bridge self-test\", changes only them, and deletes them after. It changes "
                    + "one song's rating and sets it back.\n")
        case .notes:
            errors(
                "Asking the running bridge for its self-test of Notes. It makes two folders whose names start with "
                    + "\"Apple Bridge self-test\", writes only to notes it makes there, and deletes them after. Notes "
                    + "keeps the deleted notes in Recently Deleted.\n")
        default:
            errors(
                "Asking the running bridge for its self-test. It makes two lists named \"Apple Bridge self-test\" "
                    + "and deletes them after.\n")
        }
        let reply: BridgeRequests.Reply
        do {
            reply = try await BridgeRequests(home: home).ask(.selfTest(app), waitingUpTo: .seconds(minutes * 60))
        } catch {
            errors("apple-bridge: \(describe(error, waited: "\(minutes) minutes"))\n")
            return .failure
        }
        guard let report = reply.selfTest else {
            errors("apple-bridge: \(reply.message ?? "the bridge didn't run the self-test.")\n")
            return .failure
        }
        for check in report.checks {
            output(
                "\(check.passed ? "pass" : "FAIL")  \(check.name)\(check.detail.isEmpty ? "" : " (\(check.detail))")\n")
        }
        let failed = report.checks.filter { !$0.passed }.count
        errors(
            failed == 0
                ? "All \(report.checks.count) checks passed on \(report.system).\n"
                : "\(failed) of \(report.checks.count) checks failed on \(report.system).\n")
        return failed == 0 ? .success : .failure
    }

    private func allow(_ name: String) async -> Exit {
        guard let permission = BridgePermission(rawValue: name) else {
            errors(
                "apple-bridge: \"\(name)\" is not a permission the bridge holds. Permissions: "
                    + "\(BridgePermission.allCases.map(\.rawValue).joined(separator: ", ")).\n")
            return .usage
        }
        switch permission {
        case .fullDiskAccess:
            errors(
                "The bridge opens Privacy & Security in System Settings and shows itself in Finder. Choose Full Disk "
                    + "Access there, and drag the bridge into the list, or turn it on if it's in the list already.\n")
        case .notesShortcut: errors("The bridge opens its shortcut in Shortcuts. Add it there.\n")
        default: errors("The bridge asks macOS for the permission. Answer the request on the screen.\n")
        }
        let reply: BridgeRequests.Reply
        do {
            reply = try await BridgeRequests(home: home).ask(.permission(permission), waitingUpTo: .seconds(120))
        } catch {
            errors("apple-bridge: \(describe(error, waited: "2 minutes"))\n")
            return .failure
        }
        if let message = reply.message {
            errors("apple-bridge: \(message)\n")
            return .failure
        }
        output("\(permission.rawValue): \(reply.status.permissions[permission].map(\.rawValue) ?? "unknown")\n")
        return .success
    }

    private func install() async -> Exit {
        guard program.bundle != nil else {
            errors("apple-bridge: only the bridge's app installs itself.\n")
            return .failure
        }
        do {
            let installation = try await service.install(program)
            let version = service.installedCopy?.version ?? "with no version"
            switch installation {
            case .installed: errors("Installed the bridge \(version) at \(home.installedProgram.path).\n")
            case .current: errors("The bridge \(version) is already installed.\n")
            case .keptNewer: errors("The installed bridge \(version) is newer than this one, so it stays.\n")
            }
            return .success
        } catch {
            errors("apple-bridge: \(describe(error))\n")
            return exit(after: error)
        }
    }

    private func exit(after error: BridgeServiceError) -> Exit {
        switch error {
        case .carriedByAnother, .signedWithoutTeam, .notSignedByTeam, .signature: .refused
        case .putBack: .putBack
        case .turnedOffInLoginItems: .turnedOffInLoginItems
        case .notOn, .notAnApp, .didNotReport, .didNotStop, .launchd, .file: .failure
        }
    }

    private func service(_ operands: [String]) async -> Exit {
        do throws(BridgeServiceError) {
            switch operands {
            case ["on"], ["on", "--replace"]:
                guard program.bundle != nil else {
                    errors(
                        "apple-bridge: only the bridge's helper app runs as a service. To run this program, use "
                            + "apple-bridge serve.\n")
                    return .failure
                }
                let replacing = operands.count == 2
                let status = try await service.turnOn(
                    program, replacingAnother: replacing, replacingNewer: replacing)
                let reported = report(
                    status, started: "The bridge runs as a service from \(home.installedProgram.path).")
                if case .newerInstalled(let copy) = await service.state(carrying: program) {
                    errors(
                        "It runs build \(copy.build ?? "") already installed, which is newer than this one. To run "
                            + "this one instead, use apple-bridge service on --replace.\n")
                }
                return reported
            case ["off"]:
                try await service.turnOff()
                errors("The bridge is off. It doesn't start at login until it's turned on again.\n")
            case ["restart"]:
                let status = try await service.restart(program)
                return report(status, started: "The bridge started again.")
            default:
                errors(Self.usage)
                return .usage
            }
            return .success
        } catch {
            errors("apple-bridge: \(describe(error))\n")
            return exit(after: error)
        }
    }

    private func report(_ status: BridgeStatus?, started: String) -> Exit {
        guard let status else {
            errors("apple-bridge: \(describe(BridgeServiceError.didNotReport))\n")
            return .failure
        }
        switch status.server {
        case .running(let port): errors("\(started) It serves on 127.0.0.1:\(port).\n")
        case .portInUse(let port, _): errors("\(started) Port \(port) is in use by another program.\n")
        case .starting, .failed, .unknown: errors("\(started)\n")
        }
        return .success
    }

    private func uninstall() async -> Exit {
        do throws(BridgeServiceError) {
            if try await service.uninstall() {
                errors(
                    "The bridge is off, its copy is gone, and macOS was asked to forget its permissions. If System "
                        + "Settings > Privacy & Security > Full Disk Access still lists the bridge, remove it there. ")
            } else {
                errors("The bridge is off, and its copy is gone. ")
            }
            errors("Approvals and settings stay in \(home.folder.path).\n")
            return .success
        } catch {
            errors("apple-bridge: \(describe(error))\n")
            return exit(after: error)
        }
    }

    // Run by the running bridge in a new process, which sees a grant made since the bridge started.
    private func probeAccess(_ names: [String]) -> Exit {
        let named = names.map(BridgePermission.init(rawValue:))
        guard !named.contains(nil) else { return .usage }
        let asked = names.isEmpty ? BridgePermission.allCases : named.compactMap(\.self)
        guard let data = try? JSONEncoder().encode(host.probeHere(asked)) else { return .failure }
        output(String(decoding: data, as: UTF8.self) + "\n")
        return .success
    }

    private func describe(_ error: any Error, waited: String = "") -> String {
        switch error {
        case BridgeRequestError.notRunning:
            "the bridge isn't running. Turn it on with apple-bridge service on, or run apple-bridge serve."
        case BridgeRequestError.timedOut: "the bridge didn't answer within \(waited)."
        case BridgeRequestError.cancelled: "stopped waiting for the bridge."
        case BridgeRequestError.file(let error): "\(error)"
        case BridgeServiceError.carriedByAnother(let program):
            "the bridge runs from \(program.bundle?.path ?? program.executable.path). To run this one instead, use "
                + "apple-bridge service on --replace."
        case BridgeServiceError.turnedOffInLoginItems:
            "the bridge is turned off in System Settings > General > Login Items. Turn it on there."
        case BridgeServiceError.notOn: "the bridge isn't on. Turn it on with apple-bridge service on."
        case BridgeServiceError.notAnApp: "only the bridge's helper app runs as a service."
        case BridgeServiceError.signedWithoutTeam:
            "this bridge isn't signed by a team, so it doesn't replace the bridge in \(home.folder.path). To install "
                + "it anyway, use apple-bridge service on --replace."
        case BridgeServiceError.signature(let reason):
            "the bridge's signature doesn't check out, so it didn't run: \(reason)"
        case BridgeServiceError.notSignedByTeam(let team):
            "this bridge is signed by \(team.map { "the team \($0)" } ?? "no team"), and the first bridge installed on a "
                + "Mac must be signed by the team \(BridgeProgram.teamIdentifier)."
        case BridgeServiceError.didNotReport:
            "the bridge is on, but it hasn't reported that it runs. Check apple-bridge status."
        case BridgeServiceError.didNotStop:
            "the bridge that was running didn't stop, so it can't start again yet. Try again in a minute."
        case BridgeServiceError.putBack(let cause, let runs):
            "the new bridge didn't start, so the one before it is back, \(runs ? "and it runs" : "but it didn't report"). "
                + "What went wrong: \(describe(cause))"
        case BridgeServiceError.launchd(let output):
            "launchd refused: \(output.trimmingCharacters(in: .whitespacesAndNewlines))"
        case BridgeServiceError.file(let error): "\(error)"
        default: "\(error)"
        }
    }

    private func serve() async -> Exit {
        var settings = BridgeSettings()
        var failing: BridgeHost.Failure?
        do {
            settings = try BridgeSettings.load(from: home)
        } catch {
            guard self.host.startedByLaunchd() else {
                errors("apple-bridge: \(error)\n")
                return .failure
            }
            failing = .settings("\(error)")
        }
        if let launchdFailure { failing = launchdFailure }
        let host = BridgeHost(
            configuration: BridgeConfiguration(
                home: home, port: settings.port,
                programName: program.bundle == nil ? "the app that runs apple-bridge" : program.displayName,
                notesWriting: .system, musicAccess: .system),
            program: program, system: self.host, say: errors)
        let running = Task { () -> Result<BridgeHost.Outcome, BridgeHost.Refusal> in
            do throws(BridgeHost.Refusal) {
                return .success(try await host.run(failing: failing))
            } catch {
                return .failure(error)
            }
        }
        stops.whenRequested { running.cancel() }
        let signals = [SIGTERM, SIGINT].map { signal in
            Darwin.signal(signal, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signal, queue: .global())
            source.setEventHandler { [stops] in stops.request(.stop) }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        switch await running.value {
        case .success(let outcome):
            return Self.exit(after: outcome, requested: stops.requested, underLaunchd: self.host.startedByLaunchd())
        case .failure(.anotherRunning):
            errors("apple-bridge: another bridge is running with the folder \(home.folder.path).\n")
            return .failure
        case .failure(.file(let error)):
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    // A quit that isn't the session ending, such as System Settings applying a permission, must not leave it stopped.
    static func exit(after outcome: BridgeHost.Outcome, requested: StopSignal.Request?, underLaunchd: Bool) -> Exit {
        switch outcome {
        case .restart: .restart
        case .failed: .failure
        case .stopped: requested == .restart && underLaunchd ? .restart : .success
        }
    }
}
