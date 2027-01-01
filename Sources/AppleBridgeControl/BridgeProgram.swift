import Darwin
import Foundation

/// A bridge program: a helper app whose executable is `apple-bridge`, or the bare executable.
public struct BridgeProgram: Sendable, Equatable, Codable {
    public static let executableName = "apple-bridge"
    /// The team that signs the bridge's releases; a fork that signs its own puts its team here.
    public static let teamIdentifier = "JCVH9W76MS"

    /// The helper app, or `nil` for an executable outside any app.
    public let bundle: URL?
    public let executable: URL
    public let bundleIdentifier: String?
    /// The name System Settings lists it by.
    public let displayName: String
    public let version: String?
    public let build: String?

    /// Reads the app at `bundle` from its `Info.plist`; `nil` when it is not an app with an executable.
    public init?(helperAt bundle: URL) {
        let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
        guard let data = try? Data(contentsOf: contents.appending(path: "Info.plist", directoryHint: .notDirectory)),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let name = info["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/")
        else { return nil }
        let executable = contents.appending(path: "MacOS/\(name)", directoryHint: .notDirectory)
        guard access(executable.path, X_OK) == 0 else { return nil }
        self.bundle = bundle.standardizedFileURL
        self.executable = executable.standardizedFileURL
        self.bundleIdentifier = info["CFBundleIdentifier"] as? String
        self.displayName =
            (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
            ?? bundle.deletingPathExtension().lastPathComponent
        self.version = info["CFBundleShortVersionString"] as? String
        self.build = info["CFBundleVersion"] as? String
    }

    package init(bareExecutable executable: URL) {
        self.bundle = nil
        self.executable = executable.standardizedFileURL
        self.bundleIdentifier = nil
        self.displayName = Self.executableName
        self.version = nil
        self.build = nil
    }

    /// The helper app in the `Contents/Helpers` folder of `app` whose executable is `apple-bridge`.
    public static func carried(by app: Bundle = .main) -> BridgeProgram? {
        let helpers = app.bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        let entries = (try? FileManager.default.contentsOfDirectory(at: helpers, includingPropertiesForKeys: nil)) ?? []
        return
            entries
            .filter { $0.pathExtension == "app" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .lazy
            .compactMap(BridgeProgram.init(helperAt:))
            .first { $0.executable.lastPathComponent == executableName }
    }

    // The running process, with links resolved, so a link to the program finds the app around it.
    package static func running() -> BridgeProgram {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size) + 1)
        _NSGetExecutablePath(&path, &size)
        let executable = realpath(path, nil).map { resolved in
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: false)
        }
        let found = executable ?? URL(fileURLWithPath: Self.text(path), isDirectory: false)
        let macOS = found.deletingLastPathComponent()
        let bundle = macOS.deletingLastPathComponent().deletingLastPathComponent()
        if macOS.lastPathComponent == "MacOS", bundle.pathExtension == "app",
            let program = BridgeProgram(helperAt: bundle), program.executable == found.standardizedFileURL
        {
            return program
        }
        return BridgeProgram(bareExecutable: found)
    }

    package static func text(_ characters: [CChar]) -> String {
        String(decoding: characters.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
