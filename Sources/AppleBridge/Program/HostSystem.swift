import AppKit
import AppleBridgeControl
import EventKit
import Foundation
import MusicKit

struct AccessProbe: Sendable, Codable, Equatable {
    var permissions: [BridgePermission: PermissionState] = [:]
    var musicSignedIn: Bool?

    // In this process. macOS may not show this process a grant made since it started.
    static func here(_ asked: [BridgePermission]) -> AccessProbe {
        var probe = AccessProbe()
        for permission in asked {
            probe.permissions[permission] = state(of: permission)
        }
        if asked.contains(.mediaLibrary) { probe.musicSignedIn = MusicAccess.system.account() != nil }
        return probe
    }

    static func state(of permission: BridgePermission) -> PermissionState {
        switch permission {
        case .fullDiskAccess:
            let folders = [
                RemindersReader.defaultStoresFolder, NotesReader.defaultFolder, VoiceMemosReader.defaultFolder,
            ]
            for folder in folders {
                switch Access.folder(folder) {
                case .granted: return .granted
                case .denied: return .denied
                case .unknown: continue
                }
            }
            return .unknown
        case .remindersFullAccess:
            switch Access.reminders() {
            case .fullAccess: return .granted
            case .writeOnly: return .addOnly
            case .denied: return .denied
            case .restricted: return .restricted
            case .notDetermined: return .notAsked
            }
        case .notesShortcut:
            switch NotesWriting.system.shortcutInstalled() {
            case true?: return .granted
            case false?: return .notAsked
            case nil: return .unknown
            }
        case .notesControl: return state(of: NotesWriting.system.control(ask: false))
        case .musicControl: return state(of: MusicAccess.system.control(ask: false))
        case .mediaLibrary:
            switch MusicAuthorization.currentStatus {
            case .authorized: return .granted
            case .denied: return .denied
            case .restricted: return .restricted
            case .notDetermined: return .notAsked
            @unknown default: return .unknown
            }
        }
    }

    private static func state(of control: AutomationAccess) -> PermissionState {
        switch control {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notAsked
        case .unknown: .unknown
        }
    }
}

struct HostSystem: Sendable {
    // Checks the permissions in a new process of the bridge, which sees a grant made since this one started.
    var probe: @Sendable (_ permissions: [BridgePermission]) async -> AccessProbe?
    var probeHere: @Sendable (_ permissions: [BridgePermission]) -> AccessProbe
    // Asks macOS for the permission, or opens where to give it; returns why it couldn't, for the person.
    var ask: @Sendable (_ permission: BridgePermission, _ program: BridgeProgram) async -> String?
    // Whether launchd started the bridge, so it starts again after it exits to use a new grant.
    var startedByLaunchd: @Sendable () -> Bool

    static let live = HostSystem(
        probe: { permissions in
            await onQueue {
                let result = AppleEvents.run(
                    BridgeProgram.running().executable.path, ["probe-access"] + permissions.map(\.rawValue),
                    input: nil, timeout: .seconds(60))
                guard result.status == 0 else { return nil }
                return try? JSONDecoder().decode(AccessProbe.self, from: Data(result.output.utf8))
            }
        },
        probeHere: AccessProbe.here,
        ask: askLive,
        startedByLaunchd: { startedByLaunchd(environment: ProcessInfo.processInfo.environment) })

    // launchd names the job in XPC_SERVICE_NAME; a process it reparented after its parent exited has another.
    static func startedByLaunchd(environment: [String: String]) -> Bool {
        environment["XPC_SERVICE_NAME"] == BridgeService.label
    }

    private static func askLive(_ permission: BridgePermission, program: BridgeProgram) async -> String? {
        switch permission {
        case .fullDiskAccess:
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([program.bundle ?? program.executable])
                if let settings = permission.settingsURL { NSWorkspace.shared.open(settings) }
            }
            return nil
        case .remindersFullAccess:
            do {
                _ = try await EKEventStore().requestFullAccessToReminders()
            } catch {
                Log.server.error("The Reminders request failed: \(String(describing: error), privacy: .public)")
                return "Reminders didn't answer. Try again."
            }
            return nil
        case .notesControl:
            _ = await onQueue { NotesWriting.system.control(ask: true) }
            return nil
        case .musicControl:
            _ = await onQueue { MusicAccess.system.control(ask: true) }
            return nil
        case .mediaLibrary:
            _ = await MusicAuthorization.request()
            return nil
        case .notesShortcut:
            return await MainActor.run { NotesShortcut.offer() }
        }
    }

    private static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

extension NotesShortcut {
    // Shortcuts refuses a shortcut that holds an action it doesn't offer, so the unsigned copy is checked first and
    // the signed one opened, which Shortcuts offers to add.
    @MainActor static func offer() -> String? {
        guard let (signed, unsigned) = bundledFiles() else {
            return "The shortcut is missing from the bridge. Install the bridge again."
        }
        if let refused = actionsNotOffered(inShortcutAt: unsigned), !refused.isEmpty {
            Log.notes.error("Shortcuts doesn't offer \(refused.joined(separator: ", "), privacy: .public)")
            return "Shortcuts on this Mac doesn't offer every action the shortcut uses. Update the bridge."
        }
        NSWorkspace.shared.open(signed)
        return nil
    }

    // Not `Bundle.module`, which stops the program when the bundle is missing. A helper app holds the package's
    // resource bundle in Contents/Resources; `swift build` puts it beside the executable.
    static func bundledFiles() -> (signed: URL, unsigned: URL)? {
        let program = BridgeProgram.running()
        let places = [
            program.bundle?.appending(path: "Contents/Resources", directoryHint: .isDirectory),
            program.executable.deletingLastPathComponent(),
        ]
        for case let place? in places {
            guard
                let bundle = Bundle(
                    url: place.appending(path: "apple-bridge_AppleBridge.bundle", directoryHint: .isDirectory)),
                let signed = bundle.url(
                    forResource: BridgePermission.notesShortcutName, withExtension: "shortcut",
                    subdirectory: "Shortcuts"),
                let unsigned = bundle.url(
                    forResource: BridgePermission.notesShortcutName + ".unsigned", withExtension: "shortcut",
                    subdirectory: "Shortcuts")
            else { continue }
            return (signed, unsigned)
        }
        return nil
    }
}
