import Foundation
import Testing

@testable import AppleBridge

// Pins `docs/fixtures/reminders-writes`: each file is one request and the answer the door gives it over the fakes.
// `APPLE_BRIDGE_WRITE_FIXTURES=1 swift test --filter WriteFixtureTests` writes the files again from the door.
@Suite struct WriteFixtureTests {
    typealias Fake = FakeReminders

    struct Fixture: Codable, Equatable {
        struct Request: Codable, Equatable {
            let method: String
            let target: String
            let body: JSONValue
        }

        struct Reply: Codable, Equatable {
            let status: Int
            let body: JSONValue
        }

        let about: String
        let request: Request
        let answer: Reply
    }

    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let about: String
        let setUp: @Sendable (DoorUnderTest) -> (route: WriteRoute, target: String, body: JSONValue)
        var answer: (@Sendable (DoorUnderTest, WriteAnswer) -> WriteAnswer)?

        var testDescription: String { name }
    }

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "docs/fixtures/reminders-writes", directoryHint: .isDirectory)

    static let parcel = "9C1D3E5F-7A9B-4C1D-8E3F-5A7B9C1D3E5F"
    static let made = "2B9B55AF-3C4D-4E5F-8A6B-7C8D9E0F1A2B"
    static let child = "4D0A6B8C-1E2F-4A3B-9C4D-5E6F7A8B9C0D"
    static let section = "7E9F1A2B-3C4D-4E5F-8A6B-9C0D1E2F3A4B"
    static let newList = "3A5C7E9F-2B4D-4F6A-8C0E-1A3B5C7D9E0F"
    static let due = ReminderDate(date: "2031-03-14", time: "09:30", timeZone: "Europe/London")

    static func parcel(_ door: DoorUnderTest, _ edit: (inout ReminderDraft) -> Void = { _ in }) -> LibraryReminder {
        door.reminders.add(
            Fake.reminder(parcel) { draft in
                draft.notes = "Bring the slip"
                draft.due = due
                draft.start = due
                draft.priority = 5
                draft.tags = ["someday"]
                draft.alarms = [ReminderAlarm(type: .interval, interval: 0)]
                edit(&draft)
            })
    }

    static func change(_ reminder: LibraryReminder, _ body: [String: JSONValue]) -> (WriteRoute, String, JSONValue) {
        var fields = body
        fields["request"] = "change-1"
        fields["etag"] = fields["etag"] ?? .string(reminder.etag)
        return (.changeReminder(reminder.id), "/v1/reminders/reminders/\(reminder.id)/change", .object(fields))
    }

    static let createBody: JSONValue = [
        "request": "create-1", "list": .string(Fake.errands), "title": "Collect the parcel", "notes": "Bring the slip",
        "due": JSONValue(encoding: due), "priority": 1, "url": "https://example.com/tracking", "completed": false,
        "tags": ["errand"], "flagged": true, "parent": nil, "section": "This week",
    ]

    static let cases: [Case] = [
        Case(name: "create-reminder", about: "A create with every field. The section exists, so it is used.") { door in
            door.reminders.with { $0.nextIdentifiers = [made] }
            return (.createReminder, "/v1/reminders/reminders", createBody)
        },
        Case(
            name: "create-reminder-again",
            about: "The same create sent again after its answer was lost. Nothing new is made."
        ) { door in
            door.reminders.with { $0.nextIdentifiers = [made] }
            _ = door.send(.createReminder, createBody)
            return (.createReminder, "/v1/reminders/reminders", createBody)
        },
        Case(
            name: "create-reminder-since-deleted",
            about: "The same create sent again after the reminder it made was deleted. Nothing is made."
        ) { door in
            door.reminders.with { $0.nextIdentifiers = [made] }
            _ = door.send(.createReminder, createBody)
            door.reminders.with {
                $0.reminders[made] = nil
                $0.deletedReminders[made] = .some(nil)
            }
            return (.createReminder, "/v1/reminders/reminders", createBody)
        },
        Case(
            name: "create-reminder-identifier-changed",
            about:
                "A create whose reminder holds another identifier after its save than the one recorded before it. "
                + "The answer names the identifier Reminders holds, and the same request finds it."
        ) { door in
            door.reminders.with {
                $0.nextIdentifiers = [made]
                $0.savedIdentifiers = [child]
            }
            return (.createReminder, "/v1/reminders/reminders", createBody)
        },
        Case(name: "create-reminder-default-list", about: "A create that names no list goes to the default list.") {
            door in
            door.reminders.with { $0.nextIdentifiers = [made] }
            return (.createReminder, "/v1/reminders/reminders", ["request": "create-2", "title": "Water the plants"])
        },
        Case(name: "create-reminder-subtask", about: "A create under a parent reminder in the same list.") { door in
            _ = parcel(door)
            door.reminders.with { $0.nextIdentifiers = [child] }
            return (
                .createReminder, "/v1/reminders/reminders",
                [
                    "request": "create-3", "list": .string(Fake.errands), "title": "Print the label",
                    "parent": .string(parcel),
                ]
            )
        },
        Case(
            name: "create-reminder-capability-off",
            about: "A create while the flag capability is off: the reminder is made and the flag is not."
        ) { door in
            door.reminders.with { $0.nextIdentifiers = [made] }
            door.gate.turnOff(.flag)
            return (
                .createReminder, "/v1/reminders/reminders",
                ["request": "create-4", "list": .string(Fake.errands), "title": "Collect the parcel", "flagged": true]
            )
        },
        Case(
            name: "change-reminder",
            about: "A change of basic fields, tags and the section. The section's name matches without case."
        ) { door in
            change(
                parcel(door),
                [
                    "set": [
                        "title": "Collect the parcel from the depot",
                        "due": ["date": "2031-03-15", "time": nil, "timeZone": nil], "section": "later",
                    ],
                    "tags": ["add": ["errand"], "remove": ["someday"]],
                ])
        },
        Case(name: "change-reminder-new-section", about: "A section name the list doesn't have makes the section.") {
            door in
            door.reminders.with { $0.nextIdentifiers = [section] }
            return change(parcel(door), ["set": ["section": "Next month"]])
        },
        Case(name: "change-reminder-move", about: "A move to another list.") { door in
            change(parcel(door), ["set": ["list": .string(Fake.home)]])
        },
        Case(
            name: "change-reminder-conflict",
            about: "A change whose etag isn't the current one. The answer holds the reminder as it is now."
        ) { door in
            change(parcel(door), ["etag": "an-etag-read-earlier", "set": ["title": "Collect the parcel today"]])
        },
        Case(name: "change-reminder-not-found", about: "A change to a reminder Reminders doesn't hold.") { _ in
            (
                .changeReminder(parcel), "/v1/reminders/reminders/\(parcel)/change",
                ["request": "change-1", "etag": "an-etag-read-earlier", "set": ["title": "Collect the parcel today"]]
            )
        },
        Case(name: "change-reminder-shared-list", about: "A change to a reminder in a shared list.") { door in
            change(parcel(door) { $0.list = Fake.family }, ["set": ["title": "Collect the parcel today"]])
        },
        Case(name: "change-reminder-outside-limit", about: "A move to a list outside the owner's write limit.") {
            door in
            door.limit.allowed.withLock { $0 = [Fake.errands] }
            return change(parcel(door), ["set": ["list": .string(Fake.home)]])
        },
        Case(name: "change-reminder-invalid-date", about: "A due date that isn't a day of the calendar.") { door in
            change(parcel(door), ["set": ["due": ["date": "2031-02-30", "time": nil, "timeZone": nil]]])
        },
        Case(name: "change-reminder-invalid-tag", about: "A tag Reminders would clean into another tag.") { door in
            change(parcel(door), ["tags": ["add": ["two words"]]])
        },
        Case(name: "change-reminder-no-access", about: "A write while the bridge has no full access to Reminders.") {
            door in
            door.access.withLock { $0 = .denied }
            return change(parcel(door), ["set": ["title": "Collect the parcel today"]])
        },
        Case(
            name: "change-reminder-part-not-shown",
            about:
                "A change whose tags were saved twice and didn't show in the read-back. They may still be applied. "
                + "The other parts were applied."
        ) { door in
            door.reminders.with {
                $0.dropped = [.tags]
                $0.othersChanged = true
            }
            return change(parcel(door), ["set": ["priority": 1], "tags": ["add": ["errand"]]])
        },
        Case(
            name: "change-reminder-part-not-saved",
            about: "A change whose save through ReminderKit returned an error, so its tags weren't written."
        ) { door in
            door.reminders.with { $0.richRefusal = .failed("ReminderKit -3002") }
            return change(parcel(door), ["set": ["priority": 1], "tags": ["add": ["errand"]]])
        },
        Case(
            name: "change-reminder-moved-during-write",
            about: "A change to a reminder moved to another list in Reminders between the database read and the save."
        ) { door in
            door.reminders.with { $0.richRefusal = .listChanged }
            return change(parcel(door), ["tags": ["add": ["errand"]]])
        },
        Case(
            name: "change-reminder-capability-off",
            about: "A change that needs the sections capability while it is off."
        ) {
            door in
            door.gate.turnOff(.sections)
            return change(parcel(door), ["set": ["section": "Later"]])
        },
        Case(
            name: "change-reminder-url-in-attachment",
            about: "A URL change on a reminder whose URL is a rich link. The other parts are applied, the URL isn't."
        ) { door in
            change(
                parcel(door) {
                    $0.url = "https://example.com/rich-link"
                    $0.urlSource = .attachment
                }, ["set": ["url": "https://example.com/other", "priority": 1]])
        },
        Case(name: "change-reminder-section-ambiguous", about: "A section name two sections of the list match.") {
            door in
            door.reminders.with {
                $0.lists[Fake.errands] = $0.lists[Fake.errands]!.with(
                    sections: $0.lists[Fake.errands]!.sections + [ReminderSection(id: section, name: "later")])
            }
            return change(parcel(door), ["set": ["section": "LATER"]])
        },
        Case(
            name: "change-reminder-parent-moves-with-subtasks",
            about: "A move to another list of a reminder that has subtasks."
        ) { door in
            let reminder = parcel(door)
            door.reminders.add(Fake.reminder(child, title: "Print the label") { $0.parent = parcel })
            return change(reminder, ["set": ["list": .string(Fake.home)]])
        },
        Case(
            name: "change-reminder-outcome-unknown",
            about: "A write that didn't finish inside the bridge's deadline. It may still be applied.",
            setUp: { door in change(parcel(door), ["set": ["title": "Collect the parcel today"]]) },
            answer: { _, _ in .outcomeUnknown }),
        Case(
            name: "complete-occurrence",
            about: "Completing one occurrence of a repeating reminder. The series moves on to its next due date."
        ) { door in
            change(parcel(door) { $0.repeats = true }, ["occurrence": JSONValue(encoding: due)])
        },
        Case(
            name: "complete-occurrence-gone",
            about: "Completing an occurrence the reminder no longer has: it was completed elsewhere or moved."
        ) { door in
            change(
                parcel(door) { $0.repeats = true },
                ["occurrence": ["date": "2031-03-13", "time": "09:30", "timeZone": "Europe/London"]])
        },
        Case(
            name: "complete-repeating-needs-occurrence",
            about: "A plain completion of a reminder that repeats."
        ) { door in
            change(parcel(door) { $0.repeats = true }, ["set": ["completed": true]])
        },
        Case(name: "delete-reminder", about: "A delete that names the subtask it takes.") { door in
            let reminder = parcel(door)
            door.reminders.add(Fake.reminder(child, title: "Print the label") { $0.parent = parcel })
            return (
                .deleteReminder(parcel), "/v1/reminders/reminders/\(parcel)/delete",
                ["request": "delete-1", "etag": .string(reminder.etag), "subtasks": [.string(child)]]
            )
        },
        Case(
            name: "delete-reminder-unexpected-subtask",
            about: "A delete of a reminder that has a subtask the request doesn't name."
        ) { door in
            let reminder = parcel(door)
            door.reminders.add(Fake.reminder(child, title: "Print the label") { $0.parent = parcel })
            return (
                .deleteReminder(parcel), "/v1/reminders/reminders/\(parcel)/delete",
                ["request": "delete-1", "etag": .string(reminder.etag), "subtasks": []]
            )
        },
        Case(name: "restore-reminder", about: "A restore of a deleted reminder into a list, under the same id.") {
            door in
            door.reminders.with { $0.deletedReminders[parcel] = .some(nil) }
            return (
                .restoreReminder(parcel), "/v1/reminders/reminders/\(parcel)/restore",
                ["request": "restore-1", "list": .string(Fake.errands)]
            )
        },
        Case(name: "restore-reminder-not-shown", about: "A restore that saved twice and didn't show in the read-back.")
        {
            door in
            door.reminders.with {
                $0.deletedReminders[parcel] = .some(nil)
                $0.droppedRichSaves = 2
                $0.othersChanged = true
            }
            return (
                .restoreReminder(parcel), "/v1/reminders/reminders/\(parcel)/restore",
                ["request": "restore-1", "list": .string(Fake.errands)]
            )
        },
        Case(name: "restore-reminder-already", about: "A restore of a reminder that isn't deleted. Nothing is written.")
        {
            door in
            _ = parcel(door)
            return (
                .restoreReminder(parcel), "/v1/reminders/reminders/\(parcel)/restore",
                ["request": "restore-1", "list": .string(Fake.errands)]
            )
        },
        Case(name: "create-list", about: "A new list in the default list's account.") { door in
            door.reminders.with { $0.nextIdentifiers = [newList] }
            return (.createList, "/v1/reminders/lists", ["request": "list-1", "name": "Groceries", "account": nil])
        },
        Case(name: "rename-list", about: "A list's new name.") { door in
            (
                .renameList(Fake.home), "/v1/reminders/lists/\(Fake.home)/change",
                ["request": "list-2", "etag": .string(door.reminders.storedList(Fake.home)!.etag), "name": "House"]
            )
        },
        Case(name: "rename-list-not-shown", about: "A rename that saved and didn't show in the read-back.") { door in
            door.reminders.with { $0.dropsRenames = true }
            return (
                .renameList(Fake.home), "/v1/reminders/lists/\(Fake.home)/change",
                ["request": "list-2", "etag": .string(door.reminders.storedList(Fake.home)!.etag), "name": "House"]
            )
        },
        Case(name: "rename-list-conflict", about: "A rename whose etag isn't the current one.") { _ in
            (
                .renameList(Fake.home), "/v1/reminders/lists/\(Fake.home)/change",
                ["request": "list-2", "etag": "an-etag-read-earlier", "name": "House"]
            )
        },
        Case(name: "delete-list", about: "A delete of a list that holds no reminder.") { door in
            (
                .deleteList(Fake.home), "/v1/reminders/lists/\(Fake.home)/delete",
                ["request": "list-3", "etag": .string(door.reminders.storedList(Fake.home)!.etag)]
            )
        },
        Case(name: "delete-list-not-empty", about: "A delete of a list that still holds a reminder.") { door in
            _ = parcel(door)
            return (
                .deleteList(Fake.errands), "/v1/reminders/lists/\(Fake.errands)/delete",
                ["request": "list-3", "etag": .string(door.reminders.storedList(Fake.errands)!.etag)]
            )
        },
    ]

    static func fixture(_ testCase: Case) -> Fixture {
        let door = DoorUnderTest()
        let (route, target, body) = testCase.setUp(door)
        var answer = door.send(route, body)
        if let replace = testCase.answer { answer = replace(door, answer) }
        return Fixture(
            about: testCase.about, request: .init(method: "POST", target: target, body: body),
            answer: .init(status: answer.status, body: answer.body))
    }

    @Test(arguments: cases)
    func theDoorAnswersEachFixture(_ testCase: Case) throws {
        let file = Self.folder.appending(path: "\(testCase.name).json", directoryHint: .notDirectory)
        let expected = Self.fixture(testCase)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if ProcessInfo.processInfo.environment["APPLE_BRIDGE_WRITE_FIXTURES"] == "1" {
            try (encoder.encode(expected) + Data("\n".utf8)).write(to: file)
        }
        let pinned = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        #expect(pinned == expected)
        #expect(WriteRoute.matching(path: pinned.request.target) != nil)
    }

    @Test func everyFixtureFileHasACase() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter {
            $0.hasSuffix(".json")
        }
        #expect(Set(files) == Set(Self.cases.map { "\($0.name).json" }))
    }
}
