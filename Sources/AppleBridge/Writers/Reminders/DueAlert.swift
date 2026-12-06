import EventKit
import Foundation

// The alert at a timed due date. Reminders keeps it as an alarm, not as part of the due date: a due date
// written through EventKit gets none of its own.
enum DueAlert {
    static func apply(to reminder: EKReminder, oldDue: DateComponents?, newDue: DateComponents?) {
        let plan = plan(reminder.alarms ?? [], oldDue: oldDue, newDue: newDue)
        for alarm in plan.remove { reminder.removeAlarm(alarm) }
        if let alarm = plan.add { reminder.addAlarm(alarm) }
    }

    // The bridge's own alert is the alarm 0 seconds from a timed due date, or the dated alarm at a floating due
    // time. It follows the due date: kept while the new due date wants the same form, replaced by the right form,
    // and removed when the due date is cleared or becomes all-day. No other alarm is touched.
    static func plan(_ alarms: [EKAlarm], oldDue: DateComponents?, newDue: DateComponents?)
        -> (remove: [EKAlarm], add: EKAlarm?)
    {
        let oldTimed = oldDue.map { $0.hour != nil } ?? false
        let own = alarms.filter { alarm in
            guard let oldDue, oldTimed else { return false }
            return isRelativeZero(alarm) || (oldDue.timeZone == nil && isDated(alarm, at: oldDue))
        }
        guard let newDue, newDue.hour != nil else { return (own, nil) }
        if newDue.timeZone != nil {
            let relative = own.filter(isRelativeZero)
            let others = alarms.filter { alarm in !own.contains { $0 === alarm } }
            let remove = own.filter { !isRelativeZero($0) }
            let held = !relative.isEmpty || others.contains { isRelativeZero($0) || isDated($0, at: newDue) }
            return (remove, held ? nil : alarm(for: newDue))
        }
        let others = alarms.filter { alarm in !own.contains { $0 === alarm } }
        let held = others.contains { isDated($0, at: newDue) }
        return (own, held ? nil : alarm(for: newDue))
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
