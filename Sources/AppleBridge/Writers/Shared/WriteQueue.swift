import AppleBridgeControl
import Foundation
import Synchronization

// Runs the writes given to it one at a time, each against the write deadline.
final class WriteQueue: Sendable {
    let deadline: Duration
    private let queue: DispatchQueue
    private let inFlight = Mutex<Set<String>>([])

    init(label: String = "so.marfa.apple-bridge.writes", deadline: Duration = BridgeProtocol.writeDeadline) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.deadline = deadline
    }

    enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        case neverStarted
        // The deadline passed while the write ran. It runs on, and may still be applied.
        case unknown
        // A write with the same key is still waiting or running, and may yet be applied.
        case inFlight
    }

    private enum Phase {
        case waiting
        case running
        case answered
    }

    func run<Value: Sendable>(key: String, _ work: @escaping @Sendable () -> Value) async -> Outcome<Value> {
        guard inFlight.withLock({ $0.insert(key).inserted }) else { return .inFlight }
        let cleanUp: @Sendable () -> Void = { [weak self] in self?.inFlight.withLock { _ = $0.remove(key) } }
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

    // With no deadline, for a self-test: no other write on this queue runs while it does.
    func exclusive<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}
