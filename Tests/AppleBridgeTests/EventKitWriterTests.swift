import EventKit
import Foundation
import Testing

@testable import AppleBridge

// The parts of the EventKit writer that need no store. No test here makes an `EKEventStore`.
@Suite struct EventKitWriterTests {
    private func parts(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int? = nil, _ minute: Int? = nil, _ second: Int? = nil,
        zone: String? = nil
    ) -> DateComponents {
        DateComponents(
            timeZone: zone.flatMap(TimeZone.init(identifier:)), year: year, month: month, day: day, hour: hour,
            minute: minute, second: second)
    }

    @Test func componentsAlwaysHoldYearMonthAndDay() throws {
        let allDay = try #require(EventKitWriter.components(ReminderDate(date: "2031-03-14", time: nil, timeZone: nil)))
        #expect(allDay.year == 2031 && allDay.month == 3 && allDay.day == 14 && allDay.hour == nil)
        let zoned = try #require(
            EventKitWriter.components(ReminderDate(date: "2031-03-14", time: "09:30", timeZone: "Europe/London")))
        #expect(
            zoned.hour == 9 && zoned.minute == 30 && zoned.second == 0 && zoned.timeZone?.identifier == "Europe/London")
        #expect(EventKitWriter.components(ReminderDate(date: "2031-14", time: nil, timeZone: nil)) == nil)
        #expect(
            EventKitWriter.components(ReminderDate(date: "2031-03-14", time: nil, timeZone: "Europe/London")) == nil)
    }

    @Test func aStartDateIsTheDueDatesMomentOnlyWhenEveryPartAgrees() {
        #expect(EventKitWriter.sameMoment(start: parts(2031, 3, 14, 0, 0, 0), due: parts(2031, 3, 14)))
        #expect(!EventKitWriter.sameMoment(start: parts(2031, 3, 14, 9, 0, 0), due: parts(2031, 3, 14)))
        #expect(EventKitWriter.sameMoment(start: parts(2031, 3, 14, 9, 30, 0), due: parts(2031, 3, 14, 9, 30)))
        #expect(!EventKitWriter.sameMoment(start: parts(2031, 3, 14, 9, 30, 12), due: parts(2031, 3, 14, 9, 30, 0)))
        #expect(
            !EventKitWriter.sameMoment(
                start: parts(2031, 3, 14, 9, 30, zone: "Europe/London"), due: parts(2031, 3, 14, 9, 30)))
        #expect(EventKitWriter.sameMoment(start: nil, due: nil))
        #expect(!EventKitWriter.sameMoment(start: parts(2031, 3, 14), due: nil))
    }

    @Test func aServedDateIsToTheMinuteAndAZonedTimeIsReadInItsZone() {
        #expect(ReminderDate(served: parts(2031, 3, 14)) == ReminderDate(date: "2031-03-14", time: nil, timeZone: nil))
        #expect(
            ReminderDate(served: parts(2031, 3, 14, 9, 30, 59))
                == ReminderDate(date: "2031-03-14", time: "09:30", timeZone: nil))
        #expect(
            ReminderDate(served: parts(2031, 7, 1, 23, 45, 0, zone: "America/New_York"))
                == ReminderDate(date: "2031-07-01", time: "23:45", timeZone: "America/New_York"))
    }

    @Test func aZonedDueTimeGetsARelativeAlertAndAFloatingOneADatedAlert() throws {
        let zoned = try #require(DueAlert.alarm(for: parts(2031, 3, 14, 9, 30, 0, zone: "America/New_York")))
        #expect(zoned.absoluteDate == nil && zoned.relativeOffset == 0)
        let floating = try #require(DueAlert.alarm(for: parts(2031, 3, 14, 9, 30, 0)))
        #expect(floating.absoluteDate == DueAlert.instant(parts(2031, 3, 14, 9, 30, 0)))
        #expect(DueAlert.isDated(floating, at: parts(2031, 3, 14, 9, 30, 0)))
        #expect(!DueAlert.isDated(floating, at: parts(2031, 3, 14, 9, 31, 0)))
        #expect(DueAlert.isRelativeZero(zoned) && !DueAlert.isRelativeZero(floating))
    }

    // What the plan removes and adds, as "relative 0", "dated HH:MM" or "other".
    private func plan(_ alarms: [EKAlarm], from old: DateComponents?, to new: DateComponents?) -> [String] {
        let plan = DueAlert.plan(alarms, oldDue: old, newDue: new)
        func name(_ alarm: EKAlarm) -> String {
            if DueAlert.isRelativeZero(alarm) { return "relative 0" }
            guard let date = alarm.absoluteDate else { return "other" }
            let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
            return String(format: "dated %02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        }
        return plan.remove.map { "remove \(name($0))" } + (plan.add.map { ["add \(name($0))"] } ?? [])
    }

    @Test func theBridgesAlertFollowsItsDueDateAndNoOtherAlarmIsTouched() {
        let zoned = parts(2031, 3, 14, 9, 30, 0, zone: "Europe/London")
        let otherZoned = parts(2031, 3, 15, 10, 0, 0, zone: "Europe/London")
        let floating = parts(2031, 3, 14, 7, 15, 0)
        let otherFloating = parts(2031, 3, 15, 8, 45, 0)
        let allDay = parts(2031, 4, 1)
        let relative = EKAlarm(relativeOffset: 0)
        let dated = EKAlarm(absoluteDate: DueAlert.instant(floating) ?? Date())
        let owners = [EKAlarm(relativeOffset: -3600), EKAlarm(absoluteDate: DueAlert.instant(otherZoned) ?? Date())]

        #expect(plan(owners + [relative], from: zoned, to: nil) == ["remove relative 0"])
        #expect(plan(owners + [relative], from: zoned, to: allDay) == ["remove relative 0"])
        #expect(plan(owners + [relative], from: zoned, to: floating) == ["remove relative 0", "add dated 07:15"])
        #expect(plan(owners + [relative], from: zoned, to: otherZoned).isEmpty)
        #expect(plan(owners + [dated], from: floating, to: nil) == ["remove dated 07:15"])
        #expect(plan(owners + [dated], from: floating, to: otherFloating) == ["remove dated 07:15", "add dated 08:45"])
        #expect(plan(owners + [dated], from: floating, to: zoned) == ["remove dated 07:15", "add relative 0"])
        #expect(plan(owners, from: nil, to: zoned) == ["add relative 0"])
        #expect(plan(owners, from: allDay, to: floating) == ["add dated 07:15"])
        #expect(plan(owners, from: zoned, to: nil).isEmpty)
        #expect(plan([], from: nil, to: allDay).isEmpty)
    }
}
