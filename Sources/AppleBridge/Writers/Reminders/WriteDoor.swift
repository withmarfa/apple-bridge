import Foundation
import Synchronization

final class WriteDoor: Sendable {
    let engine: WriteEngine
    let gate: WriteGate
    let deadline: Duration
    private let queue = DispatchQueue(label: "so.marfa.apple-bridge.writes", qos: .userInitiated)
    private let inFlight = Mutex<Set<String>>([])

    init(engine: WriteEngine, gate: WriteGate, deadline: Duration = BridgeProtocol.writeDeadline) {
        self.engine = engine
        self.gate = gate
        self.deadline = deadline
    }

    func answer(_ route: WriteRoute, body: Data) async -> WriteAnswer {
        let command: WriteCommand
        do throws(InvalidRequest) {
            command = try route.command(from: body)
        } catch {
            return .refused(.invalidRequest, error.message)
        }
        // A write whose first try is still waiting or running may yet be applied, so its retry can't be answered.
        let key = "\(command.kind) \(command.request)"
        guard inFlight.withLock({ $0.insert(key).inserted }) else { return .outcomeUnknown }
        let engine = self.engine
        let outcome = await run {
            engine.perform(command)
        } finally: { [weak self] in
            self?.inFlight.withLock { _ = $0.remove(key) }
        }
        switch outcome {
        case .finished(let answer):
            return answer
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

    // Runs on the write queue, so no other write runs while the self-test does.
    func selfTest(request: String) async -> SelfTestReport {
        await withCheckedContinuation { continuation in
            queue.async {
                var test = SelfTest(door: self)
                continuation.resume(returning: test.run(request: request))
            }
        }
    }

    private enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        case neverStarted
        // The deadline passed while the write ran. It runs on, and may still be applied.
        case unknown
    }

    private enum Phase {
        case waiting
        case running
        case answered
    }

    private func run<Value: Sendable>(
        _ work: @escaping @Sendable () -> Value, finally cleanUp: @escaping @Sendable () -> Void
    ) async -> Outcome<Value> {
        let phase = Mutex(Phase.waiting)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<Value>, Never>) in
            queue.async {
                let starts = phase.withLock { phase -> Bool in
                    guard phase == .waiting else { return false }
                    phase = .running
                    return true
                }
                guard starts else { return }
                let value = work()
                cleanUp()
                let answers = phase.withLock { phase -> Bool in
                    defer { phase = .answered }
                    return phase == .running
                }
                if answers { continuation.resume(returning: .finished(value)) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + deadline / .seconds(1)) {
                let expired = phase.withLock { phase -> Phase? in
                    guard phase != .answered else { return nil }
                    defer { phase = .answered }
                    return phase
                }
                switch expired {
                case .waiting?:
                    cleanUp()
                    continuation.resume(returning: .neverStarted)
                case .running?:
                    continuation.resume(returning: .unknown)
                case .answered?, nil:
                    break
                }
            }
        }
    }
}
