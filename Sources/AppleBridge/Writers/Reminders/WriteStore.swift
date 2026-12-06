import Foundation

struct WriteView: Sendable {
    let library: RemindersLibrary
    private let lists: [String: LibraryList]
    private let reminders: [String: LibraryReminder]
    private let children: [String: [String]]
    private let counts: [String: Int]

    init(_ library: RemindersLibrary) {
        self.library = library
        lists = Dictionary(library.lists.map { ($0.list.id, $0) }, uniquingKeysWith: { first, _ in first })
        reminders = Dictionary(library.reminders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [String: [String]] = [:]
        var counts: [String: Int] = [:]
        for reminder in library.reminders {
            if let parent = reminder.parent { children[parent, default: []].append(reminder.id) }
            counts[reminder.list, default: 0] += 1
        }
        self.children = children.mapValues { $0.sorted() }
        self.counts = counts
    }

    func list(_ id: String) -> LibraryList? { lists[id] }
    func reminder(_ id: String) -> LibraryReminder? { reminders[id] }
    func subtasks(of id: String) -> [String] { children[id] ?? [] }
    // Every live reminder in the list, completed ones and subtasks included.
    func reminderCount(inList id: String) -> Int { counts[id] ?? 0 }

    func accountIsActive(_ id: String) -> Bool {
        library.accounts.contains { $0.id == id && $0.active }
    }
}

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
