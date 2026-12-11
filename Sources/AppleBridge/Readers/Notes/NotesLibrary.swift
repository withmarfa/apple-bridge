import Foundation

/// An account in Notes.
public struct NotesAccount: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case icloud
        case local
        case other
    }

    /// The account's identifier, as Notes stores it: an uppercase UUID, or a name such as `LocalAccount`.
    public let id: String
    public let kind: Kind
    /// Notes' own account type number, which `kind` names only for iCloud.
    public let type: Int64?
    public let name: String?
    /// `false` once Notes has marked the account for deletion.
    public let active: Bool

    public init(id: String, kind: Kind, type: Int64?, name: String?, active: Bool) {
        self.id = id
        self.kind = kind
        self.type = type
        self.name = name
        self.active = active
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(type, forKey: .type)
        try container.encode(name, forKey: .name)
        try container.encode(active, forKey: .active)
    }
}

/// A folder of notes, other than Recently Deleted and the smart folders.
public struct NotesFolder: Sendable, Equatable, Codable {
    /// The folder's identifier, as Notes stores it: an uppercase UUID, or a name such as `DefaultFolder-CloudKit`.
    public let id: String
    public let name: String
    /// The ``NotesAccount/id`` of the folder's account, or `nil` when its account row is gone.
    public let account: String?
    /// The `id` of the folder that holds this one, or `nil` at the top and when the bridge doesn't serve the parent.
    public let parent: String?
    /// Whether the folder or any folder above it carries a sign of sharing or is one the bridge can't read or serve.
    public let shared: Bool

    public init(id: String, name: String, account: String?, parent: String?, shared: Bool) {
        self.id = id
        self.name = name
        self.account = account
        self.parent = parent
        self.shared = shared
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(account, forKey: .account)
        try container.encode(parent, forKey: .parent)
        try container.encode(shared, forKey: .shared)
    }
}

/// What the bridge could not read of a note, other than that the note is locked.
public enum NotesUnreadable: String, Sendable, Codable, Comparable {
    /// The note's text is missing from this Mac or in a form the bridge can't decode.
    case body
    /// An attachment the note's text names that holds a file has no file on this Mac, or its file can't be read whole.
    case attachments

    public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
}

/// A note as the library serves it.
public struct NotesNote: Sendable, Equatable, Codable {
    /// The note's identifier, an uppercase UUID that stays the same on every device.
    public let id: String
    /// The ``NotesAccount/id`` of the account that holds the note.
    public let account: String?
    /// The ``NotesFolder/id`` of the folder that holds the note.
    public let folder: String
    /// The note's first line.
    public let title: String
    /// The note's text after its first line, as Markdown. `nil` for a locked note and when ``unreadable`` has `body`.
    public let body: String?
    public let created: String?
    public let modified: String?
    public let pinned: Bool
    public let locked: Bool
    /// Whether the note, its folder or any folder above it carries a sign of sharing.
    public let shared: Bool
    /// The note's tags without their `#`, in the order they first appear, each once.
    public let tags: [String]
    /// The identifiers of the notes this note links to, in the order the links first appear, each once.
    public let links: [String]
    public let unreadable: [NotesUnreadable]
    /// A hash of the note's row, its attachment rows and the attachments with no file on this Mac, which changes when any of them does.
    public let etag: String

    public init(
        id: String, account: String?, folder: String, title: String, body: String?, created: String?,
        modified: String?, pinned: Bool, locked: Bool, shared: Bool, tags: [String], links: [String],
        unreadable: [NotesUnreadable], etag: String
    ) {
        self.id = id
        self.account = account
        self.folder = folder
        self.title = title
        self.body = body
        self.created = created
        self.modified = modified
        self.pinned = pinned
        self.locked = locked
        self.shared = shared
        self.tags = tags
        self.links = links
        self.unreadable = unreadable
        self.etag = etag
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(account, forKey: .account)
        try container.encode(folder, forKey: .folder)
        try container.encode(title, forKey: .title)
        try container.encode(body, forKey: .body)
        try container.encode(created, forKey: .created)
        try container.encode(modified, forKey: .modified)
        try container.encode(pinned, forKey: .pinned)
        try container.encode(locked, forKey: .locked)
        try container.encode(shared, forKey: .shared)
        try container.encode(tags, forKey: .tags)
        try container.encode(links, forKey: .links)
        try container.encode(unreadable, forKey: .unreadable)
        try container.encode(etag, forKey: .etag)
    }
}

/// A file attached to a note, as the library describes it.
public struct NotesAttachment: Sendable, Equatable, Codable {
    /// The attachment's identifier, an uppercase UUID.
    public let id: String
    /// The ``NotesNote/id`` of the note the attachment belongs to.
    public let note: String
    /// The file's name.
    public let name: String
    public let mimeType: String
    /// The file's length in bytes.
    public let size: Int64
    /// The SHA-256 of the whole file, in lowercase hexadecimal.
    public let sha256: String

    public init(id: String, note: String, name: String, mimeType: String, size: Int64, sha256: String) {
        self.id = id
        self.note = note
        self.name = name
        self.mimeType = mimeType
        self.size = size
        self.sha256 = sha256
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(note, forKey: .note)
        try container.encode(name, forKey: .name)
        try container.encode(mimeType, forKey: .mimeType)
        try container.encode(size, forKey: .size)
        try container.encode(sha256, forKey: .sha256)
    }
}

/// Everything Notes holds on this Mac that the bridge serves, read as one answer.
public struct NotesLibrary: Sendable, Equatable {
    public let accounts: [NotesAccount]
    public let folders: [NotesFolder]
    public let notes: [NotesNote]
    /// The files of the notes, in the order of the notes and, within a note, of its text.
    public let attachments: [NotesAttachment]
    /// Equal to what ``NotesReader/revision()`` answers for the same state of the store.
    public let revision: String
}
