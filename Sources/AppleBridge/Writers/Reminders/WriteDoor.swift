import AppleBridgeControl
import Foundation

final class WriteDoor: Sendable {
    let engine: WriteEngine
    let gate: WriteGate
    let queue: WriteQueue

    init(engine: WriteEngine, gate: WriteGate, queue: WriteQueue) {
        self.engine = engine
        self.gate = gate
        self.queue = queue
    }

    convenience init(engine: WriteEngine, gate: WriteGate, deadline: Duration = BridgeProtocol.writeDeadline) {
        self.init(engine: engine, gate: gate, queue: WriteQueue(deadline: deadline))
    }

    func answer(_ route: WriteRoute, body: Data) async -> WriteAnswer {
        let command: WriteCommand
        do throws(InvalidRequest) {
            command = try route.command(from: body)
        } catch {
            return .refused(.invalidRequest, error.message)
        }
        let engine = self.engine
        switch await queue.run(key: "reminders \(command.kind) \(command.request)", { engine.perform(command) }) {
        case .finished(let answer):
            return answer
        case .inFlight:
            return .outcomeUnknown
        case .neverStarted:
            Log.writes.notice("A \(command.kind, privacy: .public) never started before the deadline")
            return .unavailable(engine.messages.writeBusy())
        case .unknown:
            Log.writes.error("A \(command.kind, privacy: .public) did not finish before the deadline")
            return .outcomeUnknown
        }
    }

    func capabilities() -> Capabilities {
        var capabilities = Capabilities.none
        let names = ["write"] + PrivateAction.allCases.map(\.capability)
        guard engine.access() == .fullAccess else {
            let message = engine.messages.remindersAccess().message
            capabilities.off = Dictionary(uniqueKeysWithValues: names.map { ($0, message) })
            return capabilities
        }
        if !engine.basic.canCheckSharing {
            capabilities.off["write"] = engine.messages.sharingUnknown().message
        } else if !limitIsReadable {
            capabilities.off["write"] =
                WriteEngine.limitUnreadable + " Correct or remove limits.json in the bridge's "
                + "folder, or set the limit again with apple-bridge limit."
        } else {
            capabilities.on.insert("write")
        }
        for action in PrivateAction.allCases {
            if let message = gate.offMessage(action) {
                capabilities.off[action.capability] = message
            } else {
                capabilities.on.insert(action.capability)
            }
        }
        return capabilities
    }

    func writeLimit() -> AppStatus.WriteLimit {
        do {
            return AppStatus.WriteLimit(
                lists: try engine.limit.lists()?.sorted(), readable: true, refused: engine.outsideLimit.value)
        } catch {
            return AppStatus.WriteLimit(lists: nil, readable: false, refused: engine.outsideLimit.value)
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

    func selfTest(request: String) async -> SelfTestReport {
        await queue.exclusive {
            var test = SelfTest(door: self)
            return test.run(request: request)
        }
    }
}
