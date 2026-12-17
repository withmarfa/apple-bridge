import AppleBridge
import Foundation

struct BridgeTool: Sendable {
    enum Exit: Int32 {
        case success = 0
        case failure = 1
        case usage = 2
    }

    static let usage = """
        usage: apple-bridge <command>

        Commands:
          approve <plugin>   Approve a plugin and print its new key, once, on standard output.
          revoke <plugin>    Delete a plugin's key.
          plugins            List the plugins the bridge knows and which are approved.
          status             Show the bridge's folder, port, approvals and what a running bridge reports.
          port [<number>]    Show the port, or set it (1024 to 65535).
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
          serve              Run the bridge in this terminal until it is stopped.

        Plugins: \(BridgePlugin.allCases.map(\.rawValue).joined(separator: ", "))
        The bridge's folder is \(BridgeHome.environmentVariable) when it is set.

        """

    let environment: [String: String]
    let output: @Sendable (String) -> Void
    let errors: @Sendable (String) -> Void

    var home: BridgeHome { BridgeHome.resolve(environment: environment) }

    func run(_ arguments: [String]) async -> Exit {
        guard let command = arguments.first else {
            errors(Self.usage)
            return .usage
        }
        let operands = Array(arguments.dropFirst())
        switch (command, operands.count) {
        case ("approve", 1): return approve(operands[0])
        case ("revoke", 1): return revoke(operands[0])
        case ("plugins", 0): return plugins()
        case ("status", 0): return await status()
        case ("port", 0): return showPort()
        case ("port", 1): return setPort(operands[0])
        case ("serve", 0): return await serve()
        case ("limit", 1...): return limit(operands)
        case ("test", 1) where operands[0] == "reminders": return await selfTest(.reminders)
        case ("test", 1) where operands[0] == "notes": return await selfTest(.notes)
        case ("test", 1) where operands[0] == "music": return await selfTest(.music)
        case ("accept", 1) where operands[0] == "music": return acceptMusic()
        case ("help", 0), ("--help", 0), ("-h", 0):
            output(Self.usage)
            return .success
        default:
            errors(Self.usage)
            return .usage
        }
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

    private func setPort(_ text: String) -> Exit {
        guard let port = Int(text), BridgeSettings.portRange.contains(port) else {
            errors("apple-bridge: the port must be a number from 1024 to 65535.\n")
            return .usage
        }
        do {
            var settings = try BridgeSettings.load(from: home)
            settings.port = port
            try settings.save(to: home)
            errors("The bridge uses port \(port) from its next start. Quit and reopen it to use it now.\n")
            return .success
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
    }

    private func status() async -> Exit {
        var healthy = true
        output("Folder: \(home.folder.path)\n")

        let port: Int
        do {
            port = try BridgeSettings.load(from: home).port
            output("Port: \(port)\n")
        } catch {
            output("Port: \(BridgeProtocol.defaultPort), because the settings file is not valid: \(error)\n")
            port = BridgeProtocol.defaultPort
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

        let client = BridgeClient(port: port, timeout: .seconds(5))
        do {
            let version = try await client.hello()
            output("Bridge: running on 127.0.0.1:\(port), protocol \(version)\n")
        } catch .unreachable {
            output("Bridge: not running on 127.0.0.1:\(port)\n")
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
        let request: String
        do {
            request = try SelfTestFiles.ask(home: home, app: app)
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
        let minutes = app == .reminders ? 3 : 5
        switch app {
        case .music:
            errors(
                "Asked the running bridge for its self-test of Music. It makes a playlist and a folder whose names "
                    + "start with \"Apple Bridge self-test\", changes only them, and deletes them after. It changes "
                    + "one song's rating and sets it back.\n")
        case .notes:
            errors(
                "Asked the running bridge for its self-test of Notes. It makes two folders whose names start with "
                    + "\"Apple Bridge self-test\", writes only to notes it makes there, and deletes them after. Notes "
                    + "keeps the deleted notes in Recently Deleted.\n")
        default:
            errors(
                "Asked the running bridge for its self-test. It makes two lists named \"Apple Bridge self-test\" "
                    + "and deletes them after.\n")
        }
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        while Date() < deadline {
            if let report = SelfTestFiles.report(home: home, request: request) {
                for check in report.checks {
                    output(
                        "\(check.passed ? "pass" : "FAIL")  \(check.name)\(check.detail.isEmpty ? "" : " (\(check.detail))")\n"
                    )
                }
                let failed = report.checks.filter { !$0.passed }.count
                errors(
                    failed == 0
                        ? "All \(report.checks.count) checks passed on \(report.system).\n"
                        : "\(failed) of \(report.checks.count) checks failed on \(report.system).\n")
                return failed == 0 ? .success : .failure
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        errors("apple-bridge: the bridge didn't answer within \(minutes) minutes. Check that it's running.\n")
        return .failure
    }

    private func serve() async -> Exit {
        let port: Int
        do {
            port = try BridgeSettings.load(from: home).port
        } catch {
            errors("apple-bridge: \(error)\n")
            return .failure
        }
        let errors = self.errors
        let server = BridgeServer(
            configuration: BridgeConfiguration(
                home: home, port: port, programName: "the app that runs apple-bridge", notesWriting: .system,
                musicAccess: .system),
            onStateChange: { state in
                switch state {
                case .running(let port): errors("Serving on 127.0.0.1:\(port). Press Control-C to stop.\n")
                case .portInUse(let port): errors("apple-bridge: port \(port) is in use by another program.\n")
                case .failed(let reason): errors("apple-bridge: the server stopped: \(reason)\n")
                case .starting, .stopped: break
                }
            })
        do {
            try await server.run()
            return .success
        } catch {
            return .failure
        }
    }
}
