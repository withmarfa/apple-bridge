import Foundation

enum Edit<Value: Sendable & Equatable>: Sendable, Equatable {
    case keep
    case clear
    case set(Value)

    var isKeep: Bool { self == .keep }
}

struct ReminderFields: Sendable, Equatable {
    var title: String?
    var notes: Edit<String> = .keep
    var due: Edit<ReminderDate> = .keep
    var priority: Int?
    var url: Edit<String> = .keep
    var completed: Bool?
    var flagged: Bool?
    var parent: Edit<String> = .keep
    // The section's name.
    var section: Edit<String> = .keep
    var list: String?
}

enum WriteCommand: Sendable, Equatable {
    case createReminder(request: String, fields: ReminderFields, tags: [String])
    case changeReminder(
        request: String, id: String, etag: String, fields: ReminderFields, addTags: [String], removeTags: [String],
        occurrence: ReminderDate?)
    case deleteReminder(request: String, id: String, etag: String, subtasks: Set<String>)
    case restoreReminder(request: String, id: String, list: String)
    case createList(request: String, name: String, account: String?)
    case renameList(request: String, id: String, etag: String, name: String)
    case deleteList(request: String, id: String, etag: String)

    var request: String {
        switch self {
        case .createReminder(let request, _, _), .changeReminder(let request, _, _, _, _, _, _),
            .deleteReminder(let request, _, _, _), .restoreReminder(let request, _, _),
            .createList(let request, _, _), .renameList(let request, _, _, _), .deleteList(let request, _, _):
            request
        }
    }

    // A name for logs, never with content.
    var kind: String {
        switch self {
        case .createReminder: "create reminder"
        case .changeReminder: "change reminder"
        case .deleteReminder: "delete reminder"
        case .restoreReminder: "restore reminder"
        case .createList: "create list"
        case .renameList: "rename list"
        case .deleteList: "delete list"
        }
    }
}

enum WriteRoute: Sendable, Equatable {
    case createReminder
    case changeReminder(String)
    case deleteReminder(String)
    case restoreReminder(String)
    case createList
    case renameList(String)
    case deleteList(String)

    static let method = "POST"

    static func matching(path: String) -> WriteRoute? {
        let prefix = "/v1/reminders/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(
            String.init)
        switch parts.count {
        case 1:
            switch parts[0] {
            case "reminders": return .createReminder
            case "lists": return .createList
            default: return nil
            }
        case 3:
            guard Identifier.isValid(parts[1]) else { return nil }
            switch (parts[0], parts[2]) {
            case ("reminders", "change"): return .changeReminder(parts[1])
            case ("reminders", "delete"): return .deleteReminder(parts[1])
            case ("reminders", "restore"): return .restoreReminder(parts[1])
            case ("lists", "change"): return .renameList(parts[1])
            case ("lists", "delete"): return .deleteList(parts[1])
            default: return nil
            }
        default:
            return nil
        }
    }
}

enum Identifier {
    // An uppercase UUID, the one spelling the bridge serves.
    static func isValid(_ text: String) -> Bool {
        guard text.utf8.count == 36, let uuid = UUID(uuidString: text) else { return false }
        return uuid.uuidString == text
    }
}

struct InvalidRequest: Error, Equatable {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

extension WriteRoute {
    func command(from body: Data) throws(InvalidRequest) -> WriteCommand {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: body), let object = value.object else {
            throw InvalidRequest("The request body must be a JSON object.")
        }
        var fields = RequestFields(object)
        let request = try fields.requestID()
        let command: WriteCommand
        switch self {
        case .createReminder:
            var reminder = try fields.reminderFields(creating: true)
            guard reminder.title != nil else { throw InvalidRequest("A new reminder needs a title.") }
            if let list = try fields.optionalString("list") {
                reminder.list = try RequestFields.identifier(list, "list")
            }
            let tags = TagName.deduplicated(try fields.strings("tags") ?? [])
            command = .createReminder(request: request, fields: reminder, tags: tags)
        case .changeReminder(let id):
            let etag = try fields.etag()
            var reminder = ReminderFields()
            if let set = try fields.object("set") {
                var inner = RequestFields(set)
                reminder = try inner.reminderFields(creating: false)
                if let list = try inner.optionalString("list") {
                    reminder.list = try RequestFields.identifier(list, "set.list")
                }
                try inner.finish(inside: "set")
            }
            var add: [String] = []
            var remove: [String] = []
            if let tags = try fields.object("tags") {
                var inner = RequestFields(tags)
                add = TagName.deduplicated(try inner.strings("add") ?? [])
                remove = TagName.deduplicated(try inner.strings("remove") ?? [])
                try inner.finish(inside: "tags")
                let removed = Set(remove.map { $0.lowercased() })
                guard !add.contains(where: { removed.contains($0.lowercased()) }) else {
                    throw InvalidRequest("A tag can't be both added and removed.")
                }
            }
            let occurrence = try fields.date("occurrence")
            var completes: ReminderDate?
            if case .set(let date) = occurrence {
                guard reminder.completed == nil, reminder.due.isKeep else {
                    throw InvalidRequest("An occurrence can't be sent with set.completed or set.due.")
                }
                completes = date
            }
            command = .changeReminder(
                request: request, id: id, etag: etag, fields: reminder, addTags: add, removeTags: remove,
                occurrence: completes)
        case .deleteReminder(let id):
            let etag = try fields.etag()
            guard let subtasks = try fields.strings("subtasks") else {
                throw InvalidRequest("A delete names the subtasks it expects to take, in subtasks.")
            }
            command = .deleteReminder(
                request: request, id: id, etag: etag,
                subtasks: Set(
                    try subtasks.map { text throws(InvalidRequest) in
                        try RequestFields.identifier(text, "subtasks")
                    }))
        case .restoreReminder(let id):
            guard let list = try fields.optionalString("list") else {
                throw InvalidRequest("A restore names the list to restore into, in list.")
            }
            command = .restoreReminder(request: request, id: id, list: try RequestFields.identifier(list, "list"))
        case .createList:
            let name = try fields.listName()
            let account = try fields.optionalString("account")
            command = .createList(
                request: request, name: name,
                account: try account.map { text throws(InvalidRequest) in try RequestFields.identifier(text, "account")
                })
        case .renameList(let id):
            let etag = try fields.etag()
            command = .renameList(request: request, id: id, etag: etag, name: try fields.listName())
        case .deleteList(let id):
            command = .deleteList(request: request, id: id, etag: try fields.etag())
        }
        try fields.finish(inside: nil)
        return command
    }
}

struct RequestFields {
    private var remaining: [String: JSONValue]

    init(_ object: [String: JSONValue]) {
        remaining = object
    }

    static func identifier(_ text: String, _ name: String) throws(InvalidRequest) -> String {
        guard Identifier.isValid(text) else { throw InvalidRequest("\(name) must be an uppercase UUID.") }
        return text
    }

    mutating func finish(inside parent: String?) throws(InvalidRequest) {
        guard let unknown = remaining.keys.sorted().first else { return }
        let name = parent.map { "\($0).\(unknown)" } ?? unknown
        throw InvalidRequest("This route doesn't take the field \(name).")
    }

    mutating func requestID() throws(InvalidRequest) -> String {
        guard let request = try optionalString("request"), (1...64).contains(request.utf8.count),
            request.utf8.allSatisfy({ byte in
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                    || byte == 0x2d
            })
        else { throw InvalidRequest("request must be 1 to 64 letters, digits and hyphens.") }
        return request
    }

    mutating func etag() throws(InvalidRequest) -> String {
        guard let etag = try optionalString("etag"), (1...200).contains(etag.utf8.count) else {
            throw InvalidRequest("This route needs the etag of what it changes.")
        }
        return etag
    }

    mutating func listName() throws(InvalidRequest) -> String {
        guard let name = try optionalString("name"), !name.isEmpty, !name.contains(where: \.isNewline) else {
            throw InvalidRequest("A list needs a name of one line.")
        }
        return name
    }

    mutating func optionalString(_ name: String) throws(InvalidRequest) -> String? {
        switch remaining.removeValue(forKey: name) {
        case nil, .null?: return nil
        case .string(let text)?: return text
        default: throw InvalidRequest("\(name) must be a string.")
        }
    }

    mutating func object(_ name: String) throws(InvalidRequest) -> [String: JSONValue]? {
        switch remaining.removeValue(forKey: name) {
        case nil: return nil
        case .object(let object)?: return object
        default: throw InvalidRequest("\(name) must be an object.")
        }
    }

    mutating func strings(_ name: String) throws(InvalidRequest) -> [String]? {
        switch remaining.removeValue(forKey: name) {
        case nil: return nil
        case .array(let values)?:
            var strings: [String] = []
            for value in values {
                guard let text = value.string else { throw InvalidRequest("\(name) must be an array of strings.") }
                strings.append(text)
            }
            return strings
        default: throw InvalidRequest("\(name) must be an array of strings.")
        }
    }

    mutating func bool(_ name: String) throws(InvalidRequest) -> Bool? {
        switch remaining.removeValue(forKey: name) {
        case nil: return nil
        case .bool(let value)?: return value
        default: throw InvalidRequest("\(name) must be true or false.")
        }
    }

    mutating func integer(_ name: String) throws(InvalidRequest) -> Int? {
        switch remaining.removeValue(forKey: name) {
        case nil: return nil
        case .integer(let number)?: return Int(clamping: number)
        default: throw InvalidRequest("\(name) must be a whole number.")
        }
    }

    mutating func clearableString(_ name: String) throws(InvalidRequest) -> Edit<String> {
        switch remaining.removeValue(forKey: name) {
        case nil: return .keep
        case .null?: return .clear
        case .string(let text)?: return .set(text)
        default: throw InvalidRequest("\(name) must be a string or null.")
        }
    }

    mutating func date(_ name: String) throws(InvalidRequest) -> Edit<ReminderDate> {
        switch remaining.removeValue(forKey: name) {
        case nil: return .keep
        case .null?: return .clear
        case .object(let object)?:
            var inner = RequestFields(object)
            guard let date = try inner.optionalString("date") else {
                throw InvalidRequest("\(name).date must be a string.")
            }
            let value = ReminderDate(
                date: date, time: try inner.optionalString("time"), timeZone: try inner.optionalString("timeZone"))
            try inner.finish(inside: name)
            return .set(value)
        default: throw InvalidRequest("\(name) must be an object or null.")
        }
    }

    mutating func reminderFields(creating: Bool) throws(InvalidRequest) -> ReminderFields {
        var reminder = ReminderFields()
        switch remaining.removeValue(forKey: "title") {
        case nil: break
        case .string(let title)?: reminder.title = title
        default: throw InvalidRequest("title must be a string.")
        }
        reminder.notes = try clearableString("notes")
        reminder.due = try date("due")
        switch remaining.removeValue(forKey: "priority") {
        case nil: break
        case .integer(let priority)?: reminder.priority = Int(clamping: priority)
        // Not a whole number, which the door's check of the values refuses in its turn.
        case .number?: reminder.priority = -1
        default: throw InvalidRequest("priority must be a number.")
        }
        reminder.url = try clearableString("url")
        reminder.completed = try bool("completed")
        reminder.flagged = try bool("flagged")
        reminder.parent = try clearableString("parent")
        if case .set(let parent) = reminder.parent {
            reminder.parent = .set(try Self.identifier(parent, "parent"))
        }
        reminder.section = try clearableString("section")
        if case .set(let section) = reminder.section {
            guard !section.isEmpty, section.count <= 200, !section.contains(where: \.isNewline) else {
                throw InvalidRequest("section must be a name of one line, up to 200 characters.")
            }
        }
        if creating {
            // A create has nothing to clear, so `null` means the same as leaving the field out.
            if reminder.notes == .clear { reminder.notes = .keep }
            if reminder.due == .clear { reminder.due = .keep }
            if reminder.url == .clear { reminder.url = .keep }
            if reminder.parent == .clear { reminder.parent = .keep }
            if reminder.section == .clear { reminder.section = .keep }
        }
        return reminder
    }
}

enum TagName {
    // Reminders removes white space and `#` from a tag's name, which would write another tag than the one asked for.
    static func isClean(_ name: String) -> Bool {
        (1...100).contains(name.count)
            && !name.unicodeScalars.contains { $0 == "#" || $0.properties.isWhitespace }
    }

    static func deduplicated(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0.lowercased()).inserted }
    }
}

enum DueDate {
    struct Parts: Sendable, Equatable {
        var year: Int
        var month: Int
        var day: Int
        var hour: Int?
        var minute: Int?
        var timeZone: TimeZone?
    }

    static func parts(_ date: ReminderDate) -> Parts? {
        let day = date.date.utf8.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard date.date.utf8.count == 10, day.count == 3, day[0].count == 4, day[1].count == 2, day[2].count == 2,
            let year = number(day[0]), let month = number(day[1]), let dayOfMonth = number(day[2]),
            (1...9999).contains(year)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = dayOfMonth
        guard components.isValidDate(in: calendar) else { return nil }
        var parts = Parts(year: year, month: month, day: dayOfMonth)
        if let time = date.time {
            let clock = time.utf8.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            guard time.utf8.count == 5, clock.count == 2, clock[0].count == 2, clock[1].count == 2,
                let hour = number(clock[0]), let minute = number(clock[1]), (0...23).contains(hour),
                (0...59).contains(minute)
            else { return nil }
            parts.hour = hour
            parts.minute = minute
        }
        if let name = date.timeZone {
            guard date.time != nil, let zone = TimeZone(identifier: name) else { return nil }
            parts.timeZone = zone
        }
        return parts
    }

    static func message(_ date: ReminderDate) -> String {
        "The date \(date.date)\(date.time.map { " \($0)" } ?? "")\(date.timeZone.map { " \($0)" } ?? "") "
            + "isn't a day in the calendar with a time on a 24-hour clock and a time zone macOS knows."
    }

    static func isLater(_ later: ReminderDate, than earlier: ReminderDate) -> Bool {
        (later.date, later.time ?? "") > (earlier.date, earlier.time ?? "")
    }

    private static func number(_ digits: Substring.UTF8View.SubSequence) -> Int? {
        guard digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return Int(String(decoding: digits, as: UTF8.self))
    }
}
