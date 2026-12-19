import AppleBridgeControl
import CryptoKit
import Foundation

/// A calendar date with an optional wall-clock time and time zone, as Reminders keeps a due date.
///
/// All-day has no `time`; floating has a `time` and no `timeZone`; a zoned value gives the date and
/// time as a clock in `timeZone` shows them.
public struct ReminderDate: Sendable, Equatable, Codable {
    /// `YYYY-MM-DD`.
    public let date: String
    /// `HH:MM`, on a 24-hour clock.
    public let time: String?
    /// An IANA time zone name.
    public let timeZone: String?

    public init(date: String, time: String?, timeZone: String?) {
        self.date = date
        self.time = time
        self.timeZone = timeZone
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(date, forKey: .date)
        try container.encode(time, forKey: .time)
        try container.encode(timeZone, forKey: .timeZone)
    }
}

/// A section of a list.
public struct ReminderSection: Sendable, Equatable, Codable {
    /// The section's identifier, an uppercase UUID.
    public let id: String
    public let name: String?

    public init(id: String, name: String?) {
        self.id = id
        self.name = name
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
    }
}

/// A list as the library serves it: the fields of ``RemindersList``, its sections in order and an `etag`.
public struct LibraryList: Sendable, Equatable, Codable {
    public let list: RemindersList
    /// A hash of the fields a write could set, which for a list is its name.
    public let etag: String
    public let sections: [ReminderSection]

    public init(list: RemindersList, sections: [ReminderSection]) {
        self.list = list
        self.sections = sections
        self.etag = Canonical.hash(["name": Canonical.orNull(list.name)])
    }

    private enum CodingKeys: String, CodingKey {
        case etag
        case sections
    }

    public init(from decoder: any Decoder) throws {
        list = try RemindersList(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        etag = try container.decode(String.self, forKey: .etag)
        sections = try container.decode([ReminderSection].self, forKey: .sections)
    }

    public func encode(to encoder: any Encoder) throws {
        try list.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(etag, forKey: .etag)
        try container.encode(sections, forKey: .sections)
    }
}

/// An alarm on a reminder.
public struct ReminderAlarm: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case date
        case interval
        case location
        case vehicle
        /// The bridge could not decode the alarm or its trigger.
        case unreadable
    }

    public struct Location: Sendable, Equatable, Codable {
        public let title: String?
        public let address: String?
        public let latitude: Double?
        public let longitude: Double?
        /// In meters.
        public let radius: Double?
        /// Reminders' own number for arriving or leaving.
        public let proximity: Int64?

        public init(
            title: String?, address: String?, latitude: Double?, longitude: Double?, radius: Double?, proximity: Int64?
        ) {
            self.title = title
            self.address = address
            self.latitude = latitude
            self.longitude = longitude
            self.radius = radius
            self.proximity = proximity
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(title, forKey: .title)
            try container.encode(address, forKey: .address)
            try container.encode(latitude, forKey: .latitude)
            try container.encode(longitude, forKey: .longitude)
            try container.encode(radius, forKey: .radius)
            try container.encode(proximity, forKey: .proximity)
        }
    }

    public let type: Kind
    public let date: ReminderDate?
    /// Seconds from the due date, for an alarm relative to it.
    public let interval: Double?
    public let location: Location?
    /// Reminders' own number for the vehicle event.
    public let vehicleEvent: Int64?
    /// Whether the alarm records another alarm it was copied from.
    public let copy: Bool

    public init(
        type: Kind, date: ReminderDate? = nil, interval: Double? = nil, location: Location? = nil,
        vehicleEvent: Int64? = nil, copy: Bool = false
    ) {
        self.type = type
        self.date = date
        self.interval = interval
        self.location = location
        self.vehicleEvent = vehicleEvent
        self.copy = copy
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(date, forKey: .date)
        try container.encode(interval, forKey: .interval)
        try container.encode(location, forKey: .location)
        try container.encode(vehicleEvent, forKey: .vehicleEvent)
        try container.encode(copy, forKey: .copy)
    }
}

/// The details of an attachment on a reminder, never its bytes or where its file is.
public struct ReminderAttachment: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable {
        case image
        case audio
        case file
        case url
        /// The bridge could not decode the attachment.
        case unreadable
    }

    public let kind: Kind
    public let name: String?
    /// In bytes.
    public let size: Int64?
    /// A uniform type identifier, such as `public.png`.
    public let type: String?
    public let url: String?

    public init(kind: Kind, name: String? = nil, size: Int64? = nil, type: String? = nil, url: String? = nil) {
        self.kind = kind
        self.name = name
        self.size = size
        self.type = type
        self.url = url
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(name, forKey: .name)
        try container.encode(size, forKey: .size)
        try container.encode(type, forKey: .type)
        try container.encode(url, forKey: .url)
    }
}

/// How a reminder repeats.
public struct ReminderRepeat: Sendable, Equatable, Codable {
    public struct Weekday: Sendable, Equatable, Codable {
        /// The day of the week, 1 for Sunday through 7 for Saturday.
        public let day: Int64
        /// Which such day of the month or year, counted from the end when negative; 0 for every one.
        public let week: Int64

        public init(day: Int64, week: Int64) {
            self.day = day
            self.week = week
        }
    }

    public struct Rule: Sendable, Equatable, Codable {
        /// Reminders' own number for the frequency; 0 is daily.
        public let frequency: Int64?
        public let interval: Int64?
        public let firstDayOfTheWeek: Int64?
        /// How many times the reminder repeats, or 0 when a count does not end it.
        public let occurrenceCount: Int64?
        /// The instant the repeat ends, ISO 8601 in UTC.
        public let endDate: String?
        public let daysOfTheWeek: [Weekday]?
        public let daysOfTheMonth: [Int64]?
        public let daysOfTheYear: [Int64]?
        public let weeksOfTheYear: [Int64]?
        public let monthsOfTheYear: [Int64]?
        public let setPositions: [Int64]?

        public init(
            frequency: Int64?, interval: Int64?, firstDayOfTheWeek: Int64?, occurrenceCount: Int64?, endDate: String?,
            daysOfTheWeek: [Weekday]?, daysOfTheMonth: [Int64]?, daysOfTheYear: [Int64]?, weeksOfTheYear: [Int64]?,
            monthsOfTheYear: [Int64]?, setPositions: [Int64]?
        ) {
            self.frequency = frequency
            self.interval = interval
            self.firstDayOfTheWeek = firstDayOfTheWeek
            self.occurrenceCount = occurrenceCount
            self.endDate = endDate
            self.daysOfTheWeek = daysOfTheWeek
            self.daysOfTheMonth = daysOfTheMonth
            self.daysOfTheYear = daysOfTheYear
            self.weeksOfTheYear = weeksOfTheYear
            self.monthsOfTheYear = monthsOfTheYear
            self.setPositions = setPositions
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(frequency, forKey: .frequency)
            try container.encode(interval, forKey: .interval)
            try container.encode(firstDayOfTheWeek, forKey: .firstDayOfTheWeek)
            try container.encode(occurrenceCount, forKey: .occurrenceCount)
            try container.encode(endDate, forKey: .endDate)
            try container.encode(daysOfTheWeek, forKey: .daysOfTheWeek)
            try container.encode(daysOfTheMonth, forKey: .daysOfTheMonth)
            try container.encode(daysOfTheYear, forKey: .daysOfTheYear)
            try container.encode(weeksOfTheYear, forKey: .weeksOfTheYear)
            try container.encode(monthsOfTheYear, forKey: .monthsOfTheYear)
            try container.encode(setPositions, forKey: .setPositions)
        }
    }

    /// Whether the bridge decoded every part of every rule; a part it could not decode is `nil`.
    public let decoded: Bool
    public let rules: [Rule]

    public init(decoded: Bool, rules: [Rule]) {
        self.decoded = decoded
        self.rules = rules
    }
}

/// An Early Reminder: an alert a count of units before the due date.
public struct EarlyReminder: Sendable, Equatable, Codable {
    /// How many units from the due date; negative is before it.
    public let count: Int64
    /// Reminders' own number for the unit.
    public let unit: Int64

    public init(count: Int64, unit: Int64) {
        self.count = count
        self.unit = unit
    }
}

/// A reminder, with every field the library serves.
public struct LibraryReminder: Sendable, Equatable, Codable {
    public enum URLSource: String, Sendable, Codable {
        /// The reminder's own URL field.
        case field
        /// A URL attachment, as a rich link is kept.
        case attachment
    }

    /// The parts of a reminder that can be served as unreadable without failing the answer.
    public enum Part: String, Sendable, Codable {
        case alarms
        case attachments
        case earlyReminders
        case `repeat`
    }

    /// The reminder's one identifier, an uppercase UUID.
    public let id: String
    /// The ``RemindersList/id`` of its list.
    public let list: String
    public let account: String?
    public let title: String?
    public let notes: String?
    public let completed: Bool
    public let completionDate: String?
    public let due: ReminderDate?
    public let start: ReminderDate?
    /// Reminders' own number: 0 for none, 1 the highest and 9 the lowest.
    public let priority: Int64
    public let flagged: Bool
    public let url: String?
    public let urlSource: URLSource?
    public let tags: [String]
    /// The ``id`` of the reminder this one is a subtask of.
    public let parent: String?
    /// The ``ReminderSection/id`` of its section.
    public let section: String?
    /// Its place among the reminders of its list, from 0.
    public let position: Int
    public let `repeat`: ReminderRepeat?
    public let alarms: [ReminderAlarm]
    public let urgent: Bool?
    public let earlyReminders: [EarlyReminder]
    public let attachments: [ReminderAttachment]
    public let creationDate: String?
    /// When the reminder last changed, which never falls between two reads of one store.
    public let changedAt: String?
    /// The parts the bridge could not decode in full.
    public let unreadable: [Part]
    /// A hash of the fields a write could set.
    public let etag: String

    init(
        id: String, list: String, account: String?, title: String?, notes: String?, completed: Bool,
        completionDate: String?, due: ReminderDate?, start: ReminderDate?, priority: Int64, flagged: Bool, url: String?,
        urlSource: URLSource?, tags: [String], parent: String?, section: String?, position: Int,
        repeat: ReminderRepeat?,
        alarms: [ReminderAlarm], urgent: Bool?, earlyReminders: [EarlyReminder], attachments: [ReminderAttachment],
        creationDate: String?, changedAt: String?, unreadable: [Part]
    ) {
        self.id = id
        self.list = list
        self.account = account
        self.title = title
        self.notes = notes
        self.completed = completed
        self.completionDate = completionDate
        self.due = due
        self.start = start
        self.priority = priority
        self.flagged = flagged
        self.url = url
        self.urlSource = urlSource
        self.tags = tags
        self.parent = parent
        self.section = section
        self.position = position
        self.repeat = `repeat`
        self.alarms = alarms
        self.urgent = urgent
        self.earlyReminders = earlyReminders
        self.attachments = attachments
        self.creationDate = creationDate
        self.changedAt = changedAt
        self.unreadable = unreadable
        self.etag = Canonical.hash([
            "completed": completed,
            "completionDate": Canonical.orNull(completionDate),
            "due": Canonical.object(due),
            "flagged": flagged,
            "list": list,
            "notes": Canonical.orNull(notes),
            "parent": Canonical.orNull(parent),
            "priority": priority,
            "section": Canonical.orNull(section),
            "tags": tags.sorted(),
            "title": Canonical.orNull(title),
            "url": Canonical.orNull(url),
            "urlSource": Canonical.orNull(urlSource?.rawValue),
        ])
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(list, forKey: .list)
        try container.encode(account, forKey: .account)
        try container.encode(title, forKey: .title)
        try container.encode(notes, forKey: .notes)
        try container.encode(completed, forKey: .completed)
        try container.encode(completionDate, forKey: .completionDate)
        try container.encode(due, forKey: .due)
        try container.encode(start, forKey: .start)
        try container.encode(priority, forKey: .priority)
        try container.encode(flagged, forKey: .flagged)
        try container.encode(url, forKey: .url)
        try container.encode(urlSource, forKey: .urlSource)
        try container.encode(tags, forKey: .tags)
        try container.encode(parent, forKey: .parent)
        try container.encode(section, forKey: .section)
        try container.encode(position, forKey: .position)
        try container.encode(`repeat`, forKey: .repeat)
        try container.encode(alarms, forKey: .alarms)
        try container.encode(urgent, forKey: .urgent)
        try container.encode(earlyReminders, forKey: .earlyReminders)
        try container.encode(attachments, forKey: .attachments)
        try container.encode(creationDate, forKey: .creationDate)
        try container.encode(changedAt, forKey: .changedAt)
        try container.encode(unreadable, forKey: .unreadable)
        try container.encode(etag, forKey: .etag)
    }
}

/// Every account, list and live reminder Reminders holds on this Mac, read as one answer.
public struct RemindersLibrary: Sendable, Equatable {
    public let accounts: [RemindersAccount]
    public let lists: [LibraryList]
    /// Sorted by ``LibraryReminder/id``.
    public let reminders: [LibraryReminder]
    let stores: [StoreDigest]

    /// A value that changes when anything a plugin carries changes; see `docs/protocol.md`.
    public func revision(timeZone: String) -> String {
        StoreDigest.revision(stores, timeZone: timeZone)
    }
}

/// One page of the library, as `GET /v1/reminders/library` answers it.
public struct LibraryPage: Sendable, Equatable, Codable {
    public let accounts: [RemindersAccount]
    /// The ``RemindersList/id`` of the list new reminders go to, or `nil` without access to Reminders.
    public let defaultList: String?
    public let lists: [LibraryList]
    /// The value of `page` that asks for the following page, or `nil` on the last.
    public let next: String?
    public let reminders: [LibraryReminder]
    public let revision: String
    /// The Mac's IANA time zone, in which a floating date is meant.
    public let timeZone: String

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(accounts, forKey: .accounts)
        try container.encode(defaultList, forKey: .defaultList)
        try container.encode(lists, forKey: .lists)
        try container.encode(next, forKey: .next)
        try container.encode(reminders, forKey: .reminders)
        try container.encode(revision, forKey: .revision)
        try container.encode(timeZone, forKey: .timeZone)
    }
}

/// What `GET /v1/reminders/revision` answers.
public struct LibraryRevision: Sendable, Equatable, Codable {
    public let revision: String
}

// What one store adds to the revision, kept against the store's identity and newest transaction so
// an unchanged store is not read again.
struct StoreDigest: Sendable, Equatable {
    let file: String
    let mark: StoreMark
    let digest: String
    let hasLiveAccount: Bool

    static func revision(_ stores: [StoreDigest], timeZone: String) -> String {
        Canonical.hash(["stores": stores.map(\.digest), "timeZone": timeZone])
    }
}

// A store's identity and its newest history transaction, read inside the transaction that read its rows.
struct StoreMark: Sendable, Equatable {
    let uuid: String?
    let transaction: Int64?

    // Whether a later mark that equals this one proves the store has not changed.
    var provesUnchanged: Bool { uuid != nil && transaction != nil }
}

enum Canonical {
    // Sorted keys, so two reads of unchanged fields hash alike.
    static func hash(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Base64URL.encode(Array(SHA256.hash(data: data)))
    }

    static func orNull(_ value: Any?) -> Any {
        value ?? NSNull()
    }

    static func object(_ date: ReminderDate?) -> Any {
        guard let date else { return NSNull() }
        return ["date": date.date, "time": Canonical.orNull(date.time), "timeZone": Canonical.orNull(date.timeZone)]
    }
}
