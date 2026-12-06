import CryptoKit
import Foundation
import Synchronization

// What a library read takes from each store. A write reads one reminder or one list, never the whole library.
enum LibraryScope: Equatable {
    case everything
    // The reminder and its parent, with their list.
    case reminder([UInt8])
    // The list, with no reminder.
    case list([UInt8])
}

// One store's part of the library, read inside one read transaction.
struct StoreLibrary {
    typealias Violation = StoreContents.ShapeViolation

    let file: String
    let accounts: [StoreContents.Account]
    let lists: [LibraryList]
    let reminders: [LibraryReminder]
    let digest: String
    // What the store remembers of the reminder looked for, when it holds it but not live.
    let found: ReminderLookup?

    static let bookkeepingAuthors = [
        "lastBannerPresentationDate", "RDDisplayDateUpdater", "com.apple.remindd.alarmEngine", "RDHashtagLabelUpdater",
    ]

    static func read(
        _ database: ReadOnlyDatabase, shape: LibraryShape, contents: StoreContents, floor: ChangedAtFloor,
        scope: LibraryScope
    ) throws -> StoreLibrary {
        let reader = Reader(database: database, shape: shape)
        let listKeys = Dictionary(
            contents.entries.map { ($0.primaryKey, $0.list) }, uniquingKeysWith: { first, _ in first })
        let accountIDs = Dictionary(
            contents.accounts.map { ($0.primaryKey, $0.public.id) }, uniquingKeysWith: { first, _ in first })

        let rows: [Row]
        let scopedLists: Set<Int64>?
        switch scope {
        case .everything:
            rows = try reader.reminders(nil).filter { row in row.list.map { listKeys[$0] != nil } ?? false }
            scopedLists = nil
        case .reminder(let identifier):
            rows = try reader.reminders(.reminderAndParent(identifier)).filter { row in
                row.list.map { listKeys[$0] != nil } ?? false
            }
            scopedLists = Set(rows.compactMap(\.list))
        case .list(let identifier):
            rows = []
            let id = StoreContents.uuid(.blob(identifier))
            scopedLists = Set(contents.entries.filter { $0.list.id == id }.map(\.primaryKey))
        }
        let rowKeys = scopedLists == nil ? nil : rows.map(\.primaryKey)
        let entries = contents.entries.filter { scopedLists?.contains($0.primaryKey) ?? true }

        let sections = try reader.sections(in: scopedLists)
        let blobs = try reader.listBlobs(in: scopedLists)
        var lists: [LibraryList] = []
        var sectionKeys: [Int64: [String: String]] = [:]
        for entry in entries {
            var ordered = sections[entry.primaryKey] ?? []
            if let order = try blobs[entry.primaryKey]?.order.map(ReminderDecoding.sectionOrder) ?? nil {
                let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                ordered = ordered.enumerated().sorted { left, right in
                    let leftRank = left.element.keys.compactMap { rank[$0] }.min()
                    let rightRank = right.element.keys.compactMap { rank[$0] }.min()
                    switch (leftRank, rightRank) {
                    case (let left?, let right?): return left < right
                    case (.some, .none): return true
                    case (.none, .some): return false
                    case (.none, .none): return left.offset < right.offset
                    }
                }.map(\.element)
            }
            for section in ordered {
                for key in section.keys { sectionKeys[entry.primaryKey, default: [:]][key] = section.public.id }
            }
            lists.append(LibraryList(list: entry.list, sections: ordered.map(\.public)))
        }

        let served = Dictionary(rows.map { ($0.primaryKey, $0.id) }, uniquingKeysWith: { first, _ in first })
        var positions: [Int64: Int] = [:]
        if scopedLists == nil {
            for (_, members) in Dictionary(grouping: rows, by: { $0.list ?? 0 }) {
                let inOrder = members.sorted {
                    ($0.order ?? .max, $0.primaryKey) < ($1.order ?? .max, $1.primaryKey)
                }
                for (position, row) in inOrder.enumerated() { positions[row.primaryKey] = position }
            }
        } else {
            for row in rows { positions[row.primaryKey] = try reader.position(of: row) }
        }
        var memberships: [Int64: [String: ReminderDecoding.Membership]] = [:]
        for (list, blob) in blobs {
            guard listKeys[list] != nil, let blob = blob.memberships else { continue }
            var newest: [String: ReminderDecoding.Membership] = [:]
            for entry in try ReminderDecoding.memberships(blob) {
                if let known = newest[entry.member], known.modified >= entry.modified { continue }
                newest[entry.member] = entry
            }
            memberships[list] = newest
        }

        let tags = try reader.tags(of: rowKeys)
        let alarms = try reader.alarms(of: rowKeys)
        let triggers = try reader.triggers(
            rowKeys == nil ? nil : alarms.values.flatMap { $0 }.compactMap(\.trigger.integer))
        let attachments = try reader.attachments(of: rowKeys)
        let rules = try reader.rules(of: rowKeys)
        let history = try reader.changeTimes(of: rowKeys)

        var reminders: [LibraryReminder] = []
        var fingerprints: [String: String] = [:]
        for row in rows {
            guard let listKey = row.list, let list = listKeys[listKey] else { continue }
            var unreadable: Set<LibraryReminder.Part> = []

            let membership = memberships[listKey].flatMap { entries in
                row.ckIdentifier.flatMap { entries[$0.uppercased()] } ?? entries[row.id]
            }
            let section = membership?.group.flatMap { sectionKeys[listKey]?[$0] }

            var names: Set<String> = []
            for tag in tags[row.primaryKey] ?? [] {
                guard let name = try StoreContents.optionalText(tag.name, "tag name") ?? tag.label else {
                    throw Violation(detail: "a tag without a name")
                }
                names.insert(name)
            }

            var details: [ReminderAttachment] = []
            var linked: String?
            for attachment in attachments[row.primaryKey] ?? [] {
                let decoded = try reader.attachment(attachment)
                if decoded.kind == .unreadable { unreadable.insert(.attachments) }
                if decoded.kind == .url, linked == nil { linked = decoded.url }
                details.append(decoded)
            }

            let reminderAlarms = (alarms[row.primaryKey] ?? []).map { reader.alarm($0, triggers: triggers) }
            if reminderAlarms.contains(where: { $0.type == .unreadable }) { unreadable.insert(.alarms) }

            var `repeat`: ReminderRepeat?
            if let reminderRules = rules[row.primaryKey], !reminderRules.isEmpty {
                let decoded = reminderRules.map(Reader.rule)
                `repeat` = ReminderRepeat(decoded: decoded.allSatisfy(\.complete), rules: decoded.map(\.rule))
                if `repeat`?.decoded == false { unreadable.insert(.repeat) }
                fingerprints[row.id] = reminderRules.map { "\($0)" }.joined(separator: "\n")
            }

            var early: [EarlyReminder] = []
            switch row.early {
            case .null: break
            case .blob(let blob):
                if let decoded = ReminderDecoding.earlyReminders(blob) {
                    early = decoded
                } else {
                    unreadable.insert(.earlyReminders)
                }
            default: unreadable.insert(.earlyReminders)
            }

            let changed = [row.modified, history?[row.primaryKey]].compactMap { $0 }.max() ?? row.creation
            reminders.append(
                LibraryReminder(
                    id: row.id,
                    list: list.id,
                    account: row.account.flatMap { accountIDs[$0] } ?? list.account,
                    title: row.title,
                    notes: row.notes,
                    completed: row.completed,
                    completionDate: row.completion.map(ReminderDecoding.instant),
                    due: row.due,
                    start: row.start,
                    priority: row.priority,
                    flagged: row.flagged,
                    url: linked ?? row.url,
                    urlSource: linked != nil ? .attachment : row.url != nil ? .field : nil,
                    tags: names.sorted(),
                    parent: row.parent.flatMap { served[$0] },
                    section: section,
                    position: positions[row.primaryKey] ?? 0,
                    repeat: `repeat`,
                    alarms: reminderAlarms,
                    urgent: row.urgent,
                    earlyReminders: early,
                    attachments: details,
                    creationDate: row.creation.map(ReminderDecoding.instant),
                    changedAt: changed.map { ReminderDecoding.instant(floor.raise(row.id, to: $0)) },
                    unreadable: unreadable.sorted { $0.rawValue < $1.rawValue }))
        }

        var found: ReminderLookup?
        if case .reminder(let identifier) = scope, !served.values.contains(StoreContents.uuid(.blob(identifier)) ?? "")
        {
            found = try reader.notLive(identifier)
        }
        let digest =
            scopedLists == nil
            ? digest(accounts: contents.accounts, lists: lists, reminders: reminders, fingerprints: fingerprints) : ""
        return StoreLibrary(
            file: contents.file, accounts: contents.accounts, lists: lists, reminders: reminders, digest: digest,
            found: found)
    }

    // Everything of this store a plugin carries: every account and list field served, and of each
    // reminder its identifier, `etag`, account and repeat rule. Sorted, so row order never moves it.
    private static func digest(
        accounts: [StoreContents.Account], lists: [LibraryList], reminders: [LibraryReminder],
        fingerprints: [String: String]
    ) -> String {
        var hash = SHA256()
        for account in accounts.map(\.public).sorted(by: { $0.id < $1.id }) {
            hash.update(data: Answer.encode(account))
            hash.update(data: Data("\n".utf8))
        }
        for list in lists.sorted(by: { $0.list.id < $1.list.id }) {
            hash.update(data: Answer.encode(list))
            hash.update(data: Data("\n".utf8))
        }
        for reminder in reminders.sorted(by: { $0.id < $1.id }) {
            let line = [reminder.id, reminder.etag, reminder.account ?? "", fingerprints[reminder.id] ?? ""]
            hash.update(data: Data((line.joined(separator: "\t") + "\n").utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// The highest `changedAt` served for each reminder since the bridge started, so a store whose history
// stops being usable never makes a served time fall.
final class ChangedAtFloor: Sendable {
    private let served = Mutex<[String: Double]>([:])

    func raise(_ id: String, to seconds: Double) -> Double {
        served.withLock { served in
            let highest = max(seconds, served[id] ?? seconds)
            served[id] = highest
            return highest
        }
    }

    func forget(allBut ids: Set<String>) {
        served.withLock { served in served = served.filter { ids.contains($0.key) } }
    }
}

extension StoreLibrary {
    fileprivate enum RowFilter {
        case reminderAndParent([UInt8])
    }

    fileprivate struct Section {
        let `public`: ReminderSection
        // The names a membership or a section order may call it by, in capitals.
        let keys: [String]
    }

    fileprivate struct ListBlobs {
        let memberships: [UInt8]?
        let order: [UInt8]?
    }

    fileprivate struct Row {
        let primaryKey: Int64
        let id: String
        let ckIdentifier: String?
        let title: String?
        let notes: String?
        let completed: Bool
        let completion: Double?
        let due: ReminderDate?
        let start: ReminderDate?
        let priority: Int64
        let flagged: Bool
        let url: String?
        let list: Int64?
        let account: Int64?
        let parent: Int64?
        let order: Int64?
        let creation: Double?
        let modified: Double?
        let urgent: Bool?
        let early: SQLiteValue
    }

    fileprivate struct Tag {
        let name: SQLiteValue
        let label: String?
    }

    fileprivate struct AlarmRow {
        let trigger: SQLiteValue
        let original: SQLiteValue
    }

    fileprivate struct TriggerRow {
        let entity: Int64
        let live: Bool
        // Date components, interval, title, address, latitude, longitude, radius, proximity, event.
        let values: [SQLiteValue]
    }

    fileprivate struct AttachmentRow {
        let entity: Int64
        // Type, name, size, URL.
        let values: [SQLiteValue]
    }

    fileprivate struct Reader {
        let database: ReadOnlyDatabase
        let shape: LibraryShape

        func sections(in lists: Set<Int64>?) throws -> [Int64: [Section]] {
            let section = shape.section
            let sql =
                "SELECT ZIDENTIFIER, ZCKIDENTIFIER, ZMARKEDFORDELETION, \(section.name), \(section.list) "
                + "FROM ZREMCDBASESECTION WHERE Z_ENT = ? AND \(section.list) IS NOT NULL"
                + Self.among(section.list, lists) + " ORDER BY \(section.order ?? "Z_PK"), Z_PK"
            var sections: [Int64: [Section]] = [:]
            for row in try database.rows(sql, [section.entity]) {
                if try StoreContents.flag(row[2], "section deletion flag") { continue }
                guard let id = StoreContents.uuid(row[0]) else {
                    throw Violation(detail: "a section identifier of the wrong type")
                }
                guard let list = row[4].integer else { throw Violation(detail: "a section list of the wrong type") }
                let ckIdentifier = try StoreContents.optionalText(row[1], "section CloudKit identifier")
                sections[list, default: []].append(
                    Section(
                        public: ReminderSection(id: id, name: try StoreContents.optionalText(row[3], "section name")),
                        keys: [id] + (ckIdentifier.map { [$0.uppercased()] } ?? [])))
            }
            return sections
        }

        func listBlobs(in lists: Set<Int64>?) throws -> [Int64: ListBlobs] {
            let memberships = "ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA"
            let order = "ZSECTIONIDSORDERINGASDATA"
            let sql =
                "SELECT Z_PK, \(shape.listColumns.contains(memberships) ? memberships : "NULL"), "
                + "\(shape.listColumns.contains(order) ? order : "NULL") FROM ZREMCDBASELIST WHERE 1"
                + Self.among("Z_PK", lists)
            var blobs: [Int64: ListBlobs] = [:]
            for row in try database.rows(sql) {
                guard let list = row[0].integer else { continue }
                blobs[list] = ListBlobs(
                    memberships: try blob(row[1], "section memberships"), order: try blob(row[2], "section order"))
            }
            return blobs
        }

        func reminders(_ filter: RowFilter?) throws -> [Row] {
            let urgent = "ZISURGENTSTATEENABLEDFORCURRENTUSER"
            let early = "ZDUEDATEDELTAALERTSDATA"
            var condition = ""
            var arguments: [SQLiteValue] = []
            switch filter {
            case nil: break
            case .reminderAndParent(let identifier):
                condition =
                    " WHERE ZIDENTIFIER = ? OR Z_PK = (SELECT ZPARENTREMINDER FROM ZREMCDREMINDER WHERE ZIDENTIFIER = ?)"
                arguments = [.blob(identifier), .blob(identifier)]
            }
            let sql = """
                SELECT Z_PK, ZMARKEDFORDELETION, ZIDENTIFIER, ZCKIDENTIFIER, ZTITLE, ZNOTES, ZCOMPLETED, ZCOMPLETIONDATE,
                ZDUEDATE, ZSTARTDATE, ZALLDAY, ZTIMEZONE, ZPRIORITY, ZFLAGGED, ZICSURL, ZLIST, ZACCOUNT, ZPARENTREMINDER,
                Z_FOK_LIST, ZCREATIONDATE, ZLASTMODIFIEDDATE, \(shape.reminderColumns.contains(urgent) ? urgent : "NULL"),
                \(shape.reminderColumns.contains(early) ? early : "NULL") FROM ZREMCDREMINDER\(condition) ORDER BY Z_PK
                """
            var rows: [Row] = []
            for row in try database.rows(sql, arguments) {
                guard let primaryKey = row[0].integer else { throw Violation(detail: "a reminder without a key") }
                if try StoreContents.flag(row[1], "reminder deletion flag") { continue }
                guard let id = StoreContents.uuid(row[2]) else {
                    throw Violation(detail: "a reminder identifier of the wrong type")
                }
                let allDay = try StoreContents.flag(row[10], "all-day flag")
                let timeZone = try StoreContents.optionalText(row[11], "time zone")
                rows.append(
                    Row(
                        primaryKey: primaryKey,
                        id: id,
                        ckIdentifier: try StoreContents.optionalText(row[3], "reminder CloudKit identifier"),
                        title: try StoreContents.optionalText(row[4], "title"),
                        notes: try StoreContents.optionalText(row[5], "notes"),
                        completed: try StoreContents.flag(row[6], "completed flag"),
                        completion: try ReminderDecoding.optionalSeconds(row[7], "completion date"),
                        due: try ReminderDecoding.optionalSeconds(row[8], "due date").map {
                            try ReminderDecoding.date(seconds: $0, allDay: allDay, timeZone: timeZone, "due date")
                        },
                        start: try ReminderDecoding.optionalSeconds(row[9], "start date").map {
                            try ReminderDecoding.date(seconds: $0, allDay: allDay, timeZone: timeZone, "start date")
                        },
                        priority: try StoreContents.optionalInteger(row[12], "priority") ?? 0,
                        flagged: try StoreContents.flag(row[13], "flag"),
                        url: try StoreContents.optionalText(row[14], "URL"),
                        list: try StoreContents.optionalInteger(row[15], "reminder list"),
                        account: try StoreContents.optionalInteger(row[16], "reminder account"),
                        parent: try StoreContents.optionalInteger(row[17], "parent reminder"),
                        order: try StoreContents.optionalInteger(row[18], "reminder order"),
                        creation: try ReminderDecoding.optionalSeconds(row[19], "creation date"),
                        modified: try ReminderDecoding.optionalSeconds(row[20], "last-modified date"),
                        urgent: row[21].integer.map { $0 != 0 },
                        early: row[22]))
            }
            return rows
        }

        // The row's place among the live rows of its list, as a whole read orders them.
        func position(of row: Row) throws -> Int {
            guard let list = row.list else { return 0 }
            let order = "coalesce(Z_FOK_LIST, \(Int64.max))"
            let sql =
                "SELECT count(*) FROM ZREMCDREMINDER WHERE ZLIST = ? AND coalesce(ZMARKEDFORDELETION, 0) = 0 "
                + "AND (\(order) < ? OR (\(order) = ? AND Z_PK < ?))"
            let key = row.order ?? .max
            let count = try database.rows(sql, [list, key, key, row.primaryKey]).first?[0].integer
            return Int(count ?? 0)
        }

        // `AND column IN (…)` for a scoped read, nothing for a whole one.
        static func among(_ column: String, _ keys: (some Collection<Int64>)?) -> String {
            guard let keys else { return "" }
            return " AND \(column) IN (\(keys.map(String.init).joined(separator: ", ")))"
        }

        // The live rows of the entities in `entities` that name a reminder, by that reminder, in order.
        private func children(
            of entities: [Int64], reminder: String, order: String?, columns: [String], reminders: [Int64]?,
            _ what: String
        ) throws -> [Int64: [(entity: Int64, values: [SQLiteValue])]] {
            guard !entities.isEmpty, reminders?.isEmpty != true else { return [:] }
            let sql =
                "SELECT \(reminder), Z_ENT, ZMARKEDFORDELETION\(columns.map { ", \($0)" }.joined()) FROM ZREMCDOBJECT "
                + "WHERE Z_ENT IN (\(entities.map(String.init).joined(separator: ", "))) AND \(reminder) IS NOT NULL"
                + Self.among(reminder, reminders) + " ORDER BY \(order ?? "Z_PK"), Z_PK"
            var children: [Int64: [(entity: Int64, values: [SQLiteValue])]] = [:]
            for row in try database.rows(sql) {
                guard let owner = row[0].integer, let entity = row[1].integer else {
                    throw Violation(detail: "\(what) whose reminder is of the wrong type")
                }
                if try StoreContents.flag(row[2], "deletion flag of \(what)") { continue }
                children[owner, default: []].append((entity, Array(row.dropFirst(3))))
            }
            return children
        }

        func tags(of reminders: [Int64]?) throws -> [Int64: [Tag]] {
            let hashtag = shape.hashtag
            let rows = try children(
                of: [hashtag.entity], reminder: hashtag.reminder, order: nil, columns: [hashtag.name, hashtag.label],
                reminders: reminders, "a tag")
            let named = reminders == nil ? nil : Set(rows.values.flatMap { $0 }.compactMap { $0.values[1].integer })
            var labels: [Int64: String] = [:]
            if named?.isEmpty != true {
                for row in try database.rows(
                    "SELECT Z_PK, ZNAME FROM ZREMCDHASHTAGLABEL WHERE 1" + Self.among("Z_PK", named))
                {
                    guard let key = row[0].integer, let name = row[1].text else { continue }
                    labels[key] = name
                }
            }
            return rows.mapValues { rows in
                rows.map { Tag(name: $0.values[0], label: $0.values[1].integer.flatMap { labels[$0] }) }
            }
        }

        func alarms(of reminders: [Int64]?) throws -> [Int64: [AlarmRow]] {
            let alarm = shape.alarm
            return try children(
                of: [alarm.entity], reminder: alarm.reminder, order: alarm.order,
                columns: [alarm.trigger, alarm.original], reminders: reminders, "an alarm"
            ).mapValues { rows in rows.map { AlarmRow(trigger: $0.values[0], original: $0.values[1]) } }
        }

        func triggers(_ keys: [Int64]?) throws -> [Int64: TriggerRow] {
            let trigger = shape.trigger
            guard !trigger.kinds.isEmpty, keys?.isEmpty != true else { return [:] }
            let columns = [
                trigger.dateComponents, trigger.interval, trigger.title, trigger.address, trigger.latitude,
                trigger.longitude, trigger.radius, trigger.proximity, trigger.event,
            ]
            let sql =
                "SELECT Z_PK, Z_ENT, ZMARKEDFORDELETION, \(columns.joined(separator: ", ")) FROM ZREMCDOBJECT "
                + "WHERE Z_ENT IN (\(trigger.kinds.keys.sorted().map(String.init).joined(separator: ", ")))"
                + Self.among("Z_PK", keys)
            var triggers: [Int64: TriggerRow] = [:]
            for row in try database.rows(sql) {
                guard let key = row[0].integer, let entity = row[1].integer else { continue }
                triggers[key] = TriggerRow(
                    entity: entity, live: row[2] == .null || row[2] == .integer(0), values: Array(row.dropFirst(3)))
            }
            return triggers
        }

        func attachments(of reminders: [Int64]?) throws -> [Int64: [AttachmentRow]] {
            let attachment = shape.attachment
            return try children(
                of: attachment.kinds.keys.sorted(), reminder: attachment.reminder, order: attachment.order,
                columns: [attachment.type, attachment.name, attachment.size, attachment.url], reminders: reminders,
                "an attachment"
            ).mapValues { rows in rows.map { AttachmentRow(entity: $0.entity, values: $0.values) } }
        }

        func rules(of reminders: [Int64]?) throws -> [Int64: [[SQLiteValue]]] {
            let rule = shape.repeat
            return try children(
                of: [rule.entity], reminder: rule.reminder, order: rule.order, columns: rule.columns,
                reminders: reminders, "a repeat rule"
            ).mapValues { rows in rows.map(\.values) }
        }

        func alarm(_ row: AlarmRow, triggers: [Int64: TriggerRow]) -> ReminderAlarm {
            let copy = !row.original.isNull
            let unreadable = ReminderAlarm(type: .unreadable, copy: copy)
            guard let key = row.trigger.integer, let trigger = triggers[key], trigger.live,
                let kind = shape.trigger.kinds[trigger.entity]
            else { return unreadable }
            let values = trigger.values
            switch kind {
            case .date:
                guard let date = values[0].blob.flatMap(ReminderDecoding.triggerDate) else { return unreadable }
                return ReminderAlarm(type: .date, date: date, copy: copy)
            case .interval:
                guard case .some(.some(let interval)) = Self.number(values[1]) else { return unreadable }
                return ReminderAlarm(type: .interval, interval: interval, copy: copy)
            case .location:
                guard case .some(let title) = Self.text(values[2]), case .some(let address) = Self.text(values[3]),
                    case .some(let latitude) = Self.number(values[4]),
                    case .some(let longitude) = Self.number(values[5]),
                    case .some(let radius) = Self.number(values[6]), case .some(let proximity) = Self.whole(values[7])
                else { return unreadable }
                return ReminderAlarm(
                    type: .location,
                    location: ReminderAlarm.Location(
                        title: title, address: address, latitude: latitude, longitude: longitude, radius: radius,
                        proximity: proximity), copy: copy)
            case .vehicle:
                guard case .some(let event) = Self.whole(values[8]) else { return unreadable }
                return ReminderAlarm(type: .vehicle, vehicleEvent: event, copy: copy)
            case .unreadable:
                return unreadable
            }
        }

        // A URL attachment's URL is part of the reminder's `etag`, so one of the wrong type fails the read.
        func attachment(_ row: AttachmentRow) throws -> ReminderAttachment {
            guard let kind = shape.attachment.kinds[row.entity] else { return ReminderAttachment(kind: .unreadable) }
            let url = kind == .url ? try StoreContents.optionalText(row.values[3], "attachment URL") : nil
            guard case .some(let type) = Self.text(row.values[0]), case .some(let name) = Self.text(row.values[1]),
                case .some(let size) = Self.whole(row.values[2])
            else {
                return kind == .url
                    ? ReminderAttachment(kind: .url, url: url) : ReminderAttachment(kind: .unreadable)
            }
            return ReminderAttachment(kind: kind, name: name, size: size, type: type, url: url)
        }

        static func rule(_ values: [SQLiteValue]) -> (rule: ReminderRepeat.Rule, complete: Bool) {
            var complete = true
            func part<Value>(_ decoded: Value??) -> Value? {
                guard let decoded else {
                    complete = false
                    return nil
                }
                return decoded
            }
            let end: Double??
            do {
                end = .some(try ReminderDecoding.optionalSeconds(values[4], "end date"))
            } catch {
                end = .none
            }
            let rule = ReminderRepeat.Rule(
                frequency: part(whole(values[0])),
                interval: part(whole(values[1])),
                firstDayOfTheWeek: part(whole(values[2])),
                occurrenceCount: part(whole(values[3])),
                endDate: part(end).map(ReminderDecoding.instant),
                daysOfTheWeek: part(ReminderDecoding.weekdays(values[5])),
                daysOfTheMonth: part(ReminderDecoding.numbers(values[6])),
                daysOfTheYear: part(ReminderDecoding.numbers(values[7])),
                weeksOfTheYear: part(ReminderDecoding.numbers(values[8])),
                monthsOfTheYear: part(ReminderDecoding.numbers(values[9])),
                setPositions: part(ReminderDecoding.numbers(values[10])))
            return (rule, complete)
        }

        // For each reminder row, the time of its newest history transaction that is not Reminders' own
        // bookkeeping. `nil` when the store's history does not reach back to its first transaction.
        func changeTimes(of reminders: [Int64]?) throws -> [Int64: Double]? {
            guard shape.history,
                try database.rows("SELECT min(Z_PK) FROM ATRANSACTION").first?[0] == .integer(1)
            else { return nil }
            var bookkeeping: [Int64] = []
            for row in try database.rows("SELECT Z_PK, ZNAME FROM ATRANSACTIONSTRING") {
                guard let key = row[0].integer, let name = row[1].text else { continue }
                if StoreLibrary.bookkeepingAuthors.contains(where: name.contains) { bookkeeping.append(key) }
            }
            let known = bookkeeping.map(String.init).joined(separator: ", ")
            let sql =
                "SELECT c.ZENTITYPK, max(t.ZTIMESTAMP) FROM ACHANGE c JOIN ATRANSACTION t ON t.Z_PK = c.ZTRANSACTIONID "
                + "WHERE c.ZENTITY = ? AND c.ZCHANGETYPE IN (0, 1) "
                + "AND (t.ZAUTHORTS IS NULL OR t.ZAUTHORTS NOT IN (\(known)))" + Self.among("c.ZENTITYPK", reminders)
                + " GROUP BY c.ZENTITYPK"
            var times: [Int64: Double] = [:]
            for row in try database.rows(sql, [shape.reminderEntity]) {
                guard let key = row[0].integer, case .some(.some(let time)) = Self.number(row[1]),
                    ReminderDecoding.servedSeconds.contains(time)
                else { continue }
                times[key] = time
            }
            return times
        }

        func notLive(_ identifier: [UInt8]) throws -> ReminderLookup? {
            let rows = try database.rows(
                "SELECT ZMARKEDFORDELETION, ZLIST FROM ZREMCDREMINDER WHERE ZIDENTIFIER = ?", [.blob(identifier)])
            if let row = rows.first {
                guard try StoreContents.flag(row[0], "reminder deletion flag") else { return .unlisted }
                guard let list = row[1].integer else { return .deleted(list: nil) }
                let named = try database.rows("SELECT ZIDENTIFIER FROM ZREMCDBASELIST WHERE Z_PK = ?", [list])
                return .deleted(list: named.first.flatMap { StoreContents.uuid($0[0]) })
            }
            guard shape.history else { return nil }
            let deleted = try database.rows(
                "SELECT 1 FROM ACHANGE WHERE ZCHANGETYPE = 2 AND ZENTITY = ? AND ZTOMBSTONE1 = ? LIMIT 1",
                [.integer(shape.reminderEntity), .blob(identifier)])
            return deleted.isEmpty ? nil : .purged
        }

        private func blob(_ value: SQLiteValue, _ what: String) throws -> [UInt8]? {
            switch value {
            case .null: return nil
            case .blob(let bytes): return bytes
            case .text(let text): return Array(text.utf8)
            default: throw Violation(detail: "\(what) of the wrong type")
            }
        }

        // `.none` for a value of the wrong type, `.some(nil)` for no value.
        private static func text(_ value: SQLiteValue) -> String?? {
            switch value {
            case .null: .some(nil)
            case .text(let text): .some(text)
            default: .none
            }
        }

        private static func whole(_ value: SQLiteValue) -> Int64?? {
            switch value {
            case .null: .some(nil)
            case .integer(let number): .some(number)
            default: .none
            }
        }

        private static func number(_ value: SQLiteValue) -> Double?? {
            switch value {
            case .null: .some(nil)
            case .integer(let number): .some(Double(number))
            case .real(let number): number.isFinite ? .some(number) : .none
            default: .none
            }
        }
    }
}
