import Foundation

struct WritableFields: Sendable, Equatable {
    var title: String
    var notes: String
    var completed: Bool
    var due: ReminderDate?
    var priority: Int64
    var url: String?
    var urlFromAttachment: Bool
    var list: String
    var tags: [String]
    var flagged: Bool
    var parent: String?
    var section: String?
    var repeats: Bool

    init(_ reminder: LibraryReminder) {
        title = reminder.title ?? ""
        notes = reminder.notes ?? ""
        completed = reminder.completed
        due = reminder.due
        priority = reminder.priority
        url = reminder.url
        urlFromAttachment = reminder.urlSource == .attachment
        list = reminder.list
        tags = reminder.tags
        flagged = reminder.flagged
        parent = reminder.parent
        section = reminder.section
        repeats = reminder.repeat != nil
    }

    init(emptyIn list: String) {
        title = ""
        notes = ""
        completed = false
        due = nil
        priority = 0
        url = nil
        urlFromAttachment = false
        self.list = list
        tags = []
        flagged = false
        parent = nil
        section = nil
        repeats = false
    }

    func holdsTag(_ name: String) -> Bool {
        tags.contains { $0.compare(name, options: .caseInsensitive) == .orderedSame }
    }
}
