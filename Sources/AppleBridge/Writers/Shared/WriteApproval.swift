import Synchronization

// Lets one app's writes in while a plugin for it is approved. A write that has started is finished whatever becomes
// of the approval, so whatever it reads or changes asks `allows`, never the approvals. One write at a time.
final class WriteApproval: Sendable {
    private let approved: @Sendable () -> Bool
    private let running = Mutex(false)

    init(_ approved: @escaping @Sendable () -> Bool) {
        self.approved = approved
    }

    var isWriting: Bool { running.withLock { $0 } }

    func allows() -> Bool { isWriting || approved() }

    // `nil` when no plugin is approved, and nothing ran.
    func write<Value>(_ body: () -> Value) -> Value? {
        guard approved() else { return nil }
        running.withLock { $0 = true }
        defer { running.withLock { $0 = false } }
        return body()
    }
}
