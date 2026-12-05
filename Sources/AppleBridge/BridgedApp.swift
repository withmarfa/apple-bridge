/// An Apple app the bridge serves.
public enum BridgedApp: String, Sendable, CaseIterable, Codable {
    case reminders
    case notes
    case voiceMemos = "voice-memos"

    public var displayName: String {
        switch self {
        case .reminders: "Reminders"
        case .notes: "Notes"
        case .voiceMemos: "Voice Memos"
        }
    }
}

/// The plugins the bridge can approve, each tied to the one app it may reach.
public enum BridgePlugin: String, Sendable, CaseIterable, Codable {
    case appleReminders = "apple-reminders"
    case appleNotes = "apple-notes"
    case appleVoiceMemos = "apple-voice-memos"

    public var app: BridgedApp {
        switch self {
        case .appleReminders: .reminders
        case .appleNotes: .notes
        case .appleVoiceMemos: .voiceMemos
        }
    }
}
