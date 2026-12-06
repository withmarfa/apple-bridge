import AppleBridgeObjC
import EventKit
import Foundation

struct EventKitWriter: BasicWriting {
    var canCheckSharing: Bool { InProcessSharing.canCheck }

    func defaultList() -> String? {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else { return nil }
        return EKEventStore().defaultCalendarForNewReminders()?.calendarIdentifier.uppercased()
    }

    func createReminder(in list: String, _ fields: BasicChange, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    {
        let store = EKEventStore()
        let calendar = try writableCalendar(list, in: store)
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = calendar
        reminder.title = fields.title ?? ""
        try apply(fields, to: reminder, in: store, creating: true)
        let id = reminder.calendarItemIdentifier.uppercased()
        do {
            try beforeSave(id)
        } catch {
            throw .journal(String(describing: error))
        }
        try save { try store.save(reminder, commit: true) }
        return id
    }

    func changeReminder(_ id: String, expectedList: String, _ change: BasicChange) throws(WriterRefusal) {
        let store = EKEventStore()
        let reminder = try fetch(id, expectedList: expectedList, in: store)
        if let destination = change.list, destination != expectedList {
            reminder.calendar = try writableCalendar(destination, in: store)
        }
        try apply(change, to: reminder, in: store, creating: false)
        try save { try store.save(reminder, commit: true) }
    }

    func deleteReminder(_ id: String, expectedList: String) throws(WriterRefusal) {
        let store = EKEventStore()
        let reminder = try fetch(id, expectedList: expectedList, in: store)
        try save { try store.remove(reminder, commit: true) }
    }

    func createList(named name: String, account: String?, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    {
        let store = EKEventStore()
        let source: EKSource
        if let account {
            guard let found = store.sources.first(where: { $0.sourceIdentifier.uppercased() == account }) else {
                throw .accountNotFound
            }
            source = found
        } else {
            guard let fallback = store.defaultCalendarForNewReminders()?.source else { throw .accountNotFound }
            source = fallback
        }
        let calendar = EKCalendar(for: .reminder, eventStore: store)
        calendar.title = name
        calendar.source = source
        let id = calendar.calendarIdentifier.uppercased()
        do {
            try beforeSave(id)
        } catch {
            throw .journal(String(describing: error))
        }
        try save { try store.saveCalendar(calendar, commit: true) }
        let saved = calendar.calendarIdentifier.uppercased()
        guard saved == id else {
            Log.writes.error("EventKit gave a new list another identifier when it saved it")
            throw .failed("the new list's identifier changed when it was saved")
        }
        return id
    }

    func renameList(_ id: String, to name: String) throws(WriterRefusal) {
        let store = EKEventStore()
        let calendar = try writableCalendar(id, in: store)
        calendar.title = name
        try save { try store.saveCalendar(calendar, commit: true) }
    }

    func deleteList(_ id: String) throws(WriterRefusal) {
        let store = EKEventStore()
        let calendar = try writableCalendar(id, in: store)
        guard try reminderCount(in: calendar, store: store) == 0 else { throw .listNotEmpty }
        try save { try store.removeCalendar(calendar, commit: true) }
    }

    // MARK: Fields

    private func apply(_ change: BasicChange, to reminder: EKReminder, in store: EKEventStore, creating: Bool)
        throws(WriterRefusal)
    {
        if let title = change.title { reminder.title = title }
        switch change.notes {
        case .keep: break
        case .clear: reminder.notes = nil
        case .set(let notes): reminder.notes = notes
        }
        if let priority = change.priority { reminder.priority = priority }
        switch change.url {
        case .keep: break
        case .clear: reminder.url = nil
        case .set(let text):
            guard let url = URL(string: text) else { throw .failed("the URL") }
            reminder.url = url
        }
        if !change.due.isKeep {
            try setDue(change.due, on: reminder, creating: creating)
        }
        let repeats = reminder.hasRecurrenceRules
        if let occurrence = change.occurrence {
            guard repeats, !reminder.isCompleted, let due = reminder.dueDateComponents,
                ReminderDate(served: due) == occurrence
            else { throw .notRepeatingOccurrence }
            reminder.isCompleted = true
        } else if let completed = change.completed {
            if completed, !reminder.isCompleted, repeats { throw .repeatingNeedsOccurrence }
            reminder.isCompleted = completed
        }
    }

    // A start date equal to the old due date moves with it, and any other start date is set again unchanged:
    // setting only the due date leaves the start date and its time zone stale on macOS 27.0.1. Never set
    // `EKReminder.timeZone`, which moves the stored time.
    private func setDue(_ edit: Edit<ReminderDate>, on reminder: EKReminder, creating: Bool) throws(WriterRefusal) {
        let oldDue = reminder.dueDateComponents
        let oldStart = reminder.startDateComponents
        var newDue: DateComponents?
        if case .set(let date) = edit {
            guard let components = Self.components(date) else { throw .invalidDate }
            newDue = components
        }
        var newStart: DateComponents?
        if !creating, let oldStart {
            newStart = Self.sameMoment(start: oldStart, due: oldDue) ? newDue : oldStart
        } else if creating {
            newStart = newDue
        }
        let raised = ABCatchException {
            reminder.startDateComponents = nil
            reminder.dueDateComponents = newDue
            reminder.startDateComponents = newStart
        }
        if let raised { throw .exception(raised) }
        DueAlert.apply(to: reminder, oldDue: oldDue, newDue: newDue)
    }

    // Year, month and day are always set: EventKit raises an Objective-C exception for components without them.
    static func components(_ date: ReminderDate) -> DateComponents? {
        guard let parts = DueDate.parts(date) else { return nil }
        var components = DateComponents()
        components.year = parts.year
        components.month = parts.month
        components.day = parts.day
        if let hour = parts.hour, let minute = parts.minute {
            components.hour = hour
            components.minute = minute
            components.second = 0
        }
        components.timeZone = parts.timeZone
        return components
    }

    // Whether a start date is the same moment as a due date. EventKit on macOS 27.0.1 serves the start date of
    // an all-day reminder as midnight with an hour, a minute and a second, and its due date with none.
    static func sameMoment(start: DateComponents?, due: DateComponents?) -> Bool {
        guard let start, let due else { return start == nil && due == nil }
        guard start.year == due.year, start.month == due.month, start.day == due.day,
            start.timeZone?.identifier == due.timeZone?.identifier
        else { return false }
        guard due.hour != nil else {
            return (start.hour ?? 0) == 0 && (start.minute ?? 0) == 0 && (start.second ?? 0) == 0
        }
        return start.hour == due.hour && start.minute == due.minute && (start.second ?? 0) == (due.second ?? 0)
    }

    // MARK: Fetching

    private func fetch(_ id: String, expectedList: String, in store: EKEventStore) throws(WriterRefusal) -> EKReminder {
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { throw .notFound }
        guard let calendar = reminder.calendar, calendar.calendarIdentifier.uppercased() == expectedList else {
            throw .listChanged
        }
        try checkSharing(calendar)
        return reminder
    }

    private func writableCalendar(_ id: String, in store: EKEventStore) throws(WriterRefusal) -> EKCalendar {
        guard let calendar = store.calendar(withIdentifier: id), calendar.allowedEntityTypes.contains(.reminder)
        else { throw .listNotFound }
        try checkSharing(calendar)
        return calendar
    }

    private func checkSharing(_ calendar: EKCalendar) throws(WriterRefusal) {
        switch InProcessSharing.of(calendar) {
        case .notShared: break
        case .shared: throw .shared
        case .unknown: throw .sharingUnknown
        }
    }

    private func reminderCount(in calendar: EKCalendar, store: EKEventStore) throws(WriterRefusal) -> Int {
        let done = DispatchSemaphore(value: 0)
        let count = CountBox()
        store.fetchReminders(matching: store.predicateForReminders(in: [calendar])) { reminders in
            count.set(reminders?.count)
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success, let value = count.value else {
            throw .failed("the list's reminders couldn't be counted")
        }
        return value
    }

    private func save(_ body: () throws -> Void) throws(WriterRefusal) {
        var failure: (any Error)?
        let raised = ABCatchException {
            do {
                try body()
            } catch {
                failure = error
            }
        }
        if let raised { throw .exception(raised) }
        if let failure {
            let error = failure as NSError
            throw .failed("\(error.domain) \(error.code)")
        }
    }
}

private final class CountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int?

    var value: Int? { lock.withLock { stored } }

    func set(_ value: Int?) {
        lock.withLock { stored = value }
    }
}

extension ReminderDate {
    init?(served components: DateComponents) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = components.timeZone ?? TimeZone(identifier: "UTC") ?? .gmt
        var parts = components
        parts.calendar = nil
        guard let instant = calendar.date(from: parts) else { return nil }
        let normal = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: instant)
        guard let year = normal.year, let month = normal.month, let day = normal.day else { return nil }
        let date = String(format: "%04d-%02d-%02d", year, month, day)
        guard components.hour != nil, let hour = normal.hour, let minute = normal.minute else {
            self.init(date: date, time: nil, timeZone: nil)
            return
        }
        self.init(
            date: date, time: String(format: "%02d:%02d", hour, minute), timeZone: components.timeZone?.identifier)
    }
}
