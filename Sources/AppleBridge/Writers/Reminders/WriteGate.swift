import Foundation
import Synchronization

enum PrivateAction: String, Sendable, CaseIterable, Codable {
    case tags
    case flag
    case subtasks
    case sections
    case restore

    var capability: String { rawValue }

    var doing: String {
        switch self {
        case .tags: "writing tags"
        case .flag: "writing the flag"
        case .subtasks: "writing subtasks"
        case .sections: "writing sections"
        case .restore: "restoring deleted reminders"
        }
    }

    var does: String {
        switch self {
        case .tags: "write tags"
        case .flag: "write the flag"
        case .subtasks: "write subtasks"
        case .sections: "write sections"
        case .restore: "restore deleted reminders"
        }
    }
}

protocol CapabilityGate: Sendable {
    func offMessage(_ action: PrivateAction) -> String?
    func turnOff(_ action: PrivateAction)
}

final class WriteGate: CapabilityGate {
    private let missing: @Sendable (PrivateAction) -> [String]
    private let off = Mutex<Set<PrivateAction>>([])

    init(missing: @escaping @Sendable (PrivateAction) -> [String]) {
        self.missing = missing
    }

    func offMessage(_ action: PrivateAction) -> String? {
        guard missing(action).isEmpty else {
            return "This version of macOS (\(AvailabilityMessages.systemVersion)) doesn't have what the bridge "
                + "uses to \(action.does). Update the bridge."
        }
        guard off.withLock({ $0.contains(action) }) else { return nil }
        return "The bridge stopped \(action.doing), because a change it made didn't show in Reminders. To turn it "
            + "on again, run apple-bridge test reminders, or quit and reopen the bridge."
    }

    func turnOff(_ action: PrivateAction) {
        Log.writes.error("Turned off \(action.rawValue, privacy: .public): a change did not show in the read-back")
        off.withLock { _ = $0.insert(action) }
    }

    func turnOn(_ actions: some Sequence<PrivateAction>) {
        off.withLock { $0.subtract(actions) }
    }
}
