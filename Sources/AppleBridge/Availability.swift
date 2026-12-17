import Foundation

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

/// The words of each ``Unavailable`` answer, naming the program that holds the permissions.
public struct AvailabilityMessages: Sendable {
    public let programName: String

    public init(programName: String) {
        self.programName = programName
    }

    func fullDiskAccess(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .fullDiskAccess,
            message: "The bridge can't read \(app.displayName)' data. Turn on Full Disk Access for \(programName) "
                + "in System Settings > Privacy & Security > Full Disk Access, or allow its access to "
                + "\(app.displayName)' app data in Privacy & Security, then quit and reopen the bridge."
        )
    }

    func storeMissing(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .storeMissing,
            message: "\(app.displayName) has no data on this Mac yet. Open \(app.displayName) once, then try again.")
    }

    func storeShape(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .storeShape,
            message: "\(app.displayName)' database has a shape this bridge doesn't know (\(Self.systemVersion)). "
                + "Update the bridge.")
    }

    func storeBusy(_ app: BridgedApp) -> Unavailable {
        Unavailable(.storeBusy, message: "\(app.displayName)' database is busy. Try again in a moment.")
    }

    func noAccount(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .noAccount,
            message: "\(app.displayName) has no account on this Mac. Sign in to iCloud or add an account in "
                + "\(app.displayName), then try again.")
    }

    func notWriting(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .notSupported,
            message: app == .music
                ? "This bridge doesn't serve Music." : "This bridge doesn't write to \(app.displayName).")
    }

    static let systemVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var build = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("kern.osversion", &build, &size, nil, 0)
        let buildText = String(decoding: build.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion), build \(buildText)"
    }()
}
