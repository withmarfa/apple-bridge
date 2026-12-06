import EventKit
import Foundation

// The alert at a timed due date. Reminders keeps it as an alarm, not as part of the due date: a due date
// written through EventKit gets none of its own.
enum DueAlert {
    static func apply(to reminder: EKReminder, oldDue: DateComponents?, newDue: DateComponents?) {
        let alarms = reminder.alarms ?? []
        if alarms.contains(where: isRelativeZero) { return }
        if let oldDue, oldDue.hour != nil, let alert = alarms.first(where: { isDated($0, at: oldDue) }) {
            reminder.removeAlarm(alert)
        }
        guard let newDue, newDue.hour != nil, let alarm = alarm(for: newDue) else { return }
        if (reminder.alarms ?? []).contains(where: { isDated($0, at: newDue) }) { return }
        reminder.addAlarm(alarm)
    }

    // Reminders' own alert is a dated alarm in the due date's form. On macOS 27.0.1 EventKit stores a dated
    // alarm as a floating time on the Mac's clock, which is that form for a floating due date only; for a due
    // date in a zone it would fire at another instant once the Mac changes zone, so a relative alarm of 0, which
    // Reminders also holds, is written instead.
    static func alarm(for due: DateComponents) -> EKAlarm? {
        if due.timeZone != nil { return EKAlarm(relativeOffset: 0) }
        return instant(due).map { EKAlarm(absoluteDate: $0) }
    }

    static func isRelativeZero(_ alarm: EKAlarm) -> Bool {
        alarm.absoluteDate == nil && alarm.structuredLocation == nil && alarm.relativeOffset == 0
    }

    static func isDated(_ alarm: EKAlarm, at due: DateComponents) -> Bool {
        guard let date = alarm.absoluteDate, let instant = instant(due) else { return false }
        return abs(date.timeIntervalSince(instant)) < 1
    }

    // A floating time is meant in the Mac's own zone.
    static func instant(_ due: DateComponents) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = due.timeZone ?? .current
        var parts = due
        parts.calendar = nil
        return calendar.date(from: parts)
    }
}
