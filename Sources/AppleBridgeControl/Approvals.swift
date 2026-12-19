import Darwin
import Foundation

/// A plugin the owner approved, with its key.
public struct Approval: Sendable, Equatable {
    public let plugin: BridgePlugin
    public let key: BridgeKey
    public let approvedAt: Date
}

/// The owner's approved plugins, kept in `plugins.json`.
///
/// A file that is not valid makes every request refused; it is never read as "everyone approved".
public struct Approvals: Sendable {
    public let home: BridgeHome

    public init(home: BridgeHome) {
        self.home = home
    }

    /// The approved plugins, or a ``BridgeFileError`` naming the file and what is wrong with it.
    public func load() throws -> [BridgePlugin: Approval] {
        guard let data = try readPrivateFile(home.approvalsFile) else { return [:] }
        return try Self.decode(data, path: home.approvalsFile.path)
    }

    /// Mints a new key for `plugin`, replacing any it had, and returns it.
    ///
    /// Refuses when `plugins.json` is not valid, so a hand-edited file is never overwritten.
    public func approve(_ plugin: BridgePlugin, now: Date = Date()) throws -> BridgeKey {
        try home.withLock(home.approveLockFile(plugin)) {
            try home.withLock {
                var approvals = try load()
                let key = BridgeKey.generate()
                approvals[plugin] = Approval(plugin: plugin, key: key, approvedAt: now)
                try save(approvals)
                return key
            }
        }
    }

    /// Mints a new key for `plugin`, gives it to `store`, and puts it in force only once `store` returns.
    ///
    /// Until then the plugin's old key keeps working, so a `store` that throws changes nothing here. Another
    /// approval or revocation of `plugin` waits until this one is done.
    public func approve(
        _ plugin: BridgePlugin, now: Date = Date(), storingKeyWith store: (BridgeKey) async throws -> Void
    ) async throws {
        let lock = home.approveLockFile(plugin)
        // flock blocks its thread, so it waits on one of its own rather than one of the cooperative pool.
        let descriptor = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try home.hold(lock) })
            }
        }
        defer { close(descriptor) }
        _ = try load()
        let key = BridgeKey.generate()
        try await store(key)
        try home.withLock {
            var approvals = try load()
            approvals[plugin] = Approval(plugin: plugin, key: key, approvedAt: now)
            try save(approvals)
        }
    }

    /// Deletes the key of `plugin`, and returns whether it had one.
    @discardableResult
    public func revoke(_ plugin: BridgePlugin) throws -> Bool {
        try home.withLock(home.approveLockFile(plugin)) {
            try home.withLock {
                var approvals = try load()
                guard approvals.removeValue(forKey: plugin) != nil else { return false }
                try save(approvals)
                return true
            }
        }
    }

    private func save(_ approvals: [BridgePlugin: Approval]) throws {
        var plugins: [String: FileEntry] = [:]
        for (plugin, approval) in approvals {
            plugins[plugin.rawValue] = FileEntry(key: approval.key.text, approvedAt: approval.approvedAt)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try home.writeAtomically(encoder.encode(FileContents(plugins: plugins)), to: home.approvalsFile)
    }

    static func decode(_ data: Data, path: String) throws -> [BridgePlugin: Approval] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let contents: FileContents
        do {
            contents = try decoder.decode(FileContents.self, from: data)
        } catch {
            throw BridgeFileError.invalid(path, "not the JSON the bridge writes")
        }
        var approvals: [BridgePlugin: Approval] = [:]
        for (name, entry) in contents.plugins {
            guard let plugin = BridgePlugin(rawValue: name) else {
                throw BridgeFileError.invalid(path, "\"\(name)\" is not a plugin the bridge knows")
            }
            guard let key = BridgeKey(text: entry.key) else {
                throw BridgeFileError.invalid(path, "the key for \(name) is malformed")
            }
            approvals[plugin] = Approval(plugin: plugin, key: key, approvedAt: entry.approvedAt)
        }
        return approvals
    }

    private struct FileContents: Codable {
        let plugins: [String: FileEntry]
    }

    private struct FileEntry: Codable {
        let key: String
        let approvedAt: Date
    }
}
