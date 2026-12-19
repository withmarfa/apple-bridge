import Foundation

/// The lists, folders or playlists each plugin may write, kept in `limits.json`.
///
/// A plugin with no entry may write every list, folder or playlist that is not shared. A file that is not valid makes every
/// write refused; it is never read as "no limit".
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
        try home.withLock {
            var limits = try load()
            limits[plugin] = lists
            try save(limits)
        }
    }

    package func add(_ list: String, for plugin: BridgePlugin) throws {
        try home.withLock {
            var limits = try load()
            guard var lists = limits[plugin], !lists.contains(list) else { return }
            lists.insert(list)
            limits[plugin] = lists
            try save(limits)
        }
    }

    private func load() throws -> [BridgePlugin: Set<String>] {
        guard let data = try readPrivateFile(home.limitsFile) else { return [:] }
        let invalid = BridgeFileError.invalid(home.limitsFile.path, "not the JSON the bridge writes")
        guard let contents = try? JSONDecoder().decode(FileContents.self, from: data) else { throw invalid }
        var limits: [BridgePlugin: Set<String>] = [:]
        for (name, lists) in contents.limits {
            guard let plugin = BridgePlugin(rawValue: name), lists.allSatisfy({ Self.isIdentifier($0, for: plugin) })
            else {
                throw invalid
            }
            limits[plugin] = Set(lists)
        }
        return limits
    }

    private func save(_ limits: [BridgePlugin: Set<String>]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let contents = FileContents(
            limits: Dictionary(uniqueKeysWithValues: limits.map { ($0.key.rawValue, $0.value.sorted()) }))
        try home.writeAtomically(encoder.encode(contents), to: home.limitsFile)
    }

    private struct FileContents: Codable {
        let limits: [String: [String]]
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
