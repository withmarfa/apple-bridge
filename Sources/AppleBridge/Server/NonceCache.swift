import AppleBridgeControl
import Synchronization

// The nonces of verified requests whose timestamps are still inside the window, kept per plugin so
// one key that fills its cache refuses only itself. An entry is dropped only once its timestamp is
// outside the window, when a replay of it is refused as stale anyway; a full cache refuses new
// requests rather than forget a nonce that could still be replayed.
final class NonceCache: Sendable {
    enum Outcome: Equatable {
        case recorded
        case reused
        case full
    }

    private let capacity: Int
    private let window: Int64
    private let entries = Mutex<[String: [String: Int64]]>([:])

    init(capacity: Int = 10_000, window: Int64 = BridgeProtocol.timestampWindow) {
        self.capacity = capacity
        self.window = window
    }

    func record(plugin: String, nonce: String, timestamp: Int64, now: Int64) -> Outcome {
        entries.withLock { all in
            if all[plugin]?[nonce] != nil { return .reused }
            if (all[plugin]?.count ?? 0) >= capacity {
                all[plugin] = all[plugin]?.filter { abs(now - $0.value) <= window }
                if (all[plugin]?.count ?? 0) >= capacity { return .full }
            }
            all[plugin, default: [:]][nonce] = timestamp
            return .recorded
        }
    }
}
