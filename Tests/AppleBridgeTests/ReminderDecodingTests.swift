import Foundation
import Testing

@testable import AppleBridge

@Suite struct ReminderDecodingTests {
    // Seconds since 2001 of a UTC date and time.
    static func seconds(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return calendar.date(from: components)?.timeIntervalSinceReferenceDate ?? .nan
    }

    @Test func anInstantIsISO8601InUTCWithMillisecondsRoundedDown() {
        #expect(ReminderDecoding.instant(0) == "2001-01-01T00:00:00.000Z")
        #expect(ReminderDecoding.instant(Self.seconds(2026, 12, 5, 15, 2) + 16.9996) == "2026-12-05T15:02:16.999Z")
        #expect(ReminderDecoding.instant(-0.5) == "2000-12-31T23:59:59.500Z")
        #expect(ReminderDecoding.instant(Self.seconds(2024, 2, 29, 23, 59)) == "2024-02-29T23:59:00.000Z")
        #expect(ReminderDecoding.instant(Self.seconds(1900, 3, 1)) == "1900-03-01T00:00:00.000Z")
    }

    @Test(arguments: [(2026, 7, 1), (2026, 1, 15), (2026, 3, 29), (2026, 10, 25)])
    func anAllDayDateIsTheStoredDayWhateverTheSeason(year: Int, month: Int, day: Int) throws {
        let date = try ReminderDecoding.date(
            seconds: Self.seconds(year, month, day), allDay: true, timeZone: nil, "due date")
        #expect(
            date == ReminderDate(date: String(format: "%04d-%02d-%02d", year, month, day), time: nil, timeZone: nil))
    }

    @Test(arguments: [(2026, 7, 1), (2026, 1, 15), (2026, 3, 29), (2026, 10, 25)])
    func aFloatingDateKeepsItsWallClockTimeWhateverTheSeason(year: Int, month: Int, day: Int) throws {
        let date = try ReminderDecoding.date(
            seconds: Self.seconds(year, month, day, 9, 30), allDay: false, timeZone: nil, "due date")
        #expect(
            date == ReminderDate(date: String(format: "%04d-%02d-%02d", year, month, day), time: "09:30", timeZone: nil)
        )
    }

    @Test func aZonedDateIsTheWallClockTimeInItsZone() throws {
        let summer = try ReminderDecoding.date(
            seconds: Self.seconds(2026, 7, 1, 8, 30), allDay: false, timeZone: "Europe/London", "due date")
        #expect(summer == ReminderDate(date: "2026-07-01", time: "09:30", timeZone: "Europe/London"))
        let winter = try ReminderDecoding.date(
            seconds: Self.seconds(2026, 1, 15, 9, 30), allDay: false, timeZone: "Europe/London", "due date")
        #expect(winter == ReminderDate(date: "2026-01-15", time: "09:30", timeZone: "Europe/London"))
        let west = try ReminderDecoding.date(
            seconds: Self.seconds(2026, 12, 21, 3), allDay: false, timeZone: "America/New_York", "due date")
        #expect(west == ReminderDate(date: "2026-12-20", time: "22:00", timeZone: "America/New_York"))
        let east = try ReminderDecoding.date(
            seconds: Self.seconds(2026, 12, 20, 20), allDay: false, timeZone: "Asia/Tokyo", "due date")
        #expect(east == ReminderDate(date: "2026-12-21", time: "05:00", timeZone: "Asia/Tokyo"))
    }

    @Test func aZoneItDoesNotKnowOrADateOutOfRangeIsAViolation() {
        #expect(throws: StoreContents.ShapeViolation.self) {
            try ReminderDecoding.date(seconds: 0, allDay: false, timeZone: "Synthetic/Nowhere", "due date")
        }
        for value: SQLiteValue in [
            .real(.infinity), .real(.nan), .real(1e300), .integer(.max), .text("soon"), .blob([1]),
        ] {
            #expect(throws: StoreContents.ShapeViolation.self) {
                try ReminderDecoding.optionalSeconds(value, "due date")
            }
        }
    }

    @Test func aDateIsReadFromAnIntegerOrAReal() throws {
        #expect(try ReminderDecoding.optionalSeconds(.integer(804_686_400), "due date") == 804_686_400)
        #expect(try ReminderDecoding.optionalSeconds(.real(804_686_400.5), "due date") == 804_686_400.5)
        #expect(try ReminderDecoding.optionalSeconds(.null, "due date") == nil)
    }

    @Test func triggerDateComponentsAreReadInAnyKeyOrder() {
        func date(_ json: String) -> ReminderDate? { ReminderDecoding.triggerDate(Array(json.utf8)) }
        #expect(
            date(
                #"{"era":1,"year":2026,"month":3,"day":14,"hour":9,"minute":30,"second":0,"#
                    + #""timeZone":{"identifier":"Europe/London"}}"#)
                == ReminderDate(date: "2026-03-14", time: "09:30", timeZone: "Europe/London"))
        #expect(
            date(
                #"{"minute":5,"timeZone":{"identifier":"GMT"},"day":1,"isLeapMonth":false,"hour":0,"month":7,"year":2026}"#
            )
                == ReminderDate(date: "2026-07-01", time: "00:05", timeZone: "GMT"))
        #expect(
            date(#"{"year":2026,"month":7,"day":1,"hour":18,"minute":0,"weekday":4,"nanosecond":0}"#)
                == ReminderDate(date: "2026-07-01", time: "18:00", timeZone: nil))
        #expect(
            date(#"{"calendar":{"identifier":"gregorian","firstWeekday":2},"year":2026,"month":7,"day":1}"#)
                == ReminderDate(date: "2026-07-01", time: nil, timeZone: nil))
    }

    // Foundation's calendar rolls components past their range into the next unit, and Reminders stores
    // such alarms: a copy of an alarm snoozed to the next morning holds hour 33 on macOS 27.0.1.
    @Test func triggerDateComponentsPastTheirRangeRollOver() {
        func date(_ json: String) -> ReminderDate? { ReminderDecoding.triggerDate(Array(json.utf8)) }
        #expect(
            date(
                #"{"era":1,"year":2026,"month":6,"day":1,"hour":33,"minute":0,"timeZone":{"identifier":"Europe/London"}}"#
            )
                == ReminderDate(date: "2026-06-02", time: "09:00", timeZone: "Europe/London"))
        #expect(
            date(#"{"year":2026,"month":2,"day":31,"hour":9,"minute":75}"#)
                == ReminderDate(date: "2026-03-03", time: "10:15", timeZone: nil))
        #expect(
            date(#"{"year":2026,"month":12,"day":31,"hour":48}"#)
                == ReminderDate(date: "2027-01-02", time: "00:00", timeZone: nil))
        #expect(
            date(#"{"year":2024,"month":2,"day":30}"#) == ReminderDate(date: "2024-03-01", time: nil, timeZone: nil))
    }

    @Test(arguments: [
        "not JSON", "[2026, 7, 1]", #"{"month":7,"day":1}"#, #"{"year":2026,"month":13,"day":1}"#,
        #"{"year":"2026","month":7,"day":1}"#, #"{"year":2026,"month":7,"day":1,"hour":-1}"#,
        #"{"year":2026,"month":7,"day":1,"hour":9,"minute":-5}"#, #"{"year":2026,"month":7,"day":0}"#,
        #"{"year":9999,"month":12,"day":31,"hour":24}"#,
        #"{"year":2026,"month":7,"day":1,"timeZone":"Europe/London"}"#,
        #"{"year":2026,"month":7,"day":1,"calendar":{"identifier":"hebrew"}}"#,
        #"{"era":0,"year":2026,"month":7,"day":1}"#, #"{"year":true,"month":7,"day":1}"#,
    ])
    func triggerDateComponentsItCannotReadAreNil(json: String) {
        #expect(ReminderDecoding.triggerDate(Array(json.utf8)) == nil)
    }

    @Test func membershipsTolerateMissingKeysAndAnyKeyOrder() throws {
        let json = """
            {"memberships":[
              {"groupID":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","modifiedOn":5.5,"memberID":"11111111-2222-4333-8444-555555555555"},
              {"memberID":"66666666-7777-4888-8999-000000000000"},
              {"groupID":"AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"},
              "not an entry"
            ],"extra":1}
            """
        let entries = try ReminderDecoding.memberships(Array(json.utf8))
        #expect(entries.count == 2)
        #expect(entries[0].member == "11111111-2222-4333-8444-555555555555")
        #expect(entries[0].group == "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")
        #expect(entries[0].modified == 5.5)
        #expect(entries[1].group == nil)
        #expect(try ReminderDecoding.memberships(Array(#"{"minimumSupportedVersion":1}"#.utf8)).isEmpty)
        #expect(throws: StoreContents.ShapeViolation.self) { try ReminderDecoding.memberships(Array("oops".utf8)) }
    }

    @Test func aRepeatRulesPartsAreJSONArrays() {
        #expect(ReminderDecoding.numbers(.blob(Array("[1,15,-1]".utf8))) == .some([1, 15, -1]))
        #expect(ReminderDecoding.numbers(.null) == .some(nil))
        #expect(ReminderDecoding.numbers(.blob(Array("[1.5]".utf8))) == .none)
        #expect(ReminderDecoding.numbers(.blob([0x62, 0x70, 0x6c])) == .none)
        #expect(ReminderDecoding.numbers(.integer(3)) == .none)
        #expect(
            ReminderDecoding.weekdays(.blob(Array(#"[{"dayOfTheWeek":2,"weekNumber":-1},{"dayOfTheWeek":6},3]"#.utf8)))
                == .some([
                    ReminderRepeat.Weekday(day: 2, week: -1), ReminderRepeat.Weekday(day: 6, week: 0),
                    ReminderRepeat.Weekday(day: 3, week: 0),
                ]))
        #expect(ReminderDecoding.weekdays(.blob(Array(#"[{"day":2}]"#.utf8))) == .none)
    }
}
