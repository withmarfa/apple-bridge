import Foundation

/// An Apple app the bridge serves.
public enum BridgedApp: String, Sendable, CaseIterable, Codable {
    case reminders
    case notes
    case voiceMemos = "voice-memos"
    case music

    public var displayName: String {
        switch self {
        case .reminders: "Reminders"
        case .notes: "Notes"
        case .voiceMemos: "Voice Memos"
        case .music: "Music"
        }
    }

    /// What the bridge needs to read this app, in the order to ask for it.
    ///
    /// Music also needs Music signed in to an Apple Account, which ``BridgeStatus/musicSignedIn`` reports.
    public var readNeeds: [BridgePermission] {
        switch self {
        case .reminders, .notes, .voiceMemos: [.fullDiskAccess]
        case .music: [.mediaLibrary, .musicControl]
        }
    }

    /// What the bridge needs, beyond ``readNeeds``, to make the changes a plugin asks of this app.
    public var changeNeeds: [BridgePermission] {
        switch self {
        case .reminders: [.remindersFullAccess]
        case .notes: [.notesShortcut, .notesControl]
        case .voiceMemos, .music: []
        }
    }
}

/// The plugins the bridge can approve, each tied to the one app it may reach.
public enum BridgePlugin: String, Sendable, CaseIterable, Codable {
    case appleReminders = "apple-reminders"
    case appleNotes = "apple-notes"
    case appleVoiceMemos = "apple-voice-memos"
    case appleMusic = "apple-music"

    /// The plugin setting that holds the key ``Approvals`` gives it.
    public static let keySetting = "apple_bridge_key"
    /// The plugin setting that holds the bridge's port, when it isn't ``BridgeProtocol/defaultPort``.
    public static let portSetting = "apple_bridge_port"

    public var app: BridgedApp {
        switch self {
        case .appleReminders: .reminders
        case .appleNotes: .notes
        case .appleVoiceMemos: .voiceMemos
        case .appleMusic: .music
        }
    }

    /// The plugin's setting that keeps it from asking for changes, or `nil` for a plugin that only reads.
    public var readOnlySetting: String? {
        switch self {
        case .appleReminders: "apple_reminders_read_only"
        case .appleNotes: "apple_notes_read_only"
        case .appleVoiceMemos: nil
        case .appleMusic: "apple_music_read_only"
        }
    }
}

/// A permission the bridge holds on this Mac, granted to the bridge's own program.
public enum BridgePermission: String, Sendable, Codable, CaseIterable, CodingKeyRepresentable {
    /// Reads the Reminders, Notes and Voice Memos data folders.
    case fullDiskAccess = "full-disk-access"
    /// Makes changes in Reminders through EventKit.
    case remindersFullAccess = "reminders"
    /// The shortcut named ``notesShortcutName`` in Shortcuts, which creates and edits notes.
    case notesShortcut = "notes-shortcut"
    /// Moves, deletes and restores notes with Apple events.
    case notesControl = "notes"
    /// Reads and changes the Music library with Apple events.
    case musicControl = "music"
    /// Reads the Music library through iTunesLibrary.
    case mediaLibrary = "media-library"

    /// The shortcut's name in Shortcuts.
    ///
    /// A changed shortcut gets a new name, so the bridge never runs an older one.
    public static let notesShortcutName = "Apple Bridge Notes 1"

    /// The System Settings pane where the person turns this permission on or off, or `nil` for the shortcut.
    public var settingsURL: URL? {
        let pane: String
        switch self {
        case .fullDiskAccess: pane = "Privacy_AllFiles"
        case .remindersFullAccess: pane = "Privacy_Reminders"
        case .notesControl, .musicControl: pane = "Privacy_Automation"
        case .mediaLibrary: pane = "Privacy_Media"
        case .notesShortcut: return nil
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }
}

/// Where a ``BridgePermission`` stands, as the bridge's own program sees it.
public enum PermissionState: String, Sendable, Codable {
    case granted
    /// Reminders allows adding reminders only, so changes to existing ones fail.
    case addOnly
    case denied
    /// This Mac's settings or a profile don't allow it.
    case restricted
    /// macOS hasn't asked yet, or the shortcut isn't in Shortcuts.
    case notAsked
    /// The bridge can't tell, such as control of an app that isn't open.
    case unknown
}
