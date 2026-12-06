import Foundation

struct BasicChange: Sendable, Equatable {
    var title: String?
    var notes: Edit<String> = .keep
    var due: Edit<ReminderDate> = .keep
    var priority: Int?
    var url: Edit<String> = .keep
    var completed: Bool?
    var occurrence: ReminderDate?
    var list: String?

    var isEmpty: Bool { self == BasicChange() }

    var parts: [WritePart] {
        var parts: [WritePart] = []
        if title != nil { parts.append(.title) }
        if !notes.isKeep { parts.append(.notes) }
        if !due.isKeep { parts.append(.due) }
        if priority != nil { parts.append(.priority) }
        if !url.isKeep { parts.append(.url) }
        if completed != nil { parts.append(.completed) }
        if occurrence != nil { parts.append(.occurrence) }
        if list != nil { parts.append(.list) }
        return parts
    }
}

struct RichChange: Sendable, Equatable {
    var addTags: [String] = []
    var removeTags: [String] = []
    var flagged: Bool?
    var parent: Edit<String> = .keep
    // The section's name.
    var section: Edit<String> = .keep

    var isEmpty: Bool { self == RichChange() }

    var parts: [WritePart] {
        var parts: [WritePart] = []
        if !addTags.isEmpty || !removeTags.isEmpty { parts.append(.tags) }
        if flagged != nil { parts.append(.flagged) }
        if !parent.isKeep { parts.append(.parent) }
        if !section.isKeep { parts.append(.section) }
        return parts
    }

    func keeping(_ kept: Set<WritePart>) -> RichChange {
        var change = self
        if !kept.contains(.tags) {
            change.addTags = []
            change.removeTags = []
        }
        if !kept.contains(.flagged) { change.flagged = nil }
        if !kept.contains(.parent) { change.parent = .keep }
        if !kept.contains(.section) { change.section = .keep }
        return change
    }
}

enum WriterRefusal: Error, Sendable, Equatable {
    case notFound
    // The fetched reminder is in another list than the database named.
    case listChanged
    case listNotFound
    case shared
    case sharingUnknown
    case repeatingNeedsOccurrence
    case notRepeatingOccurrence
    case nestedSubtask
    case sectionOnSubtask
    case parentNotFound
    case parentInAnotherList
    case sectionAmbiguous
    case listNotEmpty
    case accountNotFound
    case invalidDate
    case unsupported(String)
    case failed(String)
    case exception(String)
    case journal(String)
}

// The public writer. Every call makes its own store object and keeps none. A create returns the identifier the new
// reminder or list holds after its save, which can differ from the one `beforeSave` was given.
protocol BasicWriting: Sendable {
    var canCheckSharing: Bool { get }
    func defaultList() -> String?
    func createReminder(in list: String, _ fields: BasicChange, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    func changeReminder(_ id: String, expectedList: String, _ change: BasicChange) throws(WriterRefusal)
    func deleteReminder(_ id: String, expectedList: String) throws(WriterRefusal)
    func createList(named name: String, account: String?, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    func renameList(_ id: String, to name: String) throws(WriterRefusal)
    func deleteList(_ id: String) throws(WriterRefusal)
}

// The private writer. Every call makes its own store object and keeps none.
protocol RichWriting: Sendable {
    func missing(_ action: PrivateAction) -> [String]
    // `sectionOrder` is the list's sections as the database orders them, kept when a section is made.
    func change(_ id: String, expectedList: String, sectionOrder: [String], _ change: RichChange)
        throws(WriterRefusal)
    func restore(_ id: String, into list: String) throws(WriterRefusal)
}
