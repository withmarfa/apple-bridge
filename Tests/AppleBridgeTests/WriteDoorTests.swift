import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct WriteDoorTests {
    typealias Fake = FakeReminders

    let door = DoorUnderTest()

    private func change(_ reminder: LibraryReminder, _ set: [String: JSONValue] = [:], extra: [String: JSONValue] = [:])
        -> WriteAnswer
    {
        var body: [String: JSONValue] = ["request": "r-1", "etag": .string(reminder.etag), "set": .object(set)]
        body.merge(extra) { _, new in new }
        return door.send(.changeReminder(reminder.id), .object(body))
    }

    private func create(_ fields: [String: JSONValue], request: String = "c-1") -> WriteAnswer {
        var body = fields
        body["request"] = .string(request)
        if body["title"] == nil { body["title"] = "New reminder" }
        return door.send(.createReminder, .object(body))
    }

    private var saves: [String] {
        door.reminders.log.filter { !$0.hasPrefix("read ") && !$0.hasPrefix("start ") }
    }

    // MARK: The order of the checks

    @Test func accessComesFirst() {
        let reminder = door.reminders.add(Fake.reminder(list: Fake.family))
        door.access.withLock { $0 = .writeOnly }
        let answer = change(reminder, ["title": "Changed"])
        #expect(answer.status == 503)
        #expect(answer.reason == "reminders_access")
        #expect(saves.isEmpty)
    }

    @Test func listsComeBeforeTheEtag() {
        let reminder = door.reminders.add(Fake.reminder(list: Fake.family))
        let answer = door.send(
            .changeReminder(reminder.id), ["request": "r-1", "etag": "stale", "set": ["title": "Changed"]])
        #expect(answer.code == "shared_list")
    }

    @Test func theEtagComesBeforeTheValues() {
        let reminder = door.reminders.add(Fake.reminder())
        let answer = door.send(
            .changeReminder(reminder.id), ["request": "r-1", "etag": "stale", "set": ["priority": 12]])
        #expect(answer.status == 409)
    }

    @Test func theValuesComeBeforeTheCheckInTheProcess() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.sharedInProcess = [Fake.errands] }
        #expect(change(reminder, ["priority": 12]).code == "invalid_priority")
        #expect(change(reminder, ["due": ["date": "2031-02-30", "time": nil, "timeZone": nil]]).code == "invalid_date")
        #expect(change(reminder, ["url": "not a url"]).code == "invalid_url")
        #expect(change(reminder, extra: ["tags": ["add": ["two words"]]]).code == "invalid_tag")
        #expect(change(reminder, extra: ["tags": ["add": ["#hash"]]]).code == "invalid_tag")
        #expect(saves.isEmpty)
    }

    @Test func aListSharedOnlyInTheProcessIsRefusedAndNothingIsSaved() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.sharedInProcess = [Fake.errands] }
        let answer = change(reminder, ["title": "Changed"])
        #expect(answer.code == "shared_list")
        #expect(door.reminders.reminder(reminder.id)?.title == "Collect the parcel")
    }

    @Test func withNoCheckOfSharingInTheProcessNothingIsWritten() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.canCheckSharing = false }
        let answer = change(reminder, ["title": "Changed"])
        #expect(answer.status == 503)
        #expect(answer.reason == "sharing_unknown")
        #expect(door.reminders.reminder(reminder.id)?.title == "Collect the parcel")
        #expect(create(["list": .string(Fake.errands)]).reason == "sharing_unknown")
        #expect(door.reminders.with { $0.reminders.count } == 1)
    }

    // MARK: Every list a write touches

    @Test func theCurrentListComesFromTheDatabaseNeverTheRequest() {
        let reminder = door.reminders.add(Fake.reminder(list: Fake.family))
        let answer = change(reminder, ["list": .string(Fake.home)])
        #expect(answer.code == "shared_list")
    }

    @Test func aMoveChecksItsDestination() {
        let reminder = door.reminders.add(Fake.reminder())
        #expect(change(reminder, ["list": .string(Fake.family)]).code == "shared_list")
        door.limit.allowed.withLock { $0 = [Fake.errands] }
        #expect(change(reminder, ["list": .string(Fake.home)]).code == "outside_limit")
        #expect(change(reminder, ["list": "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"]).code == "list_not_found")
    }

    @Test func aParentInASharedListIsRefusedAsShared() {
        let parent = door.reminders.add(Fake.reminder(list: Fake.family))
        let reminder = door.reminders.add(Fake.reminder())
        #expect(change(reminder, ["parent": .string(parent.id)]).code == "shared_list")
        #expect(create(["list": .string(Fake.errands), "parent": .string(parent.id)]).code == "shared_list")
    }

    @Test func aRestoreChecksTheListItNamesAndTheListItLeft() {
        let id = UUID().uuidString
        door.reminders.with { $0.deletedReminders[id] = .some(Fake.family) }
        #expect(door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.errands)]).code == "shared_list")
        door.reminders.with { $0.deletedReminders[id] = .some(nil) }
        #expect(door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.family)]).code == "shared_list")
    }

    @Test func listWritesCheckTheListItself() {
        let family = door.reminders.storedList(Fake.family)!
        #expect(
            door.send(.renameList(Fake.family), ["request": "x", "etag": .string(family.etag), "name": "New"]).code
                == "shared_list")
        #expect(
            door.send(.deleteList(Fake.family), ["request": "x", "etag": .string(family.etag)]).code == "shared_list")
    }

    @Test func groupsSmartListsAndReadOnlyListsAreRefused() {
        let group = "D4E6A8BA-C2E3-4C4D-8E5F-6A7B8C9D0E1F"
        let locked = "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D"
        door.reminders.with {
            $0.lists[group] = Fake.list(group, "Group", kind: .group)
            $0.lists[locked] = Fake.list(locked, "Locked", readOnly: true)
        }
        #expect(create(["list": .string(group)]).code == "not_a_list")
        #expect(create(["list": .string(locked)]).code == "read_only_list")
    }

    @Test func theLimitIsCountedAndAnUnreadableLimitRefusesEveryWrite() {
        door.limit.allowed.withLock { $0 = [Fake.home] }
        #expect(create(["list": .string(Fake.errands)]).code == "outside_limit")
        #expect(create(["list": .string(Fake.errands)], request: "c-2").code == "outside_limit")
        #expect(door.engine.outsideLimit.value == 2)
        door.limit.fails.withLock { $0 = true }
        #expect(create(["list": .string(Fake.home)], request: "c-3").reason == "write_failed")
        #expect(door.door().capabilities().off["write"]?.contains("limits.json") == true)
        #expect(door.door().writeLimit() == AppStatus.WriteLimit(lists: nil, readable: false, refused: 2))
        door.limit.fails.withLock { $0 = false }
        #expect(door.door().writeLimit() == AppStatus.WriteLimit(lists: [Fake.home], readable: true, refused: 2))
    }

    // MARK: Conflicts and deletes

    @Test func aStaleEtagAnswersTheReminderAsItIsNow() throws {
        let reminder = door.reminders.add(Fake.reminder())
        let answer = door.send(
            .changeReminder(reminder.id), ["request": "r-1", "etag": "stale", "set": ["title": "Changed"]])
        #expect(answer.status == 409)
        #expect(answer.reminder?["etag"]?.string == reminder.etag)
        #expect(answer.body.object?["list"]?.object?["etag"]?.string == door.reminders.storedList(Fake.errands)?.etag)
        #expect(door.reminders.reminder(reminder.id)?.title == "Collect the parcel")
    }

    @Test func aDeleteNamesTheSubtasksItTakes() {
        let parent = door.reminders.add(Fake.reminder())
        let child = door.reminders.add(Fake.reminder { $0.parent = parent.id })
        let other = door.reminders.add(Fake.reminder { $0.parent = parent.id })
        let partial = door.send(
            .deleteReminder(parent.id), ["request": "d", "etag": .string(parent.etag), "subtasks": [.string(child.id)]])
        #expect(partial.status == 409)
        #expect(door.reminders.reminder(parent.id) != nil)
        let whole = door.send(
            .deleteReminder(parent.id),
            ["request": "d", "etag": .string(parent.etag), "subtasks": [.string(child.id), .string(other.id)]])
        #expect(whole.status == 200)
        #expect(door.reminders.reminder(parent.id) == nil)
        let again = door.send(
            .deleteReminder(parent.id), ["request": "d", "etag": .string(parent.etag), "subtasks": []])
        #expect(again.body == ["deleted": true])
        let nowhere = door.send(
            .deleteReminder(UUID().uuidString), ["request": "d", "etag": "x", "subtasks": []])
        #expect(nowhere.status == 404)
    }

    @Test func aDeleteThatDoesNotShowIsAnUnknownOutcome() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.dropsDeletes = true }
        let answer = door.send(
            .deleteReminder(reminder.id), ["request": "d", "etag": .string(reminder.etag), "subtasks": []])
        #expect(answer.status == 504)
    }

    // MARK: The read-back

    @Test func aReminderDeletedDuringTheWriteIsNotFound() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.afterSave = { state, id in state.reminders[id] = nil } }
        #expect(change(reminder, ["title": "Changed"]).status == 404)
    }

    @Test func aFieldThatDoesNotShowAfterItsSaveReturnedMayStillBeApplied() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.dropped = [.title] }
        let answer = change(reminder, ["title": "Changed", "priority": 1])
        #expect(answer.status == 200)
        #expect(answer.notApplied == ["title:outcome_unknown"])
        #expect(answer.reminder?["priority"] == .integer(1))
    }

    @Test func aPartWhoseSaveReturnedAnErrorIsNotChanged() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.richRefusal = .failed("remindd 4097") }
        let answer = change(reminder, ["title": "Changed", "flagged": true])
        #expect(answer.status == 200)
        #expect(answer.notApplied == ["flagged:not_changed"])
    }

    @Test func aReadThatFailsAfterTheSaveIsAnUnknownOutcome() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with {
            $0.afterSave = { state, _ in state.unavailable = Unavailable(.storeBusy, message: "Busy.") }
        }
        #expect(change(reminder, ["title": "Changed"], extra: ["tags": ["add": ["errand"]]]).status == 504)
        door.reminders.with { $0.unavailable = nil }
        #expect(create(["list": .string(Fake.errands), "flagged": true]).status == 504)
    }

    @Test func anyOtherValueIsAppliedAndAnsweredAsStored() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with {
            $0.afterSave = { state, id in
                state.reminders[id] = state.reminders[id]?.with { $0.title = "Changed, as Reminders keeps it" }
            }
        }
        let answer = change(reminder, ["title": "Changed"])
        #expect(answer.notApplied.isEmpty)
        #expect(answer.reminder?["title"]?.string == "Changed, as Reminders keeps it")
    }

    @Test func aValueAlreadyHeldIsAppliedWithoutASave() {
        let due = ReminderDate(date: "2031-03-14", time: "09:30", timeZone: "Europe/London")
        let reminder = door.reminders.add(
            Fake.reminder {
                $0.due = due
                $0.tags = ["errand"]
            })
        let answer = change(
            reminder, ["title": "Collect the parcel", "due": JSONValue(encoding: due)],
            extra: ["tags": ["add": ["Errand"]]])
        #expect(answer.status == 200)
        #expect(answer.notApplied.isEmpty)
        #expect(saves.isEmpty)
    }

    @Test func aDueServedToTheMinuteIsNeverWrittenBack() {
        let due = ReminderDate(date: "2031-03-14", time: "09:30", timeZone: nil)
        let reminder = door.reminders.add(Fake.reminder { $0.due = due })
        let answer = change(reminder, ["due": JSONValue(encoding: due), "priority": 5])
        #expect(answer.status == 200)
        #expect(saves == ["basic change priority expecting \(Fake.errands)"])
    }

    @Test func aRepeatingReminderCompletesOnlyTheOccurrenceItNames() {
        let due = ReminderDate(date: "2031-03-14", time: "08:00", timeZone: "Europe/London")
        let reminder = door.reminders.add(
            Fake.reminder {
                $0.due = due
                $0.repeats = true
            })
        #expect(change(reminder, ["completed": true]).code == "repeating_needs_occurrence")
        let other = ReminderDate(date: "2031-03-13", time: "08:00", timeZone: "Europe/London")
        #expect(change(reminder, extra: ["occurrence": JSONValue(encoding: other)]).code == "not_repeating_occurrence")
        // Both refusals come from the door, before any save.
        #expect(saves.isEmpty)
        let answer = change(reminder, extra: ["occurrence": JSONValue(encoding: due)])
        #expect(answer.status == 200)
        #expect(answer.notApplied.isEmpty)
        #expect(answer.reminder?["completed"] == false)
        #expect(answer.reminder?["due"]?.object?["date"]?.string == "2031-03-15")
        #expect(
            change(reminder, ["completed": true], extra: ["occurrence": JSONValue(encoding: due)]).code
                == "invalid_request")
    }

    @Test func anOccurrenceThatDidNotMoveOnIsNotApplied() {
        let due = ReminderDate(date: "2031-03-14", time: "08:00", timeZone: nil)
        let reminder = door.reminders.add(
            Fake.reminder {
                $0.due = due
                $0.repeats = true
            })
        door.reminders.with { $0.dropped = [.occurrence] }
        #expect(
            change(reminder, extra: ["occurrence": JSONValue(encoding: due)]).notApplied
                == ["occurrence:outcome_unknown"])
    }

    @Test func aURLHeldInAnAttachmentIsReadAndNotWritten() {
        let reminder = door.reminders.add(
            Fake.reminder {
                $0.url = "https://example.com/rich"
                $0.urlSource = .attachment
            })
        let answer = change(reminder, ["url": "https://example.com/other", "title": "Changed"])
        #expect(answer.status == 200)
        #expect(answer.notApplied == ["url:url_in_attachment"])
        #expect(answer.reminder?["title"]?.string == "Changed")
        #expect(answer.reminder?["url"]?.string == "https://example.com/rich")
        #expect(!saves.contains { $0.contains("url") })
        #expect(change(reminder, ["url": "https://example.com/rich"]).notApplied.isEmpty)
    }

    // MARK: The gate

    @Test func aPrivatePartThatFailsTwiceWithNoOtherWriterTurnsOff() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.dropped = [.flagged] }
        let answer = change(reminder, ["flagged": true])
        #expect(answer.notApplied == ["flagged:outcome_unknown"])
        #expect(door.reminders.log.filter { $0.hasPrefix("rich change") }.count == 2)
        #expect(door.gate.offMessage(.flag) != nil)
        #expect(door.gate.offMessage(.tags) == nil)
        let refused = change(door.reminders.reminder(reminder.id)!, ["flagged": true])
        #expect(refused.code == "capability_off")
        let created = create(["list": .string(Fake.errands), "flagged": true, "priority": 1], request: "c-9")
        #expect(created.status == 200)
        #expect(created.notApplied == ["flagged:capability_off"])
        door.gate.turnOn([.flag])
        #expect(door.gate.offMessage(.flag) == nil)
    }

    @Test func aRefusedRetryAfterASaveThatReturnedLeavesThePartUnknown() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with {
            $0.dropped = [.flagged]
            $0.afterSave = { state, _ in state.richRefusal = .listChanged }
        }
        let answer = change(reminder, ["flagged": true])
        #expect(answer.status == 200)
        #expect(answer.notApplied == ["flagged:outcome_unknown"])
        #expect(door.gate.offMessage(.flag) == nil)
    }

    @Test(arguments: [true, nil] as [Bool?])
    func anotherWriterOrAnUnknownHistoryKeepsTheActionOn(others: Bool?) {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with {
            $0.dropped = [.tags]
            $0.othersChanged = others
        }
        #expect(change(reminder, extra: ["tags": ["add": ["errand"]]]).notApplied == ["tags:outcome_unknown"])
        #expect(door.gate.offMessage(.tags) == nil)
    }

    @Test func aSectionWriteAsksTheListsHistory() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.dropped = [.section] }
        _ = change(reminder, ["section": "Later"])
        #expect(door.reminders.log.contains("read history of the list"))
        #expect(door.gate.offMessage(.sections) != nil)
    }

    @Test func aSecondTryThatLandsKeepsTheActionOn() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.droppedRichSaves = 1 }
        let answer = change(reminder, ["flagged": true])
        #expect(answer.notApplied.isEmpty)
        #expect(door.gate.offMessage(.flag) == nil)
    }

    @Test func aMissingSelectorTurnsOneActionOff() {
        door.reminders.with { $0.missing[.sections] = ["REMListChangeItem -sectionsContextChangeItem"] }
        let reminder = door.reminders.add(Fake.reminder())
        #expect(change(reminder, ["section": "Later"]).code == "capability_off")
        #expect(change(reminder, ["flagged": true]).status == 200)
    }

    // MARK: Creates and the journal

    @Test func aCreateSentTwiceMakesOneReminder() {
        let first = create(["list": .string(Fake.errands), "tags": ["errand"]])
        let again = create(["list": .string(Fake.errands), "tags": ["errand"]])
        #expect(first.body.object?["made"] == "new")
        #expect(again.body.object?["made"] == "already")
        #expect(first.body.object?["id"] == again.body.object?["id"])
        #expect(door.reminders.with { $0.reminders.count } == 1)
    }

    @Test func aCreateFoundAgainAfterADeleteIsAnsweredAsDeleted() throws {
        let first = create(["list": .string(Fake.errands)])
        let id = try #require(first.body.object?["id"]?.string)
        door.reminders.with {
            $0.reminders[id] = nil
            $0.deletedReminders[id] = .some(nil)
        }
        #expect(create(["list": .string(Fake.errands)]).body.object?["made"] == "deleted")
        door.reminders.with {
            $0.deletedReminders[id] = nil
            $0.purgedReminders = [id]
        }
        #expect(create(["list": .string(Fake.errands)]).body.object?["made"] == "deleted")
        door.reminders.with { $0.purgedReminders = [] }
        #expect(create(["list": .string(Fake.errands)]).status == 504)
        door.now.withLock { $0 += 10 * 60 }
        #expect(create(["list": .string(Fake.errands)]).body.object?["made"] == "new")
    }

    @Test func aCreateWhoseFirstTryLandedFinishesOnlyThePrivateParts() throws {
        door.reminders.with {
            $0.richRefusal = .failed("remindd 4097")
            $0.othersChanged = true
        }
        let first = create(["list": .string(Fake.errands), "flagged": true, "title": "First"])
        #expect(first.notApplied == ["flagged:not_changed"])
        let id = try #require(first.body.object?["id"]?.string)
        door.reminders.with {
            $0.richRefusal = nil
            $0.reminders[id] = $0.reminders[id]?.with { $0.title = "Renamed on the phone" }
        }
        let again = create(["list": .string(Fake.errands), "flagged": true, "title": "First"])
        #expect(again.body.object?["made"] == "already")
        #expect(again.notApplied.isEmpty)
        #expect(door.reminders.reminder(id)?.flagged == true)
        #expect(door.reminders.reminder(id)?.title == "Renamed on the phone")
    }

    @Test func aCreateThatCannotBeRecordedIsNotMade() {
        door.journal.failsToRecord.withLock { $0 = true }
        let answer = create(["list": .string(Fake.errands)])
        #expect(answer.reason == "write_failed")
        #expect(door.reminders.with { $0.reminders.isEmpty })
    }

    @Test func aCreateWithNoListGoesToTheDefaultList() {
        #expect(create([:]).reminder?["list"]?.string == Fake.errands)
        door.reminders.with { $0.defaultList = Fake.family }
        #expect(create([:], request: "c-2").code == "shared_list")
        door.reminders.with { $0.defaultList = nil }
        #expect(create([:], request: "c-3").code == "list_not_found")
    }

    @Test func aCreateReportsEachPartAsStored() {
        let answer = create([
            "list": .string(Fake.errands), "notes": "Bring the slip", "priority": 1, "url": "https://example.com/",
            "due": ["date": "2031-03-14", "time": "09:30", "timeZone": "Europe/London"], "tags": ["errand", "Errand"],
            "flagged": true, "section": "later",
        ])
        #expect(answer.status == 200)
        #expect(answer.notApplied.isEmpty)
        #expect(answer.reminder?["tags"] == ["errand"])
        #expect(answer.reminder?["section"]?.string == Fake.later)
        #expect(answer.reminder?["flagged"] == true)
    }

    @Test func aDroppedBasicFieldOnACreateIsReported() {
        door.reminders.with { $0.dropped = [.notes] }
        #expect(create(["list": .string(Fake.errands), "notes": "Lost"]).notApplied == ["notes:outcome_unknown"])
    }

    @Test func aNewReminderWhoseIdentifierChangesOnSaveIsFoundAgainAndNeverMadeTwice() {
        let saved = UUID().uuidString
        door.reminders.with { $0.savedIdentifiers = [saved] }
        let first = create(["list": .string(Fake.errands)])
        #expect(first.status == 504)
        #expect(first.body.object?["id"]?.string == saved)
        let entry = door.journal.entries.withLock { $0["reminder c-1"] }
        #expect(entry == JournalEntry(id: saved, saved: door.now.withLock { $0 }))
        let again = create(["list": .string(Fake.errands)])
        #expect(again.body.object?["made"] == "already")
        #expect(again.body.object?["id"]?.string == saved)
        #expect(door.reminders.with { $0.reminders.count } == 1)
    }

    @Test func aNewListWhoseIdentifierChangesOnSaveIsFoundAgainAndNeverMadeTwice() {
        door.limit.allowed.withLock { $0 = [Fake.errands] }
        let saved = UUID().uuidString
        door.reminders.with { $0.savedIdentifiers = [saved] }
        let first = door.send(.createList, ["request": "l-1", "name": "Groceries"])
        #expect(first.status == 504)
        #expect(first.body.object?["id"]?.string == saved)
        #expect(door.limit.allowed.withLock { $0?.contains(saved) } == true)
        let again = door.send(.createList, ["request": "l-1", "name": "Groceries"])
        #expect(again.body.object?["made"] == "already")
        #expect(door.reminders.with { $0.lists.count } == 4)
    }

    private var creates: Int {
        saves.filter { $0.hasPrefix("basic create") }.count
    }

    private func createSavedAndNotShown(after elapsed: TimeInterval) throws -> (id: String, again: WriteAnswer) {
        door.reminders.with { $0.afterSave = { state, id in state.reminders[id] = nil } }
        let first = create(["list": .string(Fake.errands)])
        #expect(first.status == 504)
        let id = try #require(first.body.object?["id"]?.string)
        door.reminders.with { $0.afterSave = nil }
        door.now.withLock { $0 += elapsed }
        return (id, create(["list": .string(Fake.errands)]))
    }

    @Test func aCreateWhoseSaveReturnedAndDoesNotShowYetIsNeverMadeTwice() throws {
        let (id, again) = try createSavedAndNotShown(after: 10 * 60 - 1)
        #expect(again.status == 504)
        #expect(again.body.object?["id"]?.string == id)
        #expect(door.reminders.with { $0.reminders.isEmpty })
        #expect(creates == 1)
    }

    @Test func aCreateSavedTenMinutesAgoThatStillDoesNotShowIsMadeAgain() throws {
        let (id, again) = try createSavedAndNotShown(after: 10 * 60)
        #expect(again.body.object?["made"] == "new")
        #expect(again.body.object?["id"]?.string != id)
        #expect(door.reminders.with { $0.reminders.count } == 1)
        #expect(creates == 2)
    }

    @Test func aCreateWhoseSaveReturnedAnErrorIsMadeOnTheRetry() {
        door.reminders.with { $0.createRefusal = .failed("remindd 4097") }
        #expect(create(["list": .string(Fake.errands)]).reason == "write_failed")
        door.reminders.with { $0.createRefusal = nil }
        #expect(create(["list": .string(Fake.errands)]).body.object?["made"] == "new")
        #expect(door.reminders.with { $0.reminders.count } == 1)
    }

    private func listSavedAndNotShown(after elapsed: TimeInterval) throws -> (id: String, again: WriteAnswer) {
        door.reminders.with { $0.afterSave = { state, id in state.lists[id] = nil } }
        let first = door.send(.createList, ["request": "l-1", "name": "Groceries"])
        #expect(first.status == 504)
        let id = try #require(first.body.object?["id"]?.string)
        door.reminders.with { $0.afterSave = nil }
        door.now.withLock { $0 += elapsed }
        return (id, door.send(.createList, ["request": "l-1", "name": "Groceries"]))
    }

    @Test func aListWhoseSaveReturnedAndDoesNotShowYetIsNeverMadeTwice() throws {
        let (id, again) = try listSavedAndNotShown(after: 10 * 60 - 1)
        #expect(again.status == 504)
        #expect(again.body.object?["id"]?.string == id)
        #expect(door.reminders.with { $0.lists.count } == 3)
        #expect(creates == 1)
    }

    @Test func aListSavedTenMinutesAgoThatStillDoesNotShowIsMadeAgain() throws {
        let (id, again) = try listSavedAndNotShown(after: 10 * 60)
        #expect(again.body.object?["made"] == "new")
        #expect(again.body.object?["id"]?.string != id)
        #expect(door.reminders.with { $0.lists.count } == 4)
        #expect(creates == 2)
    }

    @Test func aListWhoseSaveReturnedAnErrorIsMadeOnTheRetry() {
        door.reminders.with { $0.createRefusal = .failed("remindd 4097") }
        #expect(door.send(.createList, ["request": "l-1", "name": "Groceries"]).reason == "write_failed")
        door.reminders.with { $0.createRefusal = nil }
        #expect(door.send(.createList, ["request": "l-1", "name": "Groceries"]).body.object?["made"] == "new")
        #expect(door.reminders.with { $0.lists.count } == 4)
    }

    // MARK: Subtasks and sections

    @Test func subtasksAreOneLevelInOneList() {
        let parent = door.reminders.add(Fake.reminder())
        let child = door.reminders.add(Fake.reminder { $0.parent = parent.id })
        let elsewhere = door.reminders.add(Fake.reminder(list: Fake.home))
        let loose = door.reminders.add(Fake.reminder())
        #expect(change(loose, ["parent": .string(child.id)]).code == "nested_subtask")
        #expect(change(parent, ["parent": .string(loose.id)]).code == "nested_subtask")
        #expect(change(loose, ["parent": .string(loose.id)]).code == "nested_subtask")
        #expect(change(loose, ["parent": .string(elsewhere.id)]).code == "parent_in_another_list")
        #expect(change(loose, ["parent": .string(UUID().uuidString)]).code == "parent_not_found")
        #expect(change(child, ["list": .string(Fake.home)]).code == "subtask_moves_with_parent")
        #expect(change(parent, ["list": .string(Fake.home)]).code == "parent_moves_with_subtasks")
        #expect(change(loose, ["parent": .string(parent.id)]).reminder?["parent"]?.string == parent.id)
        let out = change(door.reminders.reminder(child.id)!, ["parent": nil])
        #expect(out.reminder?["parent"] == .null)
        #expect(door.reminders.reminder(child.id) != nil)
    }

    @Test func sectionsMatchByNameExactThenWithoutCase() {
        let reminder = door.reminders.add(Fake.reminder())
        #expect(change(reminder, ["section": "Later"]).reminder?["section"]?.string == Fake.later)
        let folded = change(door.reminders.reminder(reminder.id)!, ["section": "this WEEK"])
        #expect(folded.reminder?["section"]?.string == Fake.thisWeek)
        door.reminders.with {
            $0.lists[Fake.errands] = $0.lists[Fake.errands]!.with(
                sections: $0.lists[Fake.errands]!.sections + [ReminderSection(id: UUID().uuidString, name: "later")])
        }
        #expect(change(door.reminders.reminder(reminder.id)!, ["section": "Later"]).status == 200)
        #expect(change(door.reminders.reminder(reminder.id)!, ["section": "LATER"]).code == "section_ambiguous")
    }

    @Test func aNewSectionKeepsTheOrderOfTheOthers() {
        let reminder = door.reminders.add(Fake.reminder())
        let answer = change(reminder, ["section": "Someday"])
        let names = door.reminders.storedList(Fake.errands)?.sections.map(\.name)
        #expect(names == ["This week", "Later", "Someday"])
        #expect(answer.body.object?["list"]?.object?["sections"]?.array?.count == 3)
        #expect(change(door.reminders.reminder(reminder.id)!, ["section": nil]).reminder?["section"] == .null)
    }

    @Test func aSubtaskHasNoSectionOfItsOwn() {
        let parent = door.reminders.add(Fake.reminder())
        let child = door.reminders.add(Fake.reminder { $0.parent = parent.id })
        #expect(change(child, ["section": "Later"]).code == "section_on_subtask")
        #expect(create(["parent": .string(parent.id), "section": "Later"]).code == "section_on_subtask")
    }

    // MARK: Restore

    @Test func aRestoreBringsTheSameReminderBack() {
        let id = UUID().uuidString
        door.reminders.with { $0.deletedReminders[id] = .some(nil) }
        let answer = door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.errands)])
        #expect(answer.body.object?["restored"] == "now")
        #expect(answer.reminder?["id"]?.string == id)
        let again = door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.home)])
        #expect(again.body.object?["restored"] == "already")
        #expect(
            door.send(.restoreReminder(UUID().uuidString), ["request": "x", "list": .string(Fake.errands)]).status
                == 404)
    }

    @Test func aRestoreThatSavedAndNeverShowsIsAnUnknownOutcomeAndTurnsRestoreOff() {
        let id = UUID().uuidString
        door.reminders.with {
            $0.deletedReminders[id] = .some(nil)
            $0.droppedRichSaves = 2
        }
        let answer = door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.errands)])
        #expect(answer.status == 504)
        #expect(door.gate.offMessage(.restore) != nil)
        #expect(
            door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.errands)]).code == "capability_off")
    }

    @Test func aRestoreWhoseSavesReturnedAnErrorWroteNothing() {
        let id = UUID().uuidString
        door.reminders.with {
            $0.deletedReminders[id] = .some(nil)
            $0.richRefusal = .failed("remindd 4097")
        }
        let answer = door.send(.restoreReminder(id), ["request": "x", "list": .string(Fake.errands)])
        #expect(answer.reason == "write_failed")
    }

    // MARK: ReminderKit's own refusals

    @Test func reminderKitsOwnRefusalsAreAnsweredAndNeverTurnAnActionOff() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.richRefusal = .listChanged }
        #expect(change(reminder, ["flagged": true]).status == 409)
        door.reminders.with { $0.richRefusal = .notFound }
        #expect(change(reminder, ["flagged": true]).status == 404)
        door.reminders.with { $0.richRefusal = .sharingUnknown }
        let unknown = change(reminder, ["flagged": true])
        #expect(unknown.status == 503)
        #expect(unknown.reason == "sharing_unknown")
        #expect(door.reminders.log.filter { $0.hasPrefix("rich change") }.count == 3)
        #expect(door.gate.offMessage(.flag) == nil)
    }

    @Test func aReminderKitRefusalAfterTheBasicSaveIsReportedForItsParts() {
        let reminder = door.reminders.add(Fake.reminder())
        door.reminders.with { $0.richRefusal = .listChanged }
        let answer = change(reminder, ["title": "Changed", "flagged": true])
        #expect(answer.status == 200)
        #expect(answer.notApplied == ["flagged:conflict"])
        #expect(answer.reminder?["title"]?.string == "Changed")
        #expect(door.gate.offMessage(.flag) == nil)
    }

    // MARK: Lists

    @Test func listsAreMadeRenamedAndDeletedOnlyWhenEmpty() throws {
        door.limit.allowed.withLock { $0 = [Fake.errands] }
        let made = door.send(.createList, ["request": "l-1", "name": "Groceries"])
        let id = try #require(made.body.object?["id"]?.string)
        #expect(made.body.object?["made"] == "new")
        #expect(door.limit.allowed.withLock { $0?.contains(id) } == true)
        #expect(door.send(.createList, ["request": "l-1", "name": "Groceries"]).body.object?["made"] == "already")
        let list = try #require(door.reminders.storedList(id))
        #expect(door.send(.renameList(id), ["request": "x", "etag": "stale", "name": "Food"]).status == 409)
        let renamed = door.send(.renameList(id), ["request": "x", "etag": .string(list.etag), "name": "Food"])
        #expect(renamed.body.object?["list"]?.object?["name"]?.string == "Food")
        door.reminders.with { $0.dropsRenames = true }
        let food = door.reminders.storedList(id)!
        #expect(
            door.send(.renameList(id), ["request": "x", "etag": .string(food.etag), "name": "Meals"]).status == 504)
        door.reminders.with { $0.dropsRenames = false }
        door.reminders.add(Fake.reminder(list: id) { $0.completed = true })
        let current = try #require(door.reminders.storedList(id))
        #expect(door.send(.deleteList(id), ["request": "x", "etag": .string(current.etag)]).code == "list_not_empty")
        door.reminders.with { state in state.reminders = state.reminders.filter { $0.value.list != id } }
        #expect(door.send(.deleteList(id), ["request": "x", "etag": .string(current.etag)]).body == ["deleted": true])
        #expect(door.send(.deleteList(id), ["request": "x", "etag": .string(current.etag)]).body == ["deleted": true])
        #expect(door.send(.createList, ["request": "l-1", "name": "Groceries"]).body.object?["made"] == "deleted")
    }

    @Test func aListInAnUnknownAccountIsRefused() {
        let answer = door.send(
            .createList, ["request": "l-1", "name": "Groceries", "account": "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"])
        #expect(answer.code == "account_not_found")
    }

    // MARK: The door's queue and deadline

    @Test func theDeadlineIsShorterThanTheClients() {
        #expect(BridgeProtocol.writeDeadline < .seconds(15))
    }

    @Test func aWriteThatOutlivesTheDeadlineIsAnUnknownOutcome() async throws {
        let door = self.door.door(deadline: .milliseconds(200))
        let reminders = self.door.reminders
        let reminder = reminders.add(Fake.reminder())
        reminders.blocksSaves.withLock { $0 = true }
        let body = Answer.encode(
            JSONValue.object(["request": "r-1", "etag": .string(reminder.etag), "set": ["title": "Changed"]]))
        async let first = door.answer(.changeReminder(reminder.id), body: body)
        // Waits until the first write is inside its save, so the retry finds it still running.
        await reminders.saveHasStarted()
        let retry = await door.answer(.changeReminder(reminder.id), body: body)
        #expect(retry.status == 504)
        let answer = await first
        #expect(answer.status == 504)
        reminders.gate.signal()
    }

    @Test func writesRunOneAtATime() async throws {
        let door = self.door.door()
        let reminders = self.door.reminders
        let one = reminders.add(Fake.reminder())
        let two = reminders.add(Fake.reminder())
        reminders.blocksSaves.withLock { $0 = true }
        let first = Task {
            await door.answer(
                .changeReminder(one.id),
                body: Answer.encode(
                    JSONValue.object(["request": "a", "etag": .string(one.etag), "set": ["title": "A"]])))
        }
        await reminders.saveHasStarted()
        let second = Task {
            await door.answer(
                .changeReminder(two.id),
                body: Answer.encode(
                    JSONValue.object(["request": "b", "etag": .string(two.etag), "set": ["title": "B"]])))
        }
        try await Task.sleep(for: .milliseconds(100))
        // The second write hasn't reached its save while the first is held in its own.
        #expect(reminders.log.filter { $0.hasPrefix("start basic change") }.count == 1)
        reminders.blocksSaves.withLock { $0 = false }
        reminders.gate.signal()
        #expect(await first.value.status == 200)
        #expect(await second.value.status == 200)
    }

    @Test func statusReportsEachCapability() {
        let writes = door.door()
        #expect(writes.capabilities().on == ["write", "tags", "flag", "subtasks", "sections", "restore"])
        door.gate.turnOff(.tags)
        #expect(writes.capabilities().off.keys.sorted() == ["tags"])
        door.access.withLock { $0 = .denied }
        #expect(writes.capabilities().off.count == 6)
        door.access.withLock { $0 = .fullAccess }
        door.reminders.with { $0.canCheckSharing = false }
        #expect(writes.capabilities().off["write"] != nil)
    }
}
