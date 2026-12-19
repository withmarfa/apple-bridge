import Foundation

/// Whether the running program can read a protected folder.
public enum FolderAccess: String, Sendable, Codable {
    case granted
    case denied
    /// The folder is missing, so access cannot be told.
    case unknown
}

/// The running program's access to Reminders through EventKit.
public enum RemindersAuthorization: String, Sendable, Codable {
    case fullAccess
    case writeOnly
    case denied
    case restricted
    case notDetermined
}

/// Whether the bridge may send Apple events to an app.
public enum AutomationAccess: String, Sendable, Codable {
    case granted
    case denied
    case notDetermined
    /// The app isn't running, so macOS can't tell.
    case unknown
}

/// Why the bridge cannot read an app now, kept apart from an empty answer.
public struct Unavailable: Error, Sendable, Equatable {
    public enum Reason: String, Sendable, Codable {
        case fullDiskAccess = "full_disk_access"
        case storeMissing = "store_missing"
        case storeShape = "store_shape"
        case storeBusy = "store_busy"
        case noAccount = "no_account"
        case notSupported = "not_supported"
        case remindersAccess = "reminders_access"
        case sharingUnknown = "sharing_unknown"
        case writeFailed = "write_failed"
        case writeBusy = "write_busy"
        case shortcutMissing = "shortcut_missing"
        case notesStarting = "notes_starting"
        case notesAutomation = "notes_automation"
        case noteSettling = "note_settling"
        case musicSignedOut = "music_signed_out"
        case musicStarting = "music_starting"
        case musicAutomation = "music_automation"
        case musicBusy = "music_busy"
        case musicWriting = "music_writing"
        case musicLibraryShrank = "music_library_shrank"
    }

    public let reason: Reason
    public let message: String

    /// Whether the same request may succeed soon with nothing changed.
    public var retry: Bool {
        switch reason {
        case .storeBusy, .writeFailed, .writeBusy, .notesStarting, .noteSettling, .musicStarting, .musicBusy,
            .musicWriting:
            true
        default: false
        }
    }

    public init(_ reason: Reason, message: String) {
        self.reason = reason
        self.message = message
    }
}

package struct Hello: Codable, Equatable {
    package let bridge: String
    package let `protocol`: Int

    package init(bridge: String, protocol: Int) {
        self.bridge = bridge
        self.protocol = `protocol`
    }
}

/// What the bridge can tell a plugin about its app, from `GET /v1/status`.
public struct AppStatus: Sendable, Equatable, Codable {
    public struct Permissions: Sendable, Equatable, Codable {
        /// `nil` for Music, which the bridge reads without Full Disk Access.
        public let fullDiskAccess: FolderAccess?
        public let reminders: RemindersAuthorization?
        /// For Notes and Music, whether the bridge may control the app with Apple events.
        public var automation: AutomationAccess? = nil

        package init(
            fullDiskAccess: FolderAccess?, reminders: RemindersAuthorization?, automation: AutomationAccess? = nil
        ) {
            self.fullDiskAccess = fullDiskAccess
            self.reminders = reminders
            self.automation = automation
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(automation, forKey: .automation)
            try container.encode(fullDiskAccess, forKey: .fullDiskAccess)
            try container.encode(reminders, forKey: .reminders)
        }
    }

    /// The owner's limit on the lists or folders a plugin may write.
    public struct WriteLimit: Sendable, Equatable, Codable {
        /// For Reminders, the identifier of each list the plugin may write, sorted, or `nil` when no limit is set,
        /// it can't be read, or the app isn't Reminders.
        public var lists: [String]? = nil
        /// For Notes, the identifier of each folder the plugin may write, sorted, or `nil` when no limit is set, it
        /// can't be read, or the app isn't Notes.
        public var folders: [String]? = nil
        /// For Music, the persistent ID of each playlist the plugin may write, sorted, or `nil` when no limit is set,
        /// it can't be read, or the app isn't Music.
        public var playlists: [String]? = nil
        /// Whether the bridge can read the limit.
        ///
        /// While it can't, it refuses every write.
        public let readable: Bool
        /// How many writes the bridge refused as outside the limit since it started.
        public let refused: Int

        package init(
            lists: [String]? = nil, folders: [String]? = nil, playlists: [String]? = nil, readable: Bool, refused: Int
        ) {
            self.lists = lists
            self.folders = folders
            self.playlists = playlists
            self.readable = readable
            self.refused = refused
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(folders, forKey: .folders)
            try container.encode(lists, forKey: .lists)
            try container.encode(playlists, forKey: .playlists)
            try container.encode(readable, forKey: .readable)
            try container.encode(refused, forKey: .refused)
        }
    }

    /// The shortcut through which the bridge writes to Notes.
    public struct Shortcut: Sendable, Equatable, Codable {
        public let name: String
        /// Whether Shortcuts holds a shortcut of this name.
        public let installed: Bool
        /// Whether a write through it has shown in Notes since it was added.
        public let hasRun: Bool

        package init(name: String, installed: Bool, hasRun: Bool) {
            self.name = name
            self.installed = installed
            self.hasRun = hasRun
        }
    }

    /// A change to a Music playlist that the bridge started, didn't finish and then dropped.
    public struct DroppedChange: Sendable, Equatable, Codable {
        public enum Reason: String, Sendable, Codable {
            /// The playlist no longer exists.
            case deleted
            /// The playlist became read-only or left the owner's limit, or the folder the change moves it into is gone.
            case refused
            /// The playlist changed in Music meanwhile, so finishing would overwrite that edit.
            case changedInMusic = "changed_in_music"
            /// Music failed to finish the change three times.
            case failed
        }

        /// The `request` of the write that started the change.
        public let request: String
        public let playlist: String
        public let reason: Reason
        /// When the bridge dropped it, as an ISO 8601 instant.
        public let dropped: String

        package init(request: String, playlist: String, reason: Reason, dropped: String) {
            self.request = request
            self.playlist = playlist
            self.reason = reason
            self.dropped = dropped
        }
    }

    public let app: BridgedApp
    public let available: Bool
    public let reason: Unavailable.Reason?
    public let message: String?
    public let permissions: Permissions
    /// Features that can turn off on their own, each `true` while it works.
    public let capabilities: [String: Bool]
    /// A sentence for the owner for each capability that is `false`.
    public let capabilityMessages: [String: String]
    public let writeLimit: WriteLimit?
    /// For Notes, the shortcut it writes through; `nil` for other apps.
    public let shortcut: Shortcut?
    /// For Music, the unfinished changes the bridge dropped since it started; `nil` for other apps.
    public let droppedChanges: [DroppedChange]?

    package init(
        app: BridgedApp, available: Bool, reason: Unavailable.Reason?, message: String?, permissions: Permissions,
        capabilities: Capabilities, writeLimit: WriteLimit?, shortcut: Shortcut? = nil,
        droppedChanges: [DroppedChange]? = nil
    ) {
        self.app = app
        self.available = available
        self.reason = reason
        self.message = message
        self.permissions = permissions
        self.capabilities = Dictionary(uniqueKeysWithValues: capabilities.off.keys.map { ($0, false) })
            .merging(capabilities.on.map { ($0, true) }) { _, on in on }
        self.capabilityMessages = capabilities.off
        self.writeLimit = writeLimit
        self.shortcut = shortcut
        self.droppedChanges = droppedChanges
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(app, forKey: .app)
        try container.encode(available, forKey: .available)
        try container.encode(reason, forKey: .reason)
        try container.encode(message, forKey: .message)
        try container.encode(permissions, forKey: .permissions)
        try container.encode(capabilities, forKey: .capabilities)
        try container.encode(capabilityMessages, forKey: .capabilityMessages)
        try container.encode(droppedChanges, forKey: .droppedChanges)
        try container.encode(writeLimit, forKey: .writeLimit)
        try container.encode(shortcut, forKey: .shortcut)
    }
}

// Each capability by name: the ones that work, and for each that doesn't, why.
package struct Capabilities: Sendable, Equatable {
    package var on: Set<String>
    package var off: [String: String]

    package init(on: Set<String>, off: [String: String]) {
        self.on = on
        self.off = off
    }

    package static let none = Capabilities(on: [], off: [:])
}
