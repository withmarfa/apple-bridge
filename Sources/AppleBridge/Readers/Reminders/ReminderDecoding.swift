import Foundation

// How Reminders' stored values become the values the library serves. Reminders keeps a time as
// seconds since 2001-01-01T00:00:00Z, as an integer or a real.
enum ReminderDecoding {
    typealias Violation = StoreContents.ShapeViolation

    static let secondsFrom1970To2001: Int64 = 978_307_200
    // The years 1 through 9999, which is what the served formats can hold.
    static let servedSeconds = -63_113_904_000.0..<252_423_993_600.0

    static func optionalSeconds(_ value: SQLiteValue, _ what: String) throws -> Double? {
        let seconds: Double
        switch value {
        case .null: return nil
        case .integer(let number): seconds = Double(number)
        case .real(let number): seconds = number
        default: throw Violation(detail: "a \(what) of the wrong type")
        }
        guard servedSeconds.contains(seconds) else { throw Violation(detail: "a \(what) out of range") }
        return seconds
    }

    // ISO 8601 in UTC with milliseconds, rounded down so a served time is never ahead of the stored one.
    static func instant(_ seconds: Double) -> String {
        let milliseconds = Int64((seconds * 1000).rounded(.down))
        let whole = milliseconds.floorDivided(by: 1000)
        let clock = civil(whole)
        return String(
            format: "%@T%@:%02lld.%03lldZ", clock.date, clock.time, clock.second, milliseconds - whole * 1000)
    }

    // The three forms of a due or start date: all-day is the UTC day of the stored value, floating is
    // its UTC wall-clock time, and a zoned value is an instant read on a clock in its zone.
    static func date(seconds: Double, allDay: Bool, timeZone: String?, _ what: String) throws -> ReminderDate {
        let whole = Int64(seconds.rounded(.down))
        if allDay { return ReminderDate(date: civil(whole).date, time: nil, timeZone: nil) }
        guard let timeZone else {
            let clock = civil(whole)
            return ReminderDate(date: clock.date, time: clock.time, timeZone: nil)
        }
        guard let zone = TimeZone(identifier: timeZone) else {
            throw Violation(detail: "a \(what) in a time zone it does not know")
        }
        let offset = zone.secondsFromGMT(for: Date(timeIntervalSinceReferenceDate: seconds))
        let clock = civil(whole + Int64(offset))
        return ReminderDate(date: clock.date, time: clock.time, timeZone: timeZone)
    }

    // The date components of an alarm's date trigger: JSON with keys in any order, with or without a
    // time or a zone. `nil` when they do not name a day of the Gregorian calendar.
    static func triggerDate(_ blob: [UInt8]) -> ReminderDate? {
        guard let object = dictionary(blob), let year = integer(object["year"]), let month = integer(object["month"]),
            let day = integer(object["day"]), (1...9999).contains(year), (1...12).contains(month),
            (1...31).contains(day)
        else { return nil }
        if let era = object["era"], integer(era) != 1 { return nil }
        if let calendar = object["calendar"] {
            guard (calendar as? [String: Any])?["identifier"] as? String == "gregorian" else { return nil }
        }
        var minutes: Int64?
        if let hour = object["hour"] {
            let minute = object["minute"].map(integer) ?? 0
            guard let hour = integer(hour), let minute, (0...9_999).contains(hour), (0...9_999).contains(minute)
            else { return nil }
            minutes = hour * 60 + minute
        }
        var zone: String?
        if let timeZone = object["timeZone"] {
            guard let identifier = (timeZone as? [String: Any])?["identifier"] as? String else { return nil }
            zone = identifier
        }
        // Foundation's calendar rolls a day, an hour or a minute past its range into the next unit.
        let seconds =
            (daysFromCivil(year: year, month: month) + day - 1) * 86_400 + (minutes ?? 0) * 60
            - secondsFrom1970To2001
        guard servedSeconds.contains(Double(seconds)) else { return nil }
        let clock = civil(seconds)
        return ReminderDate(date: clock.date, time: minutes == nil ? nil : clock.time, timeZone: zone)
    }

    struct Membership {
        let member: String
        let group: String?
        let modified: Double
    }

    // A list's record of which section each reminder is in. An entry without a member is passed over,
    // and one without a group puts its reminder in no section.
    static func memberships(_ blob: [UInt8]) throws -> [Membership] {
        guard let object = dictionary(blob) else { throw Violation(detail: "section memberships that are not JSON") }
        guard let entries = object["memberships"] else { return [] }
        guard let entries = entries as? [Any] else { throw Violation(detail: "section memberships of the wrong type") }
        return entries.compactMap { entry in
            guard let entry = entry as? [String: Any], let member = entry["memberID"] as? String else { return nil }
            return Membership(
                member: member.uppercased(), group: (entry["groupID"] as? String)?.uppercased(),
                modified: (entry["modifiedOn"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    // The order a list keeps for its sections, or `nil` when the JSON names none.
    static func sectionOrder(_ blob: [UInt8]) throws -> [String]? {
        guard let object = dictionary(blob) else { throw Violation(detail: "a section order that is not JSON") }
        return (object["orderedIdentifiers"] as? [Any])?.compactMap { ($0 as? String)?.uppercased() }
    }

    static func earlyReminders(_ blob: [UInt8]) -> [EarlyReminder]? {
        guard let alerts = dictionary(blob)?["dueDateDeltaAlerts"] as? [Any] else { return nil }
        var result: [EarlyReminder] = []
        for alert in alerts {
            guard let alert = alert as? [String: Any], let count = integer(alert["dueDateDeltaCount"]),
                let unit = integer(alert["dueDateDeltaUnit"])
            else { return nil }
            result.append(EarlyReminder(count: count, unit: unit))
        }
        return result
    }

    // A part of a repeat rule kept as a JSON array of whole numbers. `.some(nil)` is a part with no value.
    static func numbers(_ value: SQLiteValue) -> [Int64]?? {
        switch array(value) {
        case .none: return .none
        case .some(.none): return .some(nil)
        case .some(.some(let items)):
            var result: [Int64] = []
            for item in items {
                guard let number = integer(item) else { return .none }
                result.append(number)
            }
            return .some(result)
        }
    }

    static func weekdays(_ value: SQLiteValue) -> [ReminderRepeat.Weekday]?? {
        switch array(value) {
        case .none: return .none
        case .some(.none): return .some(nil)
        case .some(.some(let items)):
            var result: [ReminderRepeat.Weekday] = []
            for item in items {
                if let day = integer(item) {
                    result.append(ReminderRepeat.Weekday(day: day, week: 0))
                } else if let item = item as? [String: Any], let day = integer(item["dayOfTheWeek"]) {
                    guard let week = item["weekNumber"].map(integer) ?? 0 else { return .none }
                    result.append(ReminderRepeat.Weekday(day: day, week: week))
                } else {
                    return .none
                }
            }
            return .some(result)
        }
    }

    // `.none` when the value is not a JSON array; `.some(nil)` when the store holds no value.
    private static func array(_ value: SQLiteValue) -> [Any]?? {
        switch value {
        case .null: return .some(nil)
        case .blob(let bytes):
            guard let items = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [Any] else { return .none }
            return .some(items)
        default: return .none
        }
    }

    private static func dictionary(_ blob: [UInt8]) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(blob))) as? [String: Any]
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < 9e15 else { return nil }
        return number.int64Value
    }

    private struct Clock {
        let date: String
        // `HH:MM`.
        let time: String
        let second: Int64
    }

    // Days from 1970-01-01 to the first day of `month` in the proleptic Gregorian calendar.
    private static func daysFromCivil(year: Int64, month: Int64) -> Int64 {
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = shiftedYear.floorDivided(by: 400)
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    // The proleptic Gregorian date and time of a count of seconds since 2001, read as UTC.
    private static func civil(_ secondsSince2001: Int64) -> Clock {
        let seconds = secondsSince2001 + secondsFrom1970To2001
        let days = seconds.floorDivided(by: 86_400)
        let inDay = seconds - days * 86_400
        let shifted = days + 719_468
        let era = shifted.floorDivided(by: 146_097)
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return Clock(
            date: String(format: "%04lld-%02lld-%02lld", year, month, day),
            time: String(format: "%02lld:%02lld", inDay / 3_600, inDay % 3_600 / 60), second: inDay % 60)
    }
}

extension Int64 {
    fileprivate func floorDivided(by divisor: Int64) -> Int64 {
        let quotient = self / divisor
        return self % divisor < 0 ? quotient - 1 : quotient
    }
}
