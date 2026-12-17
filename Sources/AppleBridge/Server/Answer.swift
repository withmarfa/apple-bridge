import Foundation

enum Answer {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func errorBody(code: String, message: String) -> Data {
        encode(ErrorBody(error: code, message: message))
    }

    static func unavailableBody(_ unavailable: Unavailable) -> Data {
        encode(
            UnavailableBody(
                error: "unavailable", reason: unavailable.reason.rawValue, message: unavailable.message,
                retry: unavailable.retry))
    }

    static func encode(_ value: some Encodable) -> Data {
        // Every value encoded here is built from strings, numbers and booleans, which always encode.
        (try? encoder().encode(value)) ?? Data(#"{"error":"internal"}"#.utf8)
    }

    private struct ErrorBody: Encodable {
        let error: String
        let message: String
    }

    private struct UnavailableBody: Encodable {
        let error: String
        let reason: String
        let message: String
        let retry: Bool
    }
}

struct NotesAccounts: Encodable {
    let accounts: [NotesAccount]
}

struct Hello: Codable, Equatable {
    let bridge: String
    let `protocol`: Int
}

/// What the bridge can tell a plugin about its app, from `GET /v1/status`.
public struct AppStatus: Sendable, Equatable, Codable {
    public struct Permissions: Sendable, Equatable, Codable {
        /// `nil` for Music, which the bridge reads without Full Disk Access.
        public let fullDiskAccess: FolderAccess?
        public let reminders: RemindersAuthorization?
        /// For Notes and Music, whether the bridge may control the app with Apple events.
        public var automation: AutomationAccess? = nil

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

    init(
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
struct Capabilities: Sendable, Equatable {
    var on: Set<String>
    var off: [String: String]

    static let none = Capabilities(on: [], off: [:])
}
