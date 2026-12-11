import Foundation
import Synchronization

/// What `apple-bridge test reminders` or `apple-bridge test notes` reports: every write the bridge makes to the
/// app, run in lists or folders of its own.
public struct SelfTestReport: Sendable, Codable, Equatable {
    public struct Check: Sendable, Codable, Equatable {
        public let name: String
        public let passed: Bool
        public let detail: String
    }

    public let request: String
    public let passed: Bool
    public let checks: [Check]
    public let system: String
    public let finishedAt: Date
}

// Runs every write through the door's checks in two lists the test makes, named `listName`, and deletes them
// after. Its own write limit holds only those lists, so no write of the test can reach any other list. Its own gate
// runs every action the probe passes, whatever the bridge's gate says, and turns nothing off; an action whose
// checks all pass is turned on again in the bridge's gate.
struct SelfTest {
    static let listName = "Apple Bridge self-test"
    static let farFuture = "2036"

    let engine: WriteEngine
    let gate: WriteGate
    private let ownGate: SelfTestGate
    private var checks: [SelfTestReport.Check] = []
    private var failedActions: Set<PrivateAction> = []
    private var testedActions: Set<PrivateAction> = []
    private var lists: [String] = []

    init(door: WriteDoor) {
        let base = door.engine
        ownGate = SelfTestGate(door.gate)
        engine = WriteEngine(
            store: base.store, basic: base.basic, rich: base.rich, gate: ownGate, limit: OwnListsLimit(),
            journal: MemoryJournal(), messages: base.messages, access: base.access, settle: base.settle)
        gate = door.gate
    }

    mutating func run(request: String) -> SelfTestReport {
        Log.writes.info("Self-test started")
        defer { Log.writes.info("Self-test finished") }
        runSteps()
        cleanUp()
        let failed = failedActions.union(ownGate.failedActions)
        let passedActions = testedActions.subtracting(failed).filter { gate.probeMessage($0) == nil }
        gate.turnOn(passedActions)
        return SelfTestReport(
            request: request, passed: checks.allSatisfy(\.passed), checks: checks,
            system: AvailabilityMessages.systemVersion, finishedAt: Date())
    }

    // MARK: Steps

    private mutating func runSteps() {
        guard let first = makeList(), makeList() != nil else { return }

        let due = ReminderDate(date: "\(Self.farFuture)-03-14", time: "09:30", timeZone: "Europe/London")
        var fields = ReminderFields()
        fields.title = "Self-test reminder"
        fields.notes = .set("Made by apple-bridge test reminders.")
        fields.due = .set(due)
        fields.priority = 1
        fields.url = .set("https://example.com/self-test")
        fields.flagged = true
        fields.section = .set("Self-test one")
        fields.list = first
        let created = perform(
            .createReminder(request: "selftest-create", fields: fields, tags: ["selftest", "bridge"]))
        mark(created, carrying: [.tags, .flag, .sections])
        guard let main = reminder(in: created) else {
            record("Create a reminder with every field", false, describe(created))
            return
        }
        record("Create a reminder", created.status == 200 && notApplied(created).isEmpty, describe(created))
        record(
            "Title, notes, priority and URL",
            main.title == fields.title && main.priority == 1
                && main.notes == "Made by apple-bridge test reminders." && main.url == "https://example.com/self-test"
                && main.urlSource == .field, "")
        record("Due date in a time zone", main.due == due, "")
        record("Alert at a due time in a zone", main.alarms.contains { $0.type == .interval && $0.interval == 0 }, "")
        check(.tags, "Tags", main.tags == ["bridge", "selftest"], "\(main.tags.count) tags")
        check(.flag, "Flag", main.flagged, "")
        check(.sections, "A new section", sectionName(main) == "Self-test one", "")
        let again = perform(.createReminder(request: "selftest-create", fields: fields, tags: ["selftest", "bridge"]))
        record(
            "The same create again makes nothing",
            again.body.object?["made"]?.string == "already" && reminder(in: again)?.id == main.id, describe(again))

        var change = ReminderFields()
        change.title = "Self-test reminder, changed"
        change.due = .set(ReminderDate(date: "\(Self.farFuture)-03-15", time: "10:45", timeZone: nil))
        change.priority = 5
        change.flagged = false
        change.section = .set("Self-test two")
        var current = main
        if let changed = changeReminder(current, change, add: ["Extra"], remove: ["bridge"]) {
            current = changed
            let floatingDue = ReminderDate(date: "\(Self.farFuture)-03-15", time: "10:45", timeZone: nil)
            record(
                "Change the basic fields",
                changed.title == change.title && changed.priority == 5 && changed.due == floatingDue, "")
            record(
                "The alert moves to a floating due time as a dated alert",
                changed.alarms.contains { $0.type == .date && $0.date == floatingDue }
                    && !changed.alarms.contains { $0.type == .interval && $0.interval == 0 },
                "\(changed.alarms.count) alarms")
            check(.tags, "Add and remove a tag", changed.tags == ["Extra", "selftest"], "\(changed.tags.count) tags")
            check(.flag, "Clear the flag", !changed.flagged, "")
            check(.sections, "Move to another new section", sectionName(changed) == "Self-test two", "")
        }
        if let same = changeReminder(current, ReminderFields(), add: ["SELFTEST"], remove: []) {
            current = same
            check(.tags, "A tag the reminder has in another case isn't added", same.tags.count == 2, "")
        }
        let badTag = perform(
            .changeReminder(
                request: "selftest-badtag", id: current.id, etag: current.etag, fields: ReminderFields(),
                addTags: ["two words"], removeTags: [], occurrence: nil))
        record("A tag Reminders would clean is refused", code(badTag) == "invalid_tag", describe(badTag))
        var allDay = ReminderFields()
        allDay.due = .set(ReminderDate(date: "\(Self.farFuture)-04-01", time: nil, timeZone: nil))
        if let dated = changeReminder(current, allDay) {
            current = dated
            record(
                "All-day due date",
                dated.due == ReminderDate(date: "\(Self.farFuture)-04-01", time: nil, timeZone: nil), "")
            record("An all-day due date has no alert", dated.alarms.isEmpty, "\(dated.alarms.count) alarms")
        }
        var clear = ReminderFields()
        clear.due = .clear
        if let cleared = changeReminder(current, clear) {
            current = cleared
            record("Clear the due date and its start date", cleared.due == nil && cleared.start == nil, "")
        }

        var otherFields = ReminderFields()
        otherFields.title = "Self-test second reminder"
        let floating = ReminderDate(date: "\(Self.farFuture)-05-02", time: "07:15", timeZone: nil)
        otherFields.due = .set(floating)
        otherFields.section = .set("Self-test three")
        otherFields.list = first
        let other = perform(.createReminder(request: "selftest-second", fields: otherFields, tags: []))
        mark(other, carrying: [.sections])
        alertGoesWithItsDueDate(in: first)
        if let sibling = reminder(in: other), let list = currentList(first) {
            record(
                "Alert at a floating due time", sibling.alarms.contains { $0.type == .date && $0.date == floating }, "")
            let names = list.sections.map { $0.name ?? "" }
            check(
                .sections, "Sections keep their order", names == ["Self-test one", "Self-test two", "Self-test three"],
                names.joined(separator: ", "))
            subtasks(parent: current, sibling: sibling, first: first)
        } else {
            record("Create a second reminder", false, describe(other))
        }
    }

    private mutating func alertGoesWithItsDueDate(in list: String) {
        var fields = ReminderFields()
        fields.title = "Self-test alert"
        fields.due = .set(ReminderDate(date: "\(Self.farFuture)-06-03", time: "18:20", timeZone: "America/New_York"))
        fields.list = list
        let made = perform(.createReminder(request: "selftest-alert", fields: fields, tags: []))
        guard let alerted = reminder(in: made) else {
            record("Create a reminder due at a time in a zone", false, describe(made))
            return
        }
        record(
            "Create a reminder due at a time in a zone, with its alert",
            alerted.alarms.contains { $0.type == .interval && $0.interval == 0 }, "\(alerted.alarms.count) alarms")
        var clear = ReminderFields()
        clear.due = .clear
        if let cleared = changeReminder(alerted, clear) {
            record(
                "Its alert goes when the due date is cleared", cleared.due == nil && cleared.alarms.isEmpty,
                "\(cleared.alarms.count) alarms")
        }
    }

    private mutating func subtasks(parent: LibraryReminder, sibling: LibraryReminder, first: String) {
        guard lists.count == 2 else { return }
        let otherList = lists[1]
        var childFields = ReminderFields()
        childFields.title = "Self-test subtask"
        childFields.parent = .set(parent.id)
        childFields.list = first
        let made = perform(.createReminder(request: "selftest-child", fields: childFields, tags: []))
        mark(made, carrying: [.subtasks])
        guard var child = reminder(in: made) else {
            check(.subtasks, "Create a subtask", false, describe(made))
            return
        }
        check(.subtasks, "Create a subtask", child.parent == parent.id, describe(made))
        var nested = ReminderFields()
        nested.title = "Self-test nested subtask"
        nested.parent = .set(child.id)
        nested.list = first
        let refused = perform(.createReminder(request: "selftest-nested", fields: nested, tags: []))
        check(.subtasks, "A subtask of a subtask is refused", code(refused) == "nested_subtask", describe(refused))
        var top = ReminderFields()
        top.parent = .clear
        if let moved = changeReminder(child, top) {
            child = moved
            check(.subtasks, "Move a subtask to the top level, kept", moved.parent == nil, "")
        }
        var under = ReminderFields()
        under.parent = .set(parent.id)
        if let moved = changeReminder(child, under) {
            child = moved
            check(.subtasks, "Make a reminder a subtask", moved.parent == parent.id, "")
        }
        var outIntoSection = ReminderFields()
        outIntoSection.parent = .clear
        outIntoSection.section = .set("Self-test one")
        if let moved = changeReminder(child, outIntoSection) {
            child = moved
            check(
                .subtasks, "Take a subtask out of its parent and into a section in one change", moved.parent == nil,
                "")
            check(.sections, "The subtask taken out is in the section", sectionName(moved) == "Self-test one", "")
            var noSection = ReminderFields()
            noSection.section = .clear
            if let plain = changeReminder(child, noSection), let back = changeReminder(plain, under) {
                child = back
                check(.subtasks, "Make it a subtask again", back.parent == parent.id, "")
            }
        }

        var away = ReminderFields()
        away.list = otherList
        var movedSibling = sibling
        if let moved = changeReminder(sibling, away) {
            movedSibling = moved
            record("Move a reminder to another list", moved.list == otherList, "")
            var back = ReminderFields()
            back.list = first
            if let returned = changeReminder(moved, back) {
                movedSibling = returned
                record("Move it back", returned.list == first, "")
            }
        }
        guard let parentNow = currentReminder(parent.id) else { return }
        let parentMove = perform(
            .changeReminder(
                request: "selftest-parentmove", id: parentNow.id, etag: parentNow.etag, fields: away, addTags: [],
                removeTags: [], occurrence: nil))
        record(
            "A reminder with subtasks isn't moved to another list", code(parentMove) == "parent_moves_with_subtasks",
            describe(parentMove))

        var done = ReminderFields()
        done.completed = true
        if let completed = changeReminder(movedSibling, done) {
            record("Complete a reminder", completed.completed && completed.completionDate != nil, "")
            var undone = ReminderFields()
            undone.completed = false
            if let reopened = changeReminder(completed, undone) {
                record("Reopen it", !reopened.completed && reopened.completionDate == nil, "")
                var stale = ReminderFields()
                stale.title = "Self-test stale write"
                let conflict = perform(
                    .changeReminder(
                        request: "selftest-stale", id: reopened.id, etag: completed.etag, fields: stale, addTags: [],
                        removeTags: [], occurrence: nil))
                record("A stale etag is a conflict", conflict.status == 409, describe(conflict))
            }
        }

        deleteAndRestore(parent: parentNow, child: child, list: first)
    }

    private mutating func deleteAndRestore(parent: LibraryReminder, child: LibraryReminder, list: String) {
        let wrongDelete = perform(
            .deleteReminder(request: "selftest-delete-wrong", id: parent.id, etag: parent.etag, subtasks: []))
        record("A delete that doesn't name a subtask is a conflict", wrongDelete.status == 409, describe(wrongDelete))
        let deleted = perform(
            .deleteReminder(request: "selftest-delete", id: parent.id, etag: parent.etag, subtasks: [child.id]))
        record("Delete a reminder with a subtask", deleted.status == 200, describe(deleted))
        let childAfter = lookup(child.id)
        record("The delete takes its subtask", childAfter != "live", "subtask is \(childAfter)")

        let restored = perform(.restoreReminder(request: "selftest-restore", id: parent.id, list: list))
        guard let back = reminder(in: restored) else {
            check(.restore, "Restore the reminder", false, describe(restored))
            return
        }
        check(.restore, "Restore the reminder under its identifier", back.id == parent.id && back.list == list, "")
        check(
            .restore, "The restore brings back tags, flag and section",
            back.tags == parent.tags && back.flagged == parent.flagged && back.section == parent.section,
            "tags \(back.tags == parent.tags), flag \(back.flagged == parent.flagged), "
                + "section \(back.section == parent.section)")
        record("What the restore brings back of the subtask", true, "subtask is \(lookup(child.id))")
        let again = perform(.restoreReminder(request: "selftest-restore-again", id: parent.id, list: list))
        check(
            .restore, "Restoring a live reminder writes nothing", again.body.object?["restored"]?.string == "already",
            "")

        guard let target = currentList(list) else { return }
        let notEmpty = perform(.deleteList(request: "selftest-list-delete", id: list, etag: target.etag))
        record("A list that holds reminders isn't deleted", code(notEmpty) == "list_not_empty", describe(notEmpty))
        let renamed = perform(
            .renameList(request: "selftest-rename", id: list, etag: target.etag, name: "\(Self.listName) "))
        if let renamedList = renamed.body.object?["list"], case .object(let fields) = renamedList {
            record("Rename a list", fields["name"]?.string == "\(Self.listName) ", "")
            if let back = currentList(list) {
                _ = perform(
                    .renameList(request: "selftest-rename-back", id: list, etag: back.etag, name: Self.listName))
            }
        } else {
            record("Rename a list", false, describe(renamed))
        }
    }

    // MARK: Clean-up

    private mutating func cleanUp() {
        var left: [String] = []
        for list in lists {
            guard let ids = try? engine.store.reminders(inList: list) else {
                left.append(list)
                continue
            }
            let members = ids.compactMap(currentReminder)
            for member in members where member.parent == nil {
                _ = perform(
                    .deleteReminder(
                        request: "selftest-cleanup-\(member.id)", id: member.id, etag: member.etag,
                        subtasks: Set((try? engine.store.subtasks(of: member.id)) ?? [])))
            }
            for member in members where member.parent != nil {
                if let live = currentReminder(member.id) {
                    _ = perform(
                        .deleteReminder(
                            request: "selftest-cleanup-\(live.id)", id: live.id, etag: live.etag, subtasks: []))
                }
            }
            guard let current = currentList(list) else { continue }
            let answer = perform(.deleteList(request: "selftest-cleanup-\(list)", id: list, etag: current.etag))
            if answer.status != 200 { left.append(list) }
        }
        record("Delete the test's lists and reminders", left.isEmpty, left.isEmpty ? "" : "\(left.count) lists left")
    }

    // MARK: Helpers

    private mutating func makeList() -> String? {
        let answer = perform(.createList(request: "selftest-list-\(lists.count)", name: Self.listName, account: nil))
        guard let id = answer.body.object?["id"]?.string, answer.status == 200 else {
            record("Create a list", false, describe(answer))
            return nil
        }
        lists.append(id)
        record("Create a list", true, "")
        return id
    }

    private func perform(_ command: WriteCommand) -> WriteAnswer {
        engine.perform(command)
    }

    private mutating func changeReminder(
        _ reminder: LibraryReminder, _ fields: ReminderFields, add: [String] = [], remove: [String] = []
    ) -> LibraryReminder? {
        let answer = perform(
            .changeReminder(
                request: "selftest-\(UUID().uuidString)", id: reminder.id, etag: reminder.etag, fields: fields,
                addTags: add, removeTags: remove, occurrence: nil))
        var carried: Set<PrivateAction> = add.isEmpty && remove.isEmpty ? [] : [.tags]
        if fields.flagged != nil { carried.insert(.flag) }
        if !fields.parent.isKeep { carried.insert(.subtasks) }
        if !fields.section.isKeep { carried.insert(.sections) }
        mark(answer, carrying: carried)
        guard answer.status == 200, notApplied(answer).isEmpty, let changed = self.reminder(in: answer) else {
            record("A change", false, describe(answer))
            return nil
        }
        return changed
    }

    // A write meant to succeed: one that failed as a whole fails every action it carried, and each part it didn't
    // apply fails its own.
    private mutating func mark(_ answer: WriteAnswer, carrying actions: Set<PrivateAction>) {
        guard answer.status == 200 else {
            failedActions.formUnion(actions)
            return
        }
        for part in notApplied(answer) {
            if let action = part.object?["part"]?.string.flatMap(WritePart.init(rawValue:))?.action {
                failedActions.insert(action)
            }
        }
    }

    private func reminder(in answer: WriteAnswer) -> LibraryReminder? {
        guard let value = answer.body.object?["reminder"], value != .null,
            let data = try? JSONEncoder().encode(value)
        else { return nil }
        return try? JSONDecoder().decode(LibraryReminder.self, from: data)
    }

    private func currentReminder(_ id: String) -> LibraryReminder? {
        guard case .live(let reminder)? = try? engine.store.reminder(id) else { return nil }
        return reminder
    }

    private func currentList(_ id: String) -> LibraryList? {
        (try? engine.store.list(id)) ?? nil
    }

    private func lookup(_ id: String) -> String {
        switch try? engine.store.reminder(id) {
        case .live?: "live"
        case .deleted?: "deleted"
        case .unlisted?: "in a list that is gone"
        case .purged?: "purged"
        case .absent?: "absent"
        case nil: "unreadable"
        }
    }

    private func sectionName(_ reminder: LibraryReminder) -> String? {
        currentList(reminder.list)?.sections.first { $0.id == reminder.section }?.name
    }

    private func notApplied(_ answer: WriteAnswer) -> [JSONValue] {
        answer.body.object?["notApplied"]?.array ?? []
    }

    private func code(_ answer: WriteAnswer) -> String? {
        answer.body.object?["code"]?.string
    }

    private func describe(_ answer: WriteAnswer) -> String {
        let body = answer.body.object
        let parts = [
            body?["error"]?.string, body?["code"]?.string, body?["reason"]?.string,
            notApplied(answer).isEmpty
                ? nil : notApplied(answer).compactMap { $0.object?["part"]?.string }.joined(separator: ","),
        ].compactMap(\.self)
        return "\(answer.status)\(parts.isEmpty ? "" : " " + parts.joined(separator: " "))"
    }

    private mutating func record(_ name: String, _ passed: Bool, _ detail: String) {
        checks.append(SelfTestReport.Check(name: name, passed: passed, detail: detail))
    }

    private mutating func check(_ action: PrivateAction, _ name: String, _ passed: Bool, _ detail: String) {
        testedActions.insert(action)
        if !passed { failedActions.insert(action) }
        record(name, passed, detail)
    }
}

// Holds only the lists the self-test made, so every other list is outside it.
final class OwnListsLimit: WriteLimit {
    private let made = Mutex<Set<String>>([])

    func lists() throws -> Set<String>? { made.withLock { $0 } }
    func add(_ list: String) throws { made.withLock { _ = $0.insert(list) } }
}

final class MemoryJournal: CreateJournal {
    private let entries = Mutex<[String: JournalEntry]>([:])

    func entry(for request: String, kind: JournalKind) throws -> JournalEntry? {
        entries.withLock { $0["\(kind.rawValue) \(request)"] }
    }

    func record(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        entries.withLock { $0["\(kind.rawValue) \(request)"] = JournalEntry(id: identifier, saved: nil) }
    }

    func recordSaved(_ request: String, kind: JournalKind, identifier: String, at date: Date) throws {
        entries.withLock { $0["\(kind.rawValue) \(request)"] = JournalEntry(id: identifier, saved: date) }
    }
}

/// The request a running bridge watches for in its folder, and the report it leaves there.
public enum SelfTestFiles {
    /// Leaves a request for the running bridge to test its writes to `app`, and answers its identifier.
    public static func ask(home: BridgeHome, app: BridgedApp) throws -> String {
        let request = UUID().uuidString
        try home.withLock {
            try home.writeAtomically(
                JSONEncoder().encode(Request(request: request, app: app)), to: home.selfTestRequestFile)
        }
        return request
    }

    /// The report for `request`, once the bridge has written it.
    public static func report(home: BridgeHome, request: String) -> SelfTestReport? {
        guard let data = try? readPrivateFile(home.selfTestReportFile, maximumSize: 1 << 20) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let report = try? decoder.decode(SelfTestReport.self, from: data), report.request == request else {
            return nil
        }
        return report
    }

    // Takes the waiting request, if there is one, so it runs once.
    static func take(home: BridgeHome) -> (request: String, app: BridgedApp)? {
        guard let data = try? readPrivateFile(home.selfTestRequestFile) else { return nil }
        unlink(home.selfTestRequestFile.path)
        return (try? JSONDecoder().decode(Request.self, from: data)).map { ($0.request, $0.app) }
    }

    static func write(_ report: SelfTestReport, home: BridgeHome) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try home.withLock { try home.writeAtomically(encoder.encode(report), to: home.selfTestReportFile) }
    }

    private struct Request: Codable {
        let request: String
        let app: BridgedApp
    }
}
