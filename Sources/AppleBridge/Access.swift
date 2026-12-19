import AppleBridgeControl
import Darwin
import EventKit
import Foundation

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

    /// The identifier of the list new reminders go to, or `nil` without full access to Reminders.
    public static func defaultRemindersList() -> String? {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return nil }
        return EKEventStore().defaultCalendarForNewReminders()?.calendarIdentifier.uppercased()
    }

    /// The Mac's IANA time zone as it is now, not as it was when the program started.
    public static func timeZone() -> String {
        NSTimeZone.resetSystemTimeZone()
        return TimeZone.current.identifier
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
