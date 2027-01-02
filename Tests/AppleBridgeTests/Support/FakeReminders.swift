import AppleBridgeControl
import Foundation
import Synchronization

@testable import AppleBridge

// A reminder as the library holds it, with every field open to change, built back with its real `etag`.
struct ReminderDraft {
    var id: String
    var list: String
    var account: String? = FakeReminders.account
    var title: String?
    var notes: String?
    var completed = false
    var completionDate: String?
    var due: ReminderDate?
    var start: ReminderDate?
    var priority: Int64 = 0
    var flagged = false
    var url: String?
    var urlSource: LibraryReminder.URLSource?
    var tags: [String] = []
    var parent: String?
    var section: String?
    var repeats = false
    var alarms: [ReminderAlarm] = []

    init(id: String, list: String, title: String?) {
        self.id = id
        self.list = list
        self.title = title
    }

    init(_ reminder: LibraryReminder) {
        id = reminder.id
        list = reminder.list
        account = reminder.account
        title = reminder.title
        notes = reminder.notes
        completed = reminder.completed
        completionDate = reminder.completionDate
        due = reminder.due
        start = reminder.start
        priority = reminder.priority
        flagged = reminder.flagged
        url = reminder.url
        urlSource = reminder.urlSource
        tags = reminder.tags
        parent = reminder.parent
        section = reminder.section
        repeats = reminder.repeat != nil
        alarms = reminder.alarms
    }

    func build() -> LibraryReminder {
        let rule = ReminderRepeat.Rule(
            frequency: 0, interval: 1, firstDayOfTheWeek: 0, occurrenceCount: 0, endDate: nil, daysOfTheWeek: [],
            daysOfTheMonth: nil, daysOfTheYear: nil, weeksOfTheYear: nil, monthsOfTheYear: nil, setPositions: nil)
        var seen: Set<String> = []
        return LibraryReminder(
            id: id, list: list, account: account, title: title, notes: notes, completed: completed,
            completionDate: completionDate, due: due, start: start, priority: priority, flagged: flagged, url: url,
            urlSource: url == nil ? nil : (urlSource ?? .field),
            tags: tags.sorted().filter { seen.insert($0).inserted },
            parent: parent, section: section, position: 0,
            repeat: repeats ? ReminderRepeat(decoded: true, rules: [rule]) : nil,
            alarms: alarms, urgent: false, earlyReminders: [], attachments: [],
            creationDate: "2026-12-05T16:20:29.000Z",
            changedAt: "2026-12-05T16:20:31.250Z", unreadable: [])
    }
}

extension LibraryReminder {
    func with(_ edit: (inout ReminderDraft) -> Void) -> LibraryReminder {
        var draft = ReminderDraft(self)
        edit(&draft)
        return draft.build()
    }
}

extension LibraryList {
    func with(name: String? = nil, sections: [ReminderSection]? = nil, shared: Bool? = nil) -> LibraryList {
        let old = list
        return LibraryList(
            list: RemindersList(
                id: old.id, ckIdentifier: old.ckIdentifier, externalIdentifier: old.externalIdentifier,
                name: name ?? old.name, kind: old.kind, account: old.account, group: old.group,
                smartType: old.smartType, shared: shared ?? old.shared, readOnly: old.readOnly, color: old.color),
            sections: sections ?? self.sections)
    }
}

// A stand-in for Reminders: the database the door reads, and what the two writers do to it.
final class FakeReminders: Sendable {
    struct State {
        var reminders: [String: LibraryReminder] = [:]
        var deletedReminders: [String: String?] = [:]
        var purgedReminders: Set<String> = []
        var lists: [String: LibraryList] = [:]
        var deletedLists: Set<String> = []
        var accounts: [RemindersAccount] = [
            RemindersAccount(id: FakeReminders.account, kind: .icloud, type: 2, name: "iCloud", active: true)
        ]
        var defaultList: String? = FakeReminders.errands
        var unavailable: Unavailable?
        var transaction: Int64 = 1
        // Whether another program wrote to the row since the mark; `nil` when the history can't say.
        var othersChanged: Bool? = false

        var canCheckSharing = true
        // Lists the objects fetched in the process show as shared, whatever the database says.
        var sharedInProcess: Set<String> = []
        var basicRefusal: WriterRefusal?
        var richRefusal: WriterRefusal?
        // Parts a save reports as written and Reminders doesn't keep.
        var dropped: Set<WritePart> = []
        // How many rich saves to drop before one is kept.
        var droppedRichSaves = 0
        var deletesTakeSubtasks = true
        var dropsDeletes = false
        var dropsRenames = false
        var nextIdentifiers: [String] = []
        // The identifiers new reminders and lists take when they are saved, in place of the one fixed before.
        var savedIdentifiers: [String] = []
        var missing: [PrivateAction: [String]] = [:]
        // Runs once a save has touched a reminder or made a list, as another writer would.
        var afterSave: (@Sendable (inout State, String) -> Void)?
        // Runs between a writer's journal record and its save.
        var beforeSave: (@Sendable (inout State) -> Void)?
        // The error a create's save returns after the journal record.
        var createRefusal: WriterRefusal?
        var log: [String] = []
    }

    static let account = "0F8E2B1C-6D4A-4E7B-9A3C-5D2E1F0A9B8C"
    static let errands = "6A2C9E4F-1B3D-4C5E-8F7A-9B0C1D2E3F4A"
    static let home = "B7D1A2C3-4E5F-4A6B-8C7D-0E1F2A3B4C5D"
    static let family = "C3E5A7B9-D1F2-4B3C-9D4E-5F6A7B8C9D0E"
    static let thisWeek = "E5A7C9DB-F3B4-4D5E-9F6A-7B8C9D0E1F2A"
    static let later = "F6B8DAEC-A4C5-4E6F-8A7B-8C9D0E1F2A3B"

    let state: Mutex<State>
    // Held by a test to keep a save from returning.
    let gate = DispatchSemaphore(value: 0)
    let blocksSaves: Mutex<Bool> = Mutex(false)
    let saveStarted = DispatchSemaphore(value: 0)

    init() {
        var state = State()
        state.lists[Self.errands] = Self.list(
            Self.errands, "Errands",
            sections: [
                ReminderSection(id: Self.thisWeek, name: "This week"), ReminderSection(id: Self.later, name: "Later"),
            ])
        state.lists[Self.home] = Self.list(Self.home, "Home")
        state.lists[Self.family] = Self.list(Self.family, "Family", shared: true)
        self.state = Mutex(state)
    }

    var log: [String] { state.withLock { $0.log } }

    // A save held by `blocksSaves` has started.
    func saveHasStarted() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.saveStarted.wait()
                continuation.resume()
            }
        }
    }

    func with<Value>(_ body: (inout State) -> Value) -> Value {
        state.withLock { body(&$0) }
    }

    @discardableResult
    func add(_ reminder: LibraryReminder) -> LibraryReminder {
        state.withLock { $0.reminders[reminder.id] = reminder }
        return reminder
    }

    func reminder(_ id: String) -> LibraryReminder? {
        state.withLock { $0.reminders[id] }
    }

    func storedList(_ id: String) -> LibraryList? {
        state.withLock { $0.lists[id] }
    }

    static func list(
        _ id: String, _ name: String, sections: [ReminderSection] = [], shared: Bool = false, readOnly: Bool? = false,
        kind: RemindersList.Kind = .list
    ) -> LibraryList {
        LibraryList(
            list: RemindersList(
                id: id, ckIdentifier: id, externalIdentifier: nil, name: name, kind: kind, account: account, group: nil,
                smartType: nil, shared: shared, readOnly: readOnly, color: "#1BADF8"),
            sections: sections)
    }

    static func reminder(
        _ id: String = UUID().uuidString, list: String = FakeReminders.errands, title: String = "Collect the parcel",
        _ edit: (inout ReminderDraft) -> Void = { _ in }
    ) -> LibraryReminder {
        var draft = ReminderDraft(id: id, list: list, title: title)
        edit(&draft)
        return draft.build()
    }
}

extension FakeReminders: RemindersWriteStore {
    private func reading<Value>(_ what: String, _ body: (inout State) -> Value) throws(Unavailable) -> Value {
        let result: Result<Value, Unavailable> = state.withLock { state in
            state.log.append("read \(what)")
            if let unavailable = state.unavailable { return .failure(unavailable) }
            return .success(body(&state))
        }
        return try result.get()
    }

    func list(_ id: String) throws(Unavailable) -> LibraryList? {
        try reading("list") { $0.lists[id] }
    }

    func subtasks(of id: String) throws(Unavailable) -> [String] {
        try reading("subtasks") { state in state.reminders.values.filter { $0.parent == id }.map(\.id).sorted() }
    }

    func reminders(inList id: String) throws(Unavailable) -> [String] {
        try reading("reminders of the list") { state in
            state.reminders.values.filter { $0.list == id }.map(\.id).sorted()
        }
    }

    func reminderCount(inList id: String) throws(Unavailable) -> Int {
        try reading("count") { state in state.reminders.values.count { $0.list == id } }
    }

    func accountIsActive(_ id: String) throws(Unavailable) -> Bool {
        try reading("accounts") { state in state.accounts.contains { $0.id == id && $0.active } }
    }

    func reminder(_ id: String) throws(Unavailable) -> ReminderLookup {
        try reading("reminder") { state in
            if let reminder = state.reminders[id] { return .live(reminder) }
            if let list = state.deletedReminders[id] { return .deleted(list: list) }
            return state.purgedReminders.contains(id) ? .purged : .absent
        }
    }

    func listIsDeleted(_ id: String) throws(Unavailable) -> Bool {
        try reading("deleted list") { $0.deletedLists.contains(id) }
    }

    func historyMark() throws(Unavailable) -> HistoryMark {
        try reading("mark") { HistoryMark(transactions: ["Data-fake.sqlite": $0.transaction]) }
    }

    func othersChanged(_ target: HistoryTarget, since mark: HistoryMark) throws(Unavailable) -> Bool? {
        let what = if case .list = target { "history of the list" } else { "history of the reminder" }
        return try reading(what) { $0.othersChanged }
    }
}

extension FakeReminders: BasicWriting {
    var canCheckSharing: Bool { state.withLock { $0.canCheckSharing } }

    func defaultList() -> String? { state.withLock { $0.defaultList } }

    private func hold() {
        guard blocksSaves.withLock({ $0 }) else { return }
        saveStarted.signal()
        gate.wait()
    }

    // The writer's own check, on the list it fetched.
    private static func checkInProcess(_ list: String, _ state: State) throws(WriterRefusal) {
        guard let found = state.lists[list] else { throw .listNotFound }
        guard state.canCheckSharing else { throw .sharingUnknown }
        if found.list.shared || state.sharedInProcess.contains(list) { throw .shared }
    }

    private func writing<Value>(_ what: String, _ body: (inout State) throws(WriterRefusal) -> Value)
        throws(WriterRefusal) -> Value
    {
        state.withLock { $0.log.append("start \(what)") }
        hold()
        let result: Result<Value, WriterRefusal> = state.withLock { state in
            state.log.append(what)
            if let refusal = state.basicRefusal { return .failure(refusal) }
            do throws(WriterRefusal) {
                let value = try body(&state)
                state.transaction += 1
                return .success(value)
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    func createReminder(in list: String, _ fields: BasicChange, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    {
        try writing("basic create in \(list)") { state throws(WriterRefusal) in
            try Self.checkInProcess(list, state)
            let id = state.nextIdentifiers.isEmpty ? UUID().uuidString : state.nextIdentifiers.removeFirst()
            do {
                try beforeSave(id)
            } catch {
                throw .journal(String(describing: error))
            }
            state.beforeSave?(&state)
            if let refusal = state.createRefusal { throw refusal }
            let saved = state.savedIdentifiers.isEmpty ? id : state.savedIdentifiers.removeFirst()
            var draft = ReminderDraft(id: saved, list: list, title: "")
            try Self.apply(fields, to: &draft, dropping: state.dropped)
            state.reminders[saved] = draft.build()
            state.afterSave?(&state, saved)
            return saved
        }
    }

    func changeReminder(_ id: String, expectedList: String, _ change: BasicChange) throws(WriterRefusal) {
        try writing("basic change \(Self.names(change)) expecting \(expectedList)") { state throws(WriterRefusal) in
            // Both frameworks report success when they save onto a reminder that was just deleted.
            guard let reminder = state.reminders[id] else { return }
            guard reminder.list == expectedList else { throw .listChanged }
            try Self.checkInProcess(expectedList, state)
            if let destination = change.list { try Self.checkInProcess(destination, state) }
            var draft = ReminderDraft(reminder)
            if change.completed == true, !draft.completed, draft.repeats { throw .repeatingNeedsOccurrence }
            try Self.apply(change, to: &draft, dropping: state.dropped)
            state.reminders[id] = draft.build()
            state.afterSave?(&state, id)
        }
    }

    func deleteReminder(_ id: String, expectedList: String) throws(WriterRefusal) {
        try writing("basic delete expecting \(expectedList)") { state throws(WriterRefusal) in
            guard let reminder = state.reminders[id] else { return }
            guard reminder.list == expectedList else { throw .listChanged }
            try Self.checkInProcess(expectedList, state)
            guard !state.dropsDeletes else { return }
            state.reminders[id] = nil
            state.deletedReminders[id] = .some(nil)
            for subtask in state.reminders.values where subtask.parent == id && state.deletesTakeSubtasks {
                state.reminders[subtask.id] = nil
                state.deletedReminders[subtask.id] = .some(nil)
            }
        }
    }

    func createList(named name: String, account: String?, beforeSave: (String) throws -> Void)
        throws(WriterRefusal) -> String
    {
        try writing("basic create list") { state throws(WriterRefusal) in
            let id = state.nextIdentifiers.isEmpty ? UUID().uuidString : state.nextIdentifiers.removeFirst()
            do {
                try beforeSave(id)
            } catch {
                throw .journal(String(describing: error))
            }
            state.beforeSave?(&state)
            if let refusal = state.createRefusal { throw refusal }
            let saved = state.savedIdentifiers.isEmpty ? id : state.savedIdentifiers.removeFirst()
            state.lists[saved] = FakeReminders.list(saved, name)
            state.afterSave?(&state, saved)
            return saved
        }
    }

    func renameList(_ id: String, to name: String) throws(WriterRefusal) {
        try writing("basic rename list") { state throws(WriterRefusal) in
            try Self.checkInProcess(id, state)
            guard !state.dropsRenames, let list = state.lists[id] else { return }
            state.lists[id] = list.with(name: name)
        }
    }

    func deleteList(_ id: String) throws(WriterRefusal) {
        try writing("basic delete list") { state throws(WriterRefusal) in
            try Self.checkInProcess(id, state)
            guard !state.reminders.values.contains(where: { $0.list == id }) else { throw .listNotEmpty }
            guard !state.dropsDeletes else { return }
            state.lists[id] = nil
            state.deletedLists.insert(id)
        }
    }

    private static func names(_ change: BasicChange) -> String {
        change.parts.map(\.rawValue).joined(separator: ",")
    }

    private static func apply(_ change: BasicChange, to draft: inout ReminderDraft, dropping: Set<WritePart>)
        throws(WriterRefusal)
    {
        if let title = change.title, !dropping.contains(.title) { draft.title = title }
        if !dropping.contains(.notes) {
            switch change.notes {
            case .keep: break
            case .clear: draft.notes = ""
            case .set(let notes): draft.notes = notes
            }
        }
        if !dropping.contains(.due) {
            switch change.due {
            case .keep: break
            case .clear: draft.due = nil
            case .set(let due):
                guard DueDate.parts(due) != nil else { throw .invalidDate }
                draft.due = due
            }
        }
        if let priority = change.priority, !dropping.contains(.priority) { draft.priority = Int64(priority) }
        if !dropping.contains(.url) {
            switch change.url {
            case .keep: break
            case .clear: draft.url = nil
            case .set(let url): draft.url = url
            }
        }
        if let completed = change.completed, !dropping.contains(.completed) {
            draft.completed = completed
            draft.completionDate = completed ? "2026-12-06T10:00:00.000Z" : nil
        }
        if let occurrence = change.occurrence {
            guard draft.repeats, draft.due == occurrence else { throw .notRepeatingOccurrence }
            if !dropping.contains(.occurrence) {
                // A repeating reminder stays open and moves on a day.
                let day = (Int(occurrence.date.suffix(2)) ?? 0) + 1
                draft.due = ReminderDate(
                    date: String(occurrence.date.dropLast(2)) + String(format: "%02d", day), time: occurrence.time,
                    timeZone: occurrence.timeZone)
            }
        }
        if let list = change.list, !dropping.contains(.list) {
            draft.list = list
            draft.section = nil
        }
    }
}

extension FakeReminders: RichWriting {
    func missing(_ action: PrivateAction) -> [String] {
        state.withLock { $0.missing[action] ?? [] }
    }

    func change(_ id: String, expectedList: String, sectionOrder: [String], _ change: RichChange)
        throws(WriterRefusal)
    {
        hold()
        let result: Result<Void, WriterRefusal> = state.withLock { state in
            state.log.append(
                "rich change \(change.parts.map(\.rawValue).joined(separator: ",")) expecting \(expectedList)")
            if let refusal = state.richRefusal { return .failure(refusal) }
            guard let reminder = state.reminders[id] else { return .failure(.notFound) }
            guard reminder.list == expectedList else { return .failure(.listChanged) }
            do throws(WriterRefusal) {
                try Self.checkInProcess(expectedList, state)
            } catch {
                return .failure(error)
            }
            state.transaction += 1
            if state.droppedRichSaves > 0 {
                state.droppedRichSaves -= 1
                return .success(())
            }
            var draft = ReminderDraft(reminder)
            if !state.dropped.contains(.tags) {
                draft.tags = draft.tags.filter { tag in
                    !change.removeTags.contains { $0.compare(tag, options: .caseInsensitive) == .orderedSame }
                }
                for tag in change.addTags
                where !draft.tags.contains(where: {
                    $0.compare(tag, options: .caseInsensitive) == .orderedSame
                }) {
                    draft.tags.append(tag)
                }
            }
            if let flagged = change.flagged, !state.dropped.contains(.flagged) { draft.flagged = flagged }
            if !state.dropped.contains(.parent) {
                switch change.parent {
                case .keep: break
                case .clear: draft.parent = nil
                case .set(let parent):
                    guard let found = state.reminders[parent] else { return .failure(.parentNotFound) }
                    guard found.list == draft.list else { return .failure(.parentInAnotherList) }
                    guard found.parent == nil, !state.reminders.values.contains(where: { $0.parent == id }) else {
                        return .failure(.nestedSubtask)
                    }
                    draft.parent = parent
                    draft.section = nil
                }
            }
            if !state.dropped.contains(.section) {
                switch change.section {
                case .keep: break
                case .clear: draft.section = nil
                case .set(let name):
                    guard let list = state.lists[draft.list] else { return .failure(.listNotFound) }
                    switch SectionMatch(name, in: list.sections) {
                    case .existing(let section): draft.section = section
                    case .ambiguous: return .failure(.sectionAmbiguous)
                    case .new:
                        let section = ReminderSection(
                            id: state.nextIdentifiers.isEmpty ? UUID().uuidString : state.nextIdentifiers.removeFirst(),
                            name: name)
                        let ordered = sectionOrder.compactMap { id in list.sections.first { $0.id == id } }
                        let rest = list.sections.filter { !sectionOrder.contains($0.id) }
                        state.lists[list.list.id] = list.with(sections: ordered + rest + [section])
                        draft.section = section.id
                    }
                }
            }
            state.reminders[id] = draft.build()
            state.afterSave?(&state, id)
            return .success(())
        }
        try result.get()
    }

    func restore(_ id: String, into list: String) throws(WriterRefusal) {
        let result: Result<Void, WriterRefusal> = state.withLock { state in
            state.log.append("rich restore into \(list)")
            if let refusal = state.richRefusal { return .failure(refusal) }
            do throws(WriterRefusal) {
                try Self.checkInProcess(list, state)
            } catch {
                return .failure(error)
            }
            state.transaction += 1
            if state.droppedRichSaves > 0 {
                state.droppedRichSaves -= 1
                return .success(())
            }
            guard state.deletedReminders.removeValue(forKey: id) != nil else { return .failure(.notFound) }
            state.reminders[id] = FakeReminders.reminder(id, list: list)
            state.afterSave?(&state, id)
            return .success(())
        }
        try result.get()
    }
}

final class FakeLimit: WriteLimit, Sendable {
    let allowed: Mutex<Set<String>?>
    let fails = Mutex(false)

    init(_ lists: Set<String>? = nil) {
        allowed = Mutex(lists)
    }

    func lists() throws -> Set<String>? {
        if fails.withLock({ $0 }) { throw FixtureError("limits.json is not valid") }
        return allowed.withLock { $0 }
    }

    func add(_ list: String) throws {
        allowed.withLock { _ = $0?.insert(list) }
    }
}

final class FakeJournal: CreateJournal, Sendable {
    let entries = Mutex<[String: JournalEntry]>([:])
    let failsToRecord = Mutex(false)

    func entry(for request: String, kind: JournalKind) throws -> JournalEntry? {
        entries.withLock { $0["\(kind.rawValue) \(request)"] }
    }

    func record(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        if failsToRecord.withLock({ $0 }) { throw FixtureError("the disk is full") }
        entries.withLock { $0["\(kind.rawValue) \(request)"] = JournalEntry(id: identifier, saved: nil) }
    }

    func recordSaved(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        if failsToRecord.withLock({ $0 }) { throw FixtureError("the disk is full") }
        entries.withLock { $0["\(kind.rawValue) \(request)"] = JournalEntry(id: identifier, saved: date) }
    }
}

// The door over the fakes, as a test drives it.
struct DoorUnderTest {
    let reminders = FakeReminders()
    let limit = FakeLimit()
    let journal = FakeJournal()
    let gate: WriteGate
    let access = Shared(RemindersAuthorization.fullAccess)
    let now = Shared(Date(timeIntervalSince1970: 1_900_000_000))
    let engine: WriteEngine

    final class Shared<Value: Sendable>: Sendable {
        private let value: Mutex<Value>

        init(_ value: Value) {
            self.value = Mutex(value)
        }

        func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
            value.withLock { body(&$0) }
        }
    }

    init() {
        let reminders = self.reminders
        gate = WriteGate(missing: { reminders.missing($0) })
        let access = self.access
        var engine = WriteEngine(
            store: reminders, basic: reminders, rich: reminders, gate: gate, limit: limit, journal: journal,
            messages: AvailabilityMessages(programName: "Test Bridge"), approval: WriteApproval { true })
        engine.access = { access.withLock { $0 } }
        let now = self.now
        engine.now = { now.withLock { $0 } }
        engine.settle = Settle(attempts: 2, interval: .milliseconds(1))
        self.engine = engine
    }

    func door(deadline: Duration = .seconds(5)) -> WriteDoor {
        WriteDoor(engine: engine, gate: gate, deadline: deadline)
    }

    func send(_ route: WriteRoute, _ body: JSONValue) -> WriteAnswer {
        do {
            return engine.perform(try route.command(from: Answer.encode(body)))
        } catch {
            return .refused(.invalidRequest, error.message)
        }
    }
}

extension WriteAnswer {
    var code: String? { body.object?["code"]?.string }
    var error: String? { body.object?["error"]?.string }
    var reason: String? { body.object?["reason"]?.string }
    var reminder: [String: JSONValue]? { body.object?["reminder"]?.object }

    var notApplied: [String] {
        (body.object?["notApplied"]?.array ?? []).compactMap { part in
            guard let part = part.object, let name = part["part"]?.string, let code = part["code"]?.string else {
                return nil
            }
            return "\(name):\(code)"
        }
    }
}
