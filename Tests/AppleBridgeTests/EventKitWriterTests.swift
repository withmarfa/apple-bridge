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
}
