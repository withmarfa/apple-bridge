import Foundation

/// An account in Reminders, as one store holds it.
public struct RemindersAccount: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case icloud
        case other
    }

    /// The account's identifier, an uppercase UUID.
    public let id: String
    public let kind: Kind
    /// Reminders' own account type number, which `kind` names only for iCloud.
    public let type: Int64?
    public let name: String?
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

/// A list, group or smart list in Reminders.
public struct RemindersList: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case list
        case group
        case smart
    }

    /// The list's identifier, an uppercase UUID, unique across every store.
    public let id: String
    public let ckIdentifier: String?
    public let externalIdentifier: String?
    public let name: String?
    public let kind: Kind
    /// The ``RemindersAccount/id`` of the list's account, or `nil` when its account row is gone.
    public let account: String?
    /// The ``id`` of the group that holds the list.
    public let group: String?
    /// Reminders' smart list type, such as `com.apple.reminders.smartlist.custom`, for a smart list.
    public let smartType: String?
    /// Whether any sign of sharing is present; a write must refuse a shared list.
    public let shared: Bool
    public let readOnly: Bool?
    /// The list's color as `#RRGGBB`.
    public let color: String?

    public init(
        id: String, ckIdentifier: String?, externalIdentifier: String?, name: String?, kind: Kind, account: String?,
        group: String?, smartType: String?, shared: Bool, readOnly: Bool?, color: String?
    ) {
        self.id = id
        self.ckIdentifier = ckIdentifier
        self.externalIdentifier = externalIdentifier
        self.name = name
        self.kind = kind
        self.account = account
        self.group = group
        self.smartType = smartType
        self.shared = shared
        self.readOnly = readOnly
        self.color = color
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(ckIdentifier, forKey: .ckIdentifier)
        try container.encode(externalIdentifier, forKey: .externalIdentifier)
        try container.encode(name, forKey: .name)
        try container.encode(kind, forKey: .kind)
        try container.encode(account, forKey: .account)
        try container.encode(group, forKey: .group)
        try container.encode(smartType, forKey: .smartType)
        try container.encode(shared, forKey: .shared)
        try container.encode(readOnly, forKey: .readOnly)
        try container.encode(color, forKey: .color)
    }
}

/// Every account and list Reminders holds on this Mac, read as one answer.
public struct RemindersLists: Sendable, Equatable, Codable {
    public let accounts: [RemindersAccount]
    public let lists: [RemindersList]

    public init(accounts: [RemindersAccount], lists: [RemindersList]) {
        self.accounts = accounts
        self.lists = lists
    }
}
