import os

// Never an item's content or a key: names, counts and reasons only.
enum Log {
    static let subsystem = "so.marfa.apple-bridge"
    static let server = Logger(subsystem: subsystem, category: "server")
    static let auth = Logger(subsystem: subsystem, category: "auth")
    static let reminders = Logger(subsystem: subsystem, category: "reminders")
    static let notes = Logger(subsystem: subsystem, category: "notes")
    static let voiceMemos = Logger(subsystem: subsystem, category: "voice-memos")
    static let music = Logger(subsystem: subsystem, category: "music")
    static let writes = Logger(subsystem: subsystem, category: "writes")
}
