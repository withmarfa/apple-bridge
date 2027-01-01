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
/// A file that is not valid makes every request refused; it is never read as "everyone approved". A plugin or a
/// field this version doesn't know is left out of what it reads, and kept in the file by every change.
public struct Approvals: Sendable {
    public let home: BridgeHome

    public init(home: BridgeHome) {
        self.home = home
    }

    /// The approved plugins, or a ``BridgeFileError`` naming the file and what is wrong with it.
    public func load() throws -> [BridgePlugin: Approval] {
        guard let object = try home.object(in: home.approvalsFile) else { return [:] }
        return try decode(object)
    }

    /// Mints a new key for `plugin`, replacing any it had, and returns it.
    ///
    /// Refuses when `plugins.json` is not valid, so a hand-edited file is never overwritten.
    public func approve(_ plugin: BridgePlugin, now: Date = Date()) throws -> BridgeKey {
        try home.withLock(home.approveLockFile(plugin)) {
            try home.withLock {
                let key = BridgeKey.generate()
                try save(key, for: plugin, at: now)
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
        try home.withLock { try save(key, for: plugin, at: now) }
    }

    /// Deletes the key of `plugin`, and returns whether it had one.
    @discardableResult
    public func revoke(_ plugin: BridgePlugin) throws -> Bool {
        try home.withLock(home.approveLockFile(plugin)) {
            try home.withLock {
                guard try load()[plugin] != nil else { return false }
                try change { $0[plugin.rawValue] = nil }
                return true
            }
        }
    }

    private func save(_ key: BridgeKey, for plugin: BridgePlugin, at now: Date) throws {
        try change { plugins in
            var entry = plugins[plugin.rawValue] as? [String: Any] ?? [:]
            entry["key"] = key.text
            entry["approvedAt"] = now.ISO8601Format()
            plugins[plugin.rawValue] = entry
        }
    }

    private func change(_ body: (inout [String: Any]) -> Void) throws {
        var object = try home.object(in: home.approvalsFile) ?? ["plugins": [String: Any]()]
        _ = try decode(object)
        var plugins = object["plugins"] as? [String: Any] ?? [:]
        body(&plugins)
        object["plugins"] = plugins
        try home.store(object, in: home.approvalsFile)
    }

    private func decode(_ object: [String: Any]) throws -> [BridgePlugin: Approval] {
        let path = home.approvalsFile.path
        guard let plugins = object["plugins"] as? [String: Any] else {
            throw BridgeFileError.invalid(path, "not the JSON the bridge writes")
        }
        var approvals: [BridgePlugin: Approval] = [:]
        for plugin in BridgePlugin.allCases {
            guard let value = plugins[plugin.rawValue] else { continue }
            guard let entry = value as? [String: Any], let text = entry["key"] as? String,
                let approvedAt = (entry["approvedAt"] as? String).flatMap({ try? Date($0, strategy: .iso8601) })
            else { throw BridgeFileError.invalid(path, "not the JSON the bridge writes") }
            guard let key = BridgeKey(text: text) else {
                throw BridgeFileError.invalid(path, "the key for \(plugin.rawValue) is malformed")
            }
            approvals[plugin] = Approval(plugin: plugin, key: key, approvedAt: approvedAt)
        }
        return approvals
    }
}
