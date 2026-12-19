import Foundation

/// The bridge's settings, kept in `bridge.json`.
public struct BridgeSettings: Sendable, Equatable {
    public static let portRange = 1024...65535

    public var port: Int

    public init(port: Int = BridgeProtocol.defaultPort) {
        self.port = port
    }

    /// The saved settings, or the defaults when there is no file.
    public static func load(from home: BridgeHome) throws -> BridgeSettings {
        guard let data = try readPrivateFile(home.settingsFile) else { return BridgeSettings() }
        let contents: FileContents
        do {
            contents = try JSONDecoder().decode(FileContents.self, from: data)
        } catch {
            throw BridgeFileError.invalid(home.settingsFile.path, "not the JSON the bridge writes")
        }
        guard portRange.contains(contents.port) else {
            throw BridgeFileError.invalid(home.settingsFile.path, "the port must be from 1024 to 65535")
        }
        return BridgeSettings(port: contents.port)
    }

    /// Saves the settings; refuses a port outside ``portRange``.
    public func save(to home: BridgeHome) throws {
        guard Self.portRange.contains(port) else {
            throw BridgeFileError.invalid(home.settingsFile.path, "the port must be from 1024 to 65535")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(FileContents(port: port))
        try home.withLock { try home.writeAtomically(data, to: home.settingsFile) }
    }

    private struct FileContents: Codable {
        let port: Int
    }
}
