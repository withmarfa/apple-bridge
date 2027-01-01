import Foundation

/// The lists, folders or playlists each plugin may write, kept in `limits.json`.
///
/// A plugin with no entry may write every list, folder or playlist that is not shared. A file that is not valid makes every
/// write refused; it is never read as "no limit". A change keeps an entry for a plugin this version doesn't know.
public struct WriteLimits: Sendable {
    public let home: BridgeHome

    public init(home: BridgeHome) {
        self.home = home
    }

    /// Whether `text` is an identifier `plugin` can be limited to: for Reminders, a list's uppercase UUID; for Notes,
    /// a folder's identifier as the library serves it; for Music, a playlist's persistent ID.
    public static func isIdentifier(_ text: String, for plugin: BridgePlugin) -> Bool {
        switch plugin {
        case .appleNotes: NotesIdentifier.isValid(text)
        case .appleMusic: MusicIdentifier.isValid(text)
        default: Identifier.isValid(text)
        }
    }

    /// The identifiers of the lists, folders or playlists `plugin` may write, or `nil` when the owner set no limit.
    public func lists(for plugin: BridgePlugin) throws -> Set<String>? {
        try load()[plugin]
    }

    /// Sets the limit of `plugin`, or lifts it with `nil`.
    public func set(_ lists: Set<String>?, for plugin: BridgePlugin) throws {
        try home.withLock { try save(lists, for: plugin) }
    }

    package func add(_ list: String, for plugin: BridgePlugin) throws {
        try home.withLock {
            guard let lists = try load()[plugin], !lists.contains(list) else { return }
            try save(lists.union([list]), for: plugin)
        }
    }

    private func load() throws -> [BridgePlugin: Set<String>] {
        guard let object = try home.object(in: home.limitsFile) else { return [:] }
        return try decode(object)
    }

    private func save(_ lists: Set<String>?, for plugin: BridgePlugin) throws {
        var object = try home.object(in: home.limitsFile) ?? ["limits": [String: Any]()]
        _ = try decode(object)
        var limits = object["limits"] as? [String: Any] ?? [:]
        limits[plugin.rawValue] = lists?.sorted()
        object["limits"] = limits
        try home.store(object, in: home.limitsFile)
    }

    private func decode(_ object: [String: Any]) throws -> [BridgePlugin: Set<String>] {
        let invalid = BridgeFileError.invalid(home.limitsFile.path, "not the JSON the bridge writes")
        guard let entries = object["limits"] as? [String: Any] else { throw invalid }
        var limits: [BridgePlugin: Set<String>] = [:]
        for plugin in BridgePlugin.allCases {
            guard let entry = entries[plugin.rawValue] else { continue }
            guard let lists = entry as? [String], lists.allSatisfy({ Self.isIdentifier($0, for: plugin) }) else {
                throw invalid
            }
            limits[plugin] = Set(lists)
        }
        return limits
    }
}

package protocol WriteLimit: Sendable {
    func lists() throws -> Set<String>?
    func add(_ list: String) throws
}

package struct PluginWriteLimit: WriteLimit {
    package let limits: WriteLimits
    package let plugin: BridgePlugin

    package init(limits: WriteLimits, plugin: BridgePlugin) {
        self.limits = limits
        self.plugin = plugin
    }

    package func lists() throws -> Set<String>? { try limits.lists(for: plugin) }
    package func add(_ list: String) throws { try limits.add(list, for: plugin) }
}
