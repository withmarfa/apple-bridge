import AppleBridgeControl
import Foundation

final class NotesWriteDoor: Sendable {
    let engine: NotesWriteEngine
    let queue: WriteQueue

    init(engine: NotesWriteEngine, queue: WriteQueue) {
        self.engine = engine
        self.queue = queue
    }

    func answer(_ route: NotesWriteRoute, body: Data) async -> WriteAnswer {
        let command: NotesWriteCommand
        do throws(InvalidRequest) {
            command = try route.command(from: body)
        } catch {
            return .refused(.invalidRequest, error.message)
        }
        let engine = self.engine
        switch await queue.run(key: "notes \(command.kind) \(command.request)", { engine.perform(command) }) {
        case .finished(let answer):
            return answer
        case .inFlight:
            return .notesOutcomeUnknown
        case .neverStarted:
            Log.writes.notice("A \(command.kind, privacy: .public) never started before the deadline")
            return .unavailable(engine.messages.writeBusy())
        case .unknown:
            Log.writes.error("A \(command.kind, privacy: .public) did not finish before the deadline")
            return .notesOutcomeUnknown
        }
    }

    // `write` covers every change through the shortcut; `move` covers move, delete and restore.
    func capabilities(installed: Set<String>?, automation: AutomationAccess) -> Capabilities {
        var capabilities = Capabilities.none
        let limitOff =
            limitIsReadable
            ? nil
            : WriteEngine.limitUnreadable + " Correct or remove limits.json in the bridge's folder, or set the limit "
                + "again with apple-bridge limit."
        if let limitOff {
            capabilities.off["write"] = limitOff
        } else if installed == nil {
            capabilities.off["write"] = "The bridge couldn't ask Shortcuts for its shortcuts."
        } else if installed?.contains(BridgePermission.notesShortcutName) != true {
            capabilities.off["write"] = engine.messages.shortcutMissing(BridgePermission.notesShortcutName).message
        } else {
            capabilities.on.insert("write")
        }
        if let limitOff {
            capabilities.off["move"] = limitOff
        } else if automation != .granted {
            capabilities.off["move"] = engine.messages.notesAutomation(automation).message
        } else {
            capabilities.on.insert("move")
        }
        return capabilities
    }

    func shortcut(installed: Set<String>?) -> AppStatus.Shortcut {
        AppStatus.Shortcut(
            name: BridgePermission.notesShortcutName,
            installed: installed?.contains(BridgePermission.notesShortcutName) == true,
            hasRun: engine.record.hasRun(BridgePermission.notesShortcutName))
    }

    func writeLimit() -> AppStatus.WriteLimit {
        do {
            return AppStatus.WriteLimit(
                folders: try engine.limit.lists()?.sorted(), readable: true, refused: engine.outsideLimit.value)
        } catch {
            return AppStatus.WriteLimit(readable: false, refused: engine.outsideLimit.value)
        }
    }

    private var limitIsReadable: Bool {
        do {
            _ = try engine.limit.lists()
            return true
        } catch {
            return false
        }
    }

    // Find Notes in a shortcut finds nothing while Notes is closed (macOS 27.0.1).
    func keepNotesRunning() {
        guard !engine.system.notesIsRunning() else { return }
        Log.writes.info("Opening Notes in the background for writes")
        engine.system.launchNotes()
    }

    func selfTest(request: String) async -> SelfTestReport {
        await queue.exclusive {
            var test = NotesSelfTest(engine: self.engine)
            return test.run(request: request)
        }
    }
}
