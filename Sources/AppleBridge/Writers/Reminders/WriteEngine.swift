import Foundation
import Synchronization

struct Settle: Sendable {
    var attempts = 8
    var interval: Duration = .milliseconds(125)
}

final class RefusalCount: Sendable {
    private let count = Mutex(0)

    var value: Int { count.withLock { $0 } }

    func add() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}

// One call is one write, run to its answer on the calling thread; `WriteDoor` runs them one at a time.
struct WriteEngine: Sendable {
    let store: any RemindersWriteStore
    let basic: any BasicWriting
    let rich: any RichWriting
    let gate: any CapabilityGate
    let limit: any WriteLimit
    let journal: any CreateJournal
    let messages: AvailabilityMessages
    var access: @Sendable () -> RemindersAuthorization = { Access.reminders() }
    var settle = Settle()
    var outsideLimit = RefusalCount()

    private struct Stop: Error {
        let answer: WriteAnswer

        init(_ answer: WriteAnswer) {
            self.answer = answer
        }

        static func refused(_ code: Refusal, _ message: String) -> Stop {
            Stop(.refused(code, message))
        }
    }

    func perform(_ command: WriteCommand) -> WriteAnswer {
        do throws(Stop) {
            guard access() == .fullAccess else { throw Stop(.unavailable(messages.remindersAccess())) }
            switch command {
            case .createReminder(let request, let fields, let tags):
                return try createReminder(request: request, fields: fields, tags: tags)
            case .changeReminder(_, let id, let etag, let fields, let addTags, let removeTags, let occurrence):
                return try changeReminder(
                    id, etag: etag, fields: fields, addTags: addTags, removeTags: removeTags, occurrence: occurrence)
            case .deleteReminder(_, let id, let etag, let subtasks):
                return try deleteReminder(id, etag: etag, expected: subtasks)
            case .restoreReminder(_, let id, let list):
                return try restoreReminder(id, into: list)
            case .createList(let request, let name, let account):
                return try createList(request: request, name: name, account: account)
            case .renameList(_, let id, let etag, let name):
                return try renameList(id, etag: etag, name: name)
            case .deleteList(_, let id, let etag):
                return try deleteList(id, etag: etag)
            }
        } catch {
            return error.answer
        }
    }

    // MARK: Reminders

    private func createReminder(request: String, fields: ReminderFields, tags: [String]) throws(Stop) -> WriteAnswer {
        let wanted = RichChange(addTags: tags, flagged: fields.flagged, parent: fields.parent, section: fields.section)
        if let recorded = try journaled(request, .reminder) {
            switch try read({ () throws(Unavailable) in try store.reminder(recorded) }) {
            case .live(let existing):
                return try finishAlreadyMade(existing, wanted: wanted)
            case .deleted, .purged, .unlisted:
                return .ok([
                    "id": .string(recorded), "list": .null, "made": "deleted", "notApplied": .array([]),
                    "reminder": .null,
                ])
            case .absent:
                break
            }
        }

        let view = try currentView()
        guard let target = fields.list ?? basic.defaultList() else {
            throw .refused(
                .listNotFound, "Reminders has no default list for new reminders, so the request must name one.")
        }
        let list = try writable(target, in: view)
        var parent: LibraryReminder?
        if case .set(let parentID) = fields.parent, let found = view.reminder(parentID) {
            parent = found
            if found.list != target { _ = try writable(found.list, in: view) }
        }

        try validate(fields, tags: tags, occurrence: nil)
        if case .set = fields.parent {
            guard let parent else { throw .refused(.parentNotFound, Self.parentNotFound) }
            guard parent.list == target else { throw .refused(.parentInAnotherList, Self.parentInAnotherList) }
            guard parent.parent == nil else { throw .refused(.nestedSubtask, Self.nestedSubtask) }
        }
        if case .set(let name) = fields.section {
            guard parent == nil else { throw .refused(.sectionOnSubtask, Self.sectionOnSubtask) }
            guard SectionMatch(name, in: list.sections) != .ambiguous else {
                throw .refused(.sectionAmbiguous, Self.sectionAmbiguous(name))
            }
        }

        let (allowed, off) = withoutOffParts(wanted)
        let basics = BasicChange(
            title: fields.title, notes: fields.notes, due: fields.due, priority: fields.priority, url: fields.url,
            completed: fields.completed)
        let id: String
        do throws(WriterRefusal) {
            id = try basic.createReminder(in: target, basics) { identifier in
                try journal.record(request, kind: .reminder, identifier: identifier)
            }
        } catch {
            throw Stop(answer(for: error, reminder: nil))
        }
        Log.writes.info("Created a reminder")

        let found = try settled { () throws(Stop) -> (WriteView, LibraryReminder)? in
            let view = try currentView()
            return view.reminder(id).map { (view, $0) }
        } until: {
            $0 != nil
        }
        guard let (createdView, created) = found else { throw Stop(.outcomeUnknown) }
        let empty = WritableFields(emptyIn: target)
        let missing = basics.parts.filter {
            !Self.applied(
                $0, basics: basics, riches: RichChange(), before: empty, after: WritableFields(created),
                sections: [])
        }
        let (after, notApplied) = try apply(
            basic: BasicChange(), rich: allowed, to: created, in: createdView, tolerant: true)
        return try madeAnswer(after, made: "new", notApplied: missing.map(NotApplied.notChanged) + off + notApplied)
    }

    // Finishes only what ReminderKit writes: the basic fields were all in the one save that made the reminder, and
    // writing them again would undo a change the owner made since.
    private func finishAlreadyMade(_ existing: LibraryReminder, wanted: RichChange) throws(Stop) -> WriteAnswer {
        let (allowed, off) = withoutOffParts(wanted)
        let view = try currentView()
        do throws(Stop) {
            _ = try writable(existing.list, in: view)
        } catch {
            guard case .object(let body) = error.answer.body, error.answer.status == 422,
                let code = body["code"]?.string, let message = body["message"]?.string
            else { throw error }
            let sections = view.list(existing.list)?.sections ?? []
            let pending = Self.pending(allowed, against: WritableFields(existing), sections: sections)
            return try madeAnswer(
                existing, made: "already",
                notApplied: off + pending.parts.map { NotApplied(part: $0, code: code, message: message) })
        }
        let (after, notApplied) = try apply(basic: BasicChange(), rich: allowed, to: existing, in: view, tolerant: true)
        return try madeAnswer(after, made: "already", notApplied: off + notApplied)
    }

    private func madeAnswer(_ reminder: LibraryReminder, made: String, notApplied: [NotApplied]) throws(Stop)
        -> WriteAnswer
    {
        .ok([
            "id": .string(reminder.id), "list": try listJSON(reminder.list), "made": .string(made),
            "notApplied": .array(notApplied.map(\.json)), "reminder": JSONValue(encoding: reminder),
        ])
    }

    private func changeReminder(
        _ id: String, etag: String, fields: ReminderFields, addTags: [String], removeTags: [String],
        occurrence: ReminderDate?
    ) throws(Stop) -> WriteAnswer {
        let view = try currentView()
        guard let before = view.reminder(id) else { throw Stop(.notFound(Self.noSuchReminder)) }
        let current = try writable(before.list, in: view)
        var destination = current
        if let moved = fields.list, moved != before.list { destination = try writable(moved, in: view) }
        var parent: LibraryReminder?
        if case .set(let parentID) = fields.parent, before.parent != parentID, let found = view.reminder(parentID) {
            parent = found
            if found.list != destination.list.id { _ = try writable(found.list, in: view) }
        }

        guard before.etag == etag else {
            throw Stop(
                .conflict(
                    "The reminder changed in Reminders after it was last read. Nothing was written.",
                    reminder: before, list: current))
        }

        try validate(fields, tags: addTags + removeTags, occurrence: occurrence)
        if destination.list.id != before.list {
            guard before.parent == nil else { throw .refused(.subtaskMovesWithParent, Self.subtaskMovesWithParent) }
            guard view.subtasks(of: id).isEmpty else {
                throw .refused(.parentMovesWithSubtasks, Self.parentMovesWithSubtasks)
            }
        }
        if case .set(let parentID) = fields.parent, before.parent != parentID {
            guard let parent else { throw .refused(.parentNotFound, Self.parentNotFound) }
            guard parent.id != id, parent.parent == nil, view.subtasks(of: id).isEmpty else {
                throw .refused(.nestedSubtask, Self.nestedSubtask)
            }
            guard parent.list == destination.list.id else {
                throw .refused(.parentInAnotherList, Self.parentInAnotherList)
            }
        }
        if case .set(let name) = fields.section {
            let isSubtask: Bool =
                switch fields.parent {
                case .set: true
                case .clear: false
                case .keep: before.parent != nil
                }
            guard !isSubtask else { throw .refused(.sectionOnSubtask, Self.sectionOnSubtask) }
            guard SectionMatch(name, in: destination.sections) != .ambiguous else {
                throw .refused(.sectionAmbiguous, Self.sectionAmbiguous(name))
            }
        }
        if fields.completed == true, !before.completed, before.repeat != nil {
            throw .refused(.repeatingNeedsOccurrence, Self.repeatingNeedsOccurrence)
        }
        if let occurrence {
            guard before.repeat != nil, !before.completed, before.due == occurrence else {
                throw .refused(.notRepeatingOccurrence, Self.notRepeatingOccurrence)
            }
        }

        let basics = BasicChange(
            title: fields.title, notes: fields.notes, due: fields.due, priority: fields.priority, url: fields.url,
            completed: fields.completed, occurrence: occurrence, list: fields.list)
        let wanted = RichChange(
            addTags: addTags, removeTags: removeTags, flagged: fields.flagged, parent: fields.parent,
            section: fields.section)
        for part in Self.pending(wanted, against: WritableFields(before), sections: destination.sections).parts {
            if let action = part.action, let message = gate.offMessage(action) {
                throw .refused(.capabilityOff, message)
            }
        }

        let (after, notApplied) = try apply(basic: basics, rich: wanted, to: before, in: view, tolerant: false)
        return .ok([
            "list": try listJSON(after.list), "notApplied": .array(notApplied.map(\.json)),
            "reminder": JSONValue(encoding: after),
        ])
    }

    // Saves what the reminder doesn't hold yet, and reads it back. `tolerant` reports a refusal ReminderKit made
    // in the process as parts not applied, as a create does; otherwise such a refusal is the answer when nothing
    // was saved before it.
    private func apply(
        basic wantedBasic: BasicChange, rich wantedRich: RichChange, to before: LibraryReminder, in view: WriteView,
        tolerant: Bool
    ) throws(Stop) -> (LibraryReminder, [NotApplied]) {
        let held = WritableFields(before)
        let destination = wantedBasic.list ?? before.list
        let sections = view.list(destination)?.sections ?? []
        var basics = Self.pending(wantedBasic, against: held)
        var notApplied: [NotApplied] = []
        if held.urlFromAttachment, !basics.url.isKeep {
            basics.url = .keep
            notApplied.append(.urlInAttachment)
        }
        let riches = Self.pending(wantedRich, against: held, sections: sections)
        if basics.isEmpty, riches.isEmpty { return (before, notApplied) }

        if !basics.isEmpty {
            do throws(WriterRefusal) {
                try basic.changeReminder(before.id, expectedList: before.list, basics)
            } catch {
                throw Stop(answer(for: error, reminder: before.id))
            }
        }

        var refusedParts: [NotApplied] = []
        var mark: HistoryMark?
        let order = sections.map(\.id)
        if !riches.isEmpty {
            mark = try read { () throws(Unavailable) in try store.historyMark() }
            do throws(WriterRefusal) {
                try rich.change(before.id, expectedList: destination, sectionOrder: order, riches)
            } catch {
                if let refusal = Self.inProcessRefusal(error) {
                    let refused = answer(for: error, reminder: before.id)
                    guard tolerant || !basics.isEmpty else { throw Stop(refused) }
                    let message = refused.body.object?["message"]?.string ?? ""
                    refusedParts = riches.parts.map {
                        NotApplied(part: $0, code: refusal.rawValue, message: message)
                    }
                } else {
                    Log.writes.error("A ReminderKit save failed: \(Self.describe(error), privacy: .public)")
                }
            }
        }

        var (after, failing) = try readBack(before.id, held, basics: basics, riches: riches)
        let retried = Set(failing).intersection(riches.parts)
        if refusedParts.isEmpty, !retried.isEmpty {
            do throws(WriterRefusal) {
                try rich.change(before.id, expectedList: destination, sectionOrder: order, riches.keeping(retried))
            } catch {
                Log.writes.error("A ReminderKit save failed again: \(Self.describe(error), privacy: .public)")
            }
            (after, failing) = try readBack(before.id, held, basics: basics, riches: riches)
            if let mark {
                for part in failing where retried.contains(part) {
                    guard let action = part.action else { continue }
                    let target: HistoryTarget = part == .section ? .list(destination) : .reminder(before.id)
                    let others = try read { () throws(Unavailable) in try store.othersChanged(target, since: mark) }
                    if others == false { gate.turnOff(action) }
                }
            }
        }
        let refusedNames = Set(refusedParts.map(\.part))
        return (
            after,
            notApplied + refusedParts + failing.filter { !refusedNames.contains($0) }.map(NotApplied.notChanged)
        )
    }

    private func readBack(_ id: String, _ before: WritableFields, basics: BasicChange, riches: RichChange)
        throws(Stop) -> (LibraryReminder, [WritePart])
    {
        try settled { () throws(Stop) -> (LibraryReminder, [WritePart]) in
            let view = try currentView()
            guard let after = view.reminder(id) else {
                throw Stop(.notFound("The reminder was deleted in Reminders while the bridge was changing it."))
            }
            let sections = view.list(after.list)?.sections ?? []
            let fields = WritableFields(after)
            let failing = (basics.parts + riches.parts).filter {
                !Self.applied($0, basics: basics, riches: riches, before: before, after: fields, sections: sections)
            }
            return (after, failing)
        } until: {
            $0.1.isEmpty
        }
    }

    private func deleteReminder(_ id: String, etag: String, expected: Set<String>) throws(Stop) -> WriteAnswer {
        let view = try currentView()
        guard let before = view.reminder(id) else {
            switch try read({ () throws(Unavailable) in try store.reminder(id) }) {
            case .deleted, .purged, .unlisted: return .ok(["deleted": .bool(true)])
            case .live, .absent: throw Stop(.notFound(Self.noSuchReminder))
            }
        }
        let list = try writable(before.list, in: view)
        guard before.etag == etag else {
            throw Stop(
                .conflict(
                    "The reminder changed in Reminders after it was last read. Nothing was deleted.",
                    reminder: before, list: list))
        }
        guard Set(view.subtasks(of: id)).isSubset(of: expected) else {
            throw Stop(
                .conflict(
                    "The reminder has a subtask this delete doesn't name. Nothing was deleted.", reminder: before,
                    list: list))
        }
        do throws(WriterRefusal) {
            try basic.deleteReminder(id, expectedList: before.list)
        } catch {
            throw Stop(answer(for: error, reminder: id))
        }
        let gone = try settled { () throws(Stop) -> Bool in
            try currentView().reminder(id) == nil
        } until: {
            $0
        }
        guard gone else { throw Stop(.outcomeUnknown) }
        Log.writes.info("Deleted a reminder")
        return .ok(["deleted": .bool(true)])
    }

    private func restoreReminder(_ id: String, into listID: String) throws(Stop) -> WriteAnswer {
        let view = try currentView()
        if let live = view.reminder(id) {
            return .ok([
                "list": try listJSON(live.list), "notApplied": .array([]), "reminder": JSONValue(encoding: live),
                "restored": "already",
            ])
        }
        let formerList: String?
        switch try read({ () throws(Unavailable) in try store.reminder(id) }) {
        case .deleted(let list): formerList = list
        case .live, .unlisted, .purged, .absent:
            throw Stop(.notFound("Reminders no longer holds this deleted reminder."))
        }
        _ = try writable(listID, in: view)
        if let formerList, formerList != listID, view.list(formerList) != nil {
            _ = try writable(formerList, in: view)
        }
        if let message = gate.offMessage(.restore) { throw .refused(.capabilityOff, message) }

        let mark = try read { () throws(Unavailable) in try store.historyMark() }
        var restored: LibraryReminder?
        for attempt in 1...2 {
            do throws(WriterRefusal) {
                try rich.restore(id, into: listID)
            } catch {
                if Self.inProcessRefusal(error) != nil || error == .notFound {
                    throw Stop(answer(for: error, reminder: nil))
                }
                Log.writes.error("A ReminderKit restore failed: \(Self.describe(error), privacy: .public)")
            }
            restored = try settled { () throws(Stop) -> LibraryReminder? in
                try currentView().reminder(id)
            } until: {
                $0 != nil
            }
            if restored != nil { break }
            if attempt == 2 {
                let others = try read { () throws(Unavailable) in try store.othersChanged(.reminder(id), since: mark) }
                if others == false { gate.turnOff(.restore) }
            }
        }
        guard let restored else {
            throw Stop(.unavailable(messages.writeFailed("Reminders didn't restore the reminder.")))
        }
        Log.writes.info("Restored a reminder")
        return .ok([
            "list": try listJSON(restored.list), "notApplied": .array([]), "reminder": JSONValue(encoding: restored),
            "restored": "now",
        ])
    }

    // MARK: Lists

    private func createList(request: String, name: String, account: String?) throws(Stop) -> WriteAnswer {
        if let recorded = try journaled(request, .list) {
            if let list = try currentView().list(recorded) {
                return .ok(["id": .string(recorded), "list": JSONValue(encoding: list), "made": "already"])
            }
            if try read({ () throws(Unavailable) in try store.listIsDeleted(recorded) }) {
                return .ok(["id": .string(recorded), "list": .null, "made": "deleted"])
            }
        }
        if let account {
            guard try currentView().accountIsActive(account) else {
                throw .refused(.accountNotFound, "Reminders has no active account with that identifier.")
            }
        }
        let id: String
        do throws(WriterRefusal) {
            id = try basic.createList(named: name, account: account) { identifier in
                try journal.record(request, kind: .list, identifier: identifier)
                try limit.add(identifier)
            }
        } catch {
            throw Stop(answer(for: error, reminder: nil))
        }
        let created = try settled { () throws(Stop) -> LibraryList? in
            try currentView().list(id)
        } until: {
            $0 != nil
        }
        guard let created else { throw Stop(.outcomeUnknown) }
        Log.writes.info("Created a list")
        return .ok(["id": .string(id), "list": JSONValue(encoding: created), "made": "new"])
    }

    private func renameList(_ id: String, etag: String, name: String) throws(Stop) -> WriteAnswer {
        let view = try currentView()
        guard view.list(id) != nil else { throw Stop(.notFound(Self.noSuchList)) }
        let before = try writable(id, in: view)
        guard before.etag == etag else { throw Stop(Self.listConflict(before)) }
        if before.list.name == name { return .ok(["list": JSONValue(encoding: before)]) }
        do throws(WriterRefusal) {
            try basic.renameList(id, to: name)
        } catch {
            throw Stop(answer(for: error, reminder: nil))
        }
        let after = try settled { () throws(Stop) -> LibraryList? in
            try currentView().list(id)
        } until: {
            $0?.list.name != before.list.name
        }
        guard let after else { throw Stop(.notFound(Self.noSuchList)) }
        guard after.list.name != before.list.name else {
            throw Stop(.unavailable(messages.writeFailed("Reminders didn't keep the list's new name.")))
        }
        return .ok(["list": JSONValue(encoding: after)])
    }

    private func deleteList(_ id: String, etag: String) throws(Stop) -> WriteAnswer {
        let view = try currentView()
        guard view.list(id) != nil else {
            if try read({ () throws(Unavailable) in try store.listIsDeleted(id) }) {
                return .ok(["deleted": .bool(true)])
            }
            throw Stop(.notFound(Self.noSuchList))
        }
        let before = try writable(id, in: view)
        guard before.etag == etag else { throw Stop(Self.listConflict(before)) }
        guard view.reminderCount(inList: id) == 0 else { throw .refused(.listNotEmpty, Self.listNotEmpty(before)) }
        do throws(WriterRefusal) {
            try basic.deleteList(id)
        } catch {
            throw Stop(answer(for: error, reminder: nil, list: before))
        }
        let gone = try settled { () throws(Stop) -> Bool in
            try currentView().list(id) == nil
        } until: {
            $0
        }
        guard gone else { throw Stop(.outcomeUnknown) }
        Log.writes.info("Deleted a list")
        return .ok(["deleted": .bool(true)])
    }

    // MARK: The checks

    private func writable(_ id: String, in view: WriteView) throws(Stop) -> LibraryList {
        guard let found = view.list(id) else {
            throw .refused(.listNotFound, "Reminders has no list with the identifier \(id).")
        }
        let list = found.list
        let name = list.name.map { "The list \"\($0)\"" } ?? "The list"
        guard list.kind == .list else {
            throw .refused(.notAList, "\(name) is a group or a smart list, which holds no reminders of its own.")
        }
        guard !list.shared else {
            throw .refused(.sharedList, "\(name) is shared, and the bridge never writes to a shared list.")
        }
        guard list.readOnly != true else {
            throw .refused(.readOnlyList, "\(name) is read only.")
        }
        let allowed: Set<String>?
        do {
            allowed = try limit.lists()
        } catch {
            throw Stop(
                .unavailable(messages.writeFailed("The bridge can't read the owner's write limit (limits.json).")))
        }
        if let allowed, !allowed.contains(id) {
            let count = outsideLimit.add()
            Log.writes.notice("Refused a write outside the owner's limit (\(count) since the bridge started)")
            throw .refused(
                .outsideLimit,
                "\(name) is outside the lists this plugin may write. Change the limit with apple-bridge limit.")
        }
        return found
    }

    private func validate(_ fields: ReminderFields, tags: [String], occurrence: ReminderDate?) throws(Stop) {
        if case .set(let due) = fields.due, DueDate.parts(due) == nil {
            throw .refused(.invalidDate, DueDate.message(due))
        }
        if let occurrence, DueDate.parts(occurrence) == nil {
            throw .refused(.invalidDate, DueDate.message(occurrence))
        }
        if let priority = fields.priority, !(0...9).contains(priority) {
            throw .refused(.invalidPriority, "The priority must be a whole number from 0 to 9.")
        }
        if case .set(let url) = fields.url {
            guard let parsed = URL(string: url), parsed.scheme?.isEmpty == false else {
                throw .refused(.invalidURL, "The URL must be one with a scheme, such as https.")
            }
        }
        guard tags.allSatisfy(TagName.isClean) else {
            throw .refused(
                .invalidTag,
                "A tag's name is 1 to 100 characters with no space and no #. Reminders would write another tag.")
        }
    }

    private func withoutOffParts(_ wanted: RichChange) -> (RichChange, [NotApplied]) {
        var off: [NotApplied] = []
        for part in wanted.parts {
            if let action = part.action, let message = gate.offMessage(action) {
                off.append(NotApplied(part: part, code: Refusal.capabilityOff.rawValue, message: message))
            }
        }
        return (wanted.keeping(Set(wanted.parts).subtracting(off.map(\.part))), off)
    }

    // MARK: Reading

    private func read<Value>(_ body: () throws(Unavailable) -> Value) throws(Stop) -> Value {
        do throws(Unavailable) {
            return try body()
        } catch {
            throw Stop(.unavailable(error))
        }
    }

    private func currentView() throws(Stop) -> WriteView {
        WriteView(try read { () throws(Unavailable) in try store.library() })
    }

    private func listJSON(_ id: String) throws(Stop) -> JSONValue {
        guard let list = try currentView().list(id) else { return .null }
        return JSONValue(encoding: list)
    }

    private func journaled(_ request: String, _ kind: JournalKind) throws(Stop) -> String? {
        do {
            return try journal.identifier(for: request, kind: kind)
        } catch {
            throw Stop(
                .unavailable(messages.writeFailed("The bridge can't read its record of creates (journal.json).")))
        }
    }

    private func settled<Value>(_ read: () throws(Stop) -> Value, until done: (Value) -> Bool) throws(Stop) -> Value {
        var value = try read()
        var attempt = 1
        while !done(value), attempt < settle.attempts {
            Thread.sleep(forTimeInterval: settle.interval / .seconds(1))
            value = try read()
            attempt += 1
        }
        return value
    }

    // MARK: Parts

    // The basic fields the reminder doesn't hold yet, compared in the form the library serves them. A due date
    // served to the minute is never written back, since that would move a stored time that has seconds.
    static func pending(_ wanted: BasicChange, against held: WritableFields) -> BasicChange {
        var pending = wanted
        if let title = wanted.title, held.title == title { pending.title = nil }
        if holds(wanted.notes, held.notes.isEmpty ? nil : held.notes, empty: "") { pending.notes = .keep }
        if holds(wanted.due, held.due) { pending.due = .keep }
        if let priority = wanted.priority, Int64(priority) == held.priority { pending.priority = nil }
        if holds(wanted.url, held.url) { pending.url = .keep }
        if wanted.completed == held.completed { pending.completed = nil }
        if wanted.list == held.list { pending.list = nil }
        return pending
    }

    // The ReminderKit fields the reminder doesn't hold yet. Tags compare without case, as Reminders compares them.
    static func pending(_ wanted: RichChange, against held: WritableFields, sections: [ReminderSection]) -> RichChange {
        var pending = wanted
        pending.addTags = wanted.addTags.filter { !held.holdsTag($0) }
        pending.removeTags = wanted.removeTags.filter { held.holdsTag($0) }
        if wanted.flagged == held.flagged { pending.flagged = nil }
        if holds(wanted.parent, held.parent) { pending.parent = .keep }
        switch wanted.section {
        case .keep: break
        case .clear: if held.section == nil { pending.section = .keep }
        case .set(let name):
            if case .existing(let id) = SectionMatch(name, in: sections), held.section == id {
                pending.section = .keep
            }
        }
        return pending
    }

    private static func holds<Value: Equatable>(_ edit: Edit<Value>, _ stored: Value?, empty: Value? = nil) -> Bool {
        switch edit {
        case .keep: false
        case .clear: stored == nil
        case .set(let value): stored == value || (stored == nil && value == empty)
        }
    }

    static func applied(
        _ part: WritePart, basics: BasicChange, riches: RichChange, before: WritableFields, after: WritableFields,
        sections: [ReminderSection]
    ) -> Bool {
        if part == .occurrence {
            guard let occurrence = basics.occurrence, let due = after.due else { return false }
            return !after.completed && DueDate.isLater(due, than: occurrence)
        }
        let stillPending =
            pending(basics, against: after).parts.contains(part)
            || pending(riches, against: after, sections: sections).parts.contains(part)
        return !stillPending || value(of: part, in: after) != value(of: part, in: before)
    }

    private static func value(of part: WritePart, in fields: WritableFields) -> JSONValue {
        switch part {
        case .title: .string(fields.title)
        case .notes: .string(fields.notes)
        case .due, .occurrence: fields.due.map { JSONValue(encoding: $0) } ?? .null
        case .priority: .integer(fields.priority)
        case .url: fields.url.map(JSONValue.string) ?? .null
        case .completed: .bool(fields.completed)
        case .list: .string(fields.list)
        case .tags: .array(fields.tags.map { $0.lowercased() }.sorted().map(JSONValue.string))
        case .flagged: .bool(fields.flagged)
        case .parent: fields.parent.map(JSONValue.string) ?? .null
        case .section: fields.section.map(JSONValue.string) ?? .null
        }
    }

    // MARK: Answers

    private static func inProcessRefusal(_ refusal: WriterRefusal) -> Refusal? {
        switch refusal {
        case .shared: .sharedList
        case .listNotFound: .listNotFound
        case .nestedSubtask: .nestedSubtask
        case .parentNotFound: .parentNotFound
        case .parentInAnotherList: .parentInAnotherList
        case .sectionAmbiguous: .sectionAmbiguous
        case .repeatingNeedsOccurrence: .repeatingNeedsOccurrence
        case .notRepeatingOccurrence: .notRepeatingOccurrence
        case .listNotEmpty: .listNotEmpty
        case .accountNotFound: .accountNotFound
        case .invalidDate: .invalidDate
        case .notFound, .listChanged, .sharingUnknown, .unsupported, .failed, .exception, .journal: nil
        }
    }

    private static func describe(_ refusal: WriterRefusal) -> String {
        switch refusal {
        case .unsupported(let detail), .failed(let detail), .exception(let detail), .journal(let detail): detail
        default: String(describing: refusal)
        }
    }

    private func answer(for refusal: WriterRefusal, reminder: String?, list: LibraryList? = nil) -> WriteAnswer {
        switch refusal {
        case .notFound:
            return .notFound(Self.noSuchReminder)
        case .listChanged:
            let view = try? currentView()
            let current = reminder.flatMap { view?.reminder($0) }
            return .conflict(
                "The reminder moved to another list in Reminders after it was last read. Nothing was written.",
                reminder: current, list: current.flatMap { view?.list($0.list) })
        case .listNotFound:
            return .refused(.listNotFound, "Reminders has no such list.")
        case .shared:
            return .refused(.sharedList, "The list is shared, and the bridge never writes to a shared list.")
        case .sharingUnknown:
            return .unavailable(messages.sharingUnknown())
        case .repeatingNeedsOccurrence:
            return .refused(.repeatingNeedsOccurrence, Self.repeatingNeedsOccurrence)
        case .notRepeatingOccurrence:
            return .refused(.notRepeatingOccurrence, Self.notRepeatingOccurrence)
        case .nestedSubtask:
            return .refused(.nestedSubtask, Self.nestedSubtask)
        case .parentNotFound:
            return .refused(.parentNotFound, Self.parentNotFound)
        case .parentInAnotherList:
            return .refused(.parentInAnotherList, Self.parentInAnotherList)
        case .sectionAmbiguous:
            return .refused(.sectionAmbiguous, "More than one section of the list has that name.")
        case .listNotEmpty:
            return .refused(.listNotEmpty, list.map(Self.listNotEmpty) ?? "The list still holds reminders.")
        case .accountNotFound:
            return .refused(.accountNotFound, "Reminders has no active account with that identifier.")
        case .invalidDate:
            return .refused(.invalidDate, "The date isn't one Reminders can hold.")
        case .unsupported(let detail):
            Log.writes.error("A writer is not supported here: \(detail, privacy: .public)")
            return .unavailable(
                messages.writeFailed(
                    "This version of macOS (\(AvailabilityMessages.systemVersion)) lacks something the bridge uses "
                        + "to write to Reminders."))
        case .failed(let detail):
            Log.writes.error("A save failed: \(detail, privacy: .public)")
            return .unavailable(messages.writeFailed("Reminders refused the change (\(detail))."))
        case .exception(let name):
            Log.writes.error("A save raised \(name, privacy: .public)")
            return .unavailable(messages.writeFailed("Reminders raised an error (\(name))."))
        case .journal(let detail):
            Log.writes.error("A create could not be recorded: \(detail, privacy: .public)")
            return .unavailable(
                messages.writeFailed("The bridge couldn't record the write in its own folder before making it."))
        }
    }

    private static func listConflict(_ list: LibraryList) -> WriteAnswer {
        .conflict(
            "The list changed in Reminders after it was last read. Nothing was written.", reminder: nil, list: list)
    }

    private static func listNotEmpty(_ list: LibraryList) -> String {
        "\(list.list.name.map { "The list \"\($0)\"" } ?? "The list") still holds reminders, and deleting it "
            + "would delete them. Move or delete them first."
    }

    private static func sectionAmbiguous(_ name: String) -> String {
        "More than one section of the list is named \"\(name)\". Rename one in Reminders."
    }

    private static let noSuchReminder = "Reminders has no such reminder. It may have been deleted."
    private static let noSuchList = "Reminders has no such list. It may have been deleted."
    private static let parentNotFound = "Reminders has no reminder with the identifier the parent names."
    private static let nestedSubtask =
        "Reminders holds one level of subtasks: a subtask can't have subtasks, and a reminder with subtasks can't "
        + "become one."
    private static let parentInAnotherList = "A subtask and its parent reminder must be in the same list."
    private static let subtaskMovesWithParent =
        "A subtask is in its parent's list. Move the parent, or take the reminder out of its parent first."
    private static let parentMovesWithSubtasks =
        "The reminder has subtasks, and the bridge doesn't move a reminder with subtasks to another list. Move it "
        + "in Reminders."
    private static let sectionOnSubtask = "A subtask has no section of its own. It sits under its parent reminder."
    private static let repeatingNeedsOccurrence =
        "The reminder repeats, so a completion must name the due date of the occurrence it completes."
    private static let notRepeatingOccurrence =
        "The reminder is no longer due on the date this completion names, so nothing was completed."
}

enum SectionMatch: Equatable {
    case existing(String)
    case ambiguous
    case new

    init(_ name: String, in sections: [ReminderSection]) {
        let exact = sections.filter { $0.name == name }
        let matches =
            exact.isEmpty
            ? sections.filter { $0.name?.compare(name, options: .caseInsensitive) == .orderedSame } : exact
        switch matches.count {
        case 0: self = .new
        case 1: self = .existing(matches[0].id)
        default: self = .ambiguous
        }
    }
}
