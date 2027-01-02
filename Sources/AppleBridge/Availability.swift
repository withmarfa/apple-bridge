import AppleBridgeControl
import Foundation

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
                + "\(app.displayName)' app data in Privacy & Security."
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

    func notApproved(_ app: BridgedApp) -> Unavailable {
        Unavailable(
            .notSupported, message: "No plugin for \(app.displayName) is approved, so the bridge doesn't open its data."
        )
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
