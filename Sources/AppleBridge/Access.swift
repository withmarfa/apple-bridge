import Darwin
import EventKit
import Foundation

/// Whether the running program can read a protected folder.
public enum FolderAccess: String, Sendable, Codable {
    case granted
    case denied
    /// The folder is missing, so access cannot be told.
    case unknown
}

/// The running program's access to Reminders through EventKit.
public enum RemindersAuthorization: String, Sendable, Codable {
    case fullAccess
    case writeOnly
    case denied
    case restricted
    case notDetermined
}

/// Permission probes that never raise a prompt.
public enum Access {
    /// Lists `folder`: no API reports Full Disk Access, and a refused listing is how it shows.
    public static func folder(_ folder: URL) -> FolderAccess {
        guard let directory = opendir(folder.path) else {
            switch errno {
            case EPERM, EACCES: return .denied
            default: return .unknown
            }
        }
        closedir(directory)
        return .granted
    }

    public static func reminders() -> RemindersAuthorization {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: .fullAccess
        case .writeOnly: .writeOnly
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }
}
