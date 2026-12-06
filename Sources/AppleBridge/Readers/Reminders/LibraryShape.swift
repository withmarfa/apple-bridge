// What the library reader needs of one store beyond its lists. Every column of a table that several
// entities share is named from the store's own model, then confirmed against the table and its rows.
struct LibraryShape {
    typealias Failure = RemindersShape.Failure

    static let requiredReminderColumns = [
        "Z_PK", "ZIDENTIFIER", "ZCKIDENTIFIER", "ZMARKEDFORDELETION", "ZTITLE", "ZNOTES", "ZCOMPLETED",
        "ZCOMPLETIONDATE",
        "ZDUEDATE", "ZSTARTDATE", "ZALLDAY", "ZTIMEZONE", "ZPRIORITY", "ZFLAGGED", "ZICSURL", "ZLIST", "ZACCOUNT",
        "ZPARENTREMINDER", "Z_FOK_LIST", "ZCREATIONDATE", "ZLASTMODIFIEDDATE",
    ]
    static let optionalReminderColumns = ["ZISURGENTSTATEENABLEDFORCURRENTUSER", "ZDUEDATEDELTAALERTSDATA"]
    static let optionalListColumns = ["ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA", "ZSECTIONIDSORDERINGASDATA"]
    static let requiredSectionColumns = ["Z_PK", "Z_ENT", "ZIDENTIFIER", "ZCKIDENTIFIER", "ZMARKEDFORDELETION"]
    static let repeatProperties = [
        "frequency", "interval", "firstDayOfTheWeek", "occurrenceCount", "endDate", "daysOfTheWeek", "daysOfTheMonth",
        "daysOfTheYear", "weeksOfTheYear", "monthsOfTheYear", "setPositions",
    ]
    static let triggerKinds: [(String, ReminderAlarm.Kind)] = [
        ("REMCDAlarmDateTrigger", .date), ("REMCDAlarmTimeIntervalTrigger", .interval),
        ("REMCDAlarmLocationTrigger", .location), ("REMCDAlarmVehicleTrigger", .vehicle),
    ]
    static let attachmentKinds: [(String, ReminderAttachment.Kind)] = [
        ("REMCDImageAttachment", .image), ("REMCDAudioAttachment", .audio), ("REMCDFileAttachment", .file),
        ("REMCDURLAttachment", .url),
    ]

    struct Section {
        let entity: Int64
        let list: String
        let order: String?
        let name: String
    }

    struct Alarm {
        let entity: Int64
        let reminder: String
        let order: String?
        let trigger: String
        let original: String
    }

    struct Trigger {
        let kinds: [Int64: ReminderAlarm.Kind]
        let dateComponents: String
        let interval: String
        let title: String
        let address: String
        let latitude: String
        let longitude: String
        let radius: String
        let proximity: String
        let event: String
    }

    struct Hashtag {
        let entity: Int64
        let reminder: String
        let name: String
        let label: String
    }

    struct Attachment {
        let kinds: [Int64: ReminderAttachment.Kind]
        let reminder: String
        let order: String?
        let type: String
        let name: String
        let size: String
        let url: String
    }

    struct Repeat {
        let entity: Int64
        let reminder: String
        let order: String?
        // In the order of `repeatProperties`.
        let columns: [String]
    }

    let reminderEntity: Int64
    let reminderColumns: Set<String>
    let listColumns: Set<String>
    let section: Section
    let alarm: Alarm
    let trigger: Trigger
    let hashtag: Hashtag
    let attachment: Attachment
    let `repeat`: Repeat
    // Whether the history tables have the columns the reader asks of them.
    let history: Bool

    static func resolve(_ database: ReadOnlyDatabase, models: StoreModelCache) throws -> LibraryShape {
        var resolver = try Resolver(database, models: models)
        return try resolver.shape()
    }

    private struct Resolver {
        let database: ReadOnlyDatabase
        let entities: [String: Int64]
        let objects: StoreModel.Table
        let sections: StoreModel.Table
        let objectColumns: Set<String>
        let sectionColumns: Set<String>
        var missing: [String] = []
        // Each object entity whose columns the reader uses, with those columns.
        var used: [String: [String]] = [:]

        init(_ database: ReadOnlyDatabase, models: StoreModelCache) throws {
            self.database = database
            let tables = Set(
                try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap(\.first?.text))
            let needed = ["ZREMCDREMINDER", "ZREMCDBASESECTION", "ZREMCDHASHTAGLABEL", "Z_MODELCACHE"]
            let absent = needed.filter { !tables.contains($0) }
            guard absent.isEmpty else { throw Failure(missing: absent) }

            var entities: [String: Int64] = [:]
            for row in try database.rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") {
                guard let name = row[0].text, let number = row[1].integer else { continue }
                entities[name] = number
            }
            self.entities = entities

            guard let cache = try database.rows("SELECT Z_CONTENT FROM Z_MODELCACHE LIMIT 1").first?[0].blob else {
                throw Failure(missing: ["the model in Z_MODELCACHE"])
            }
            do {
                let model = try models.model(for: cache)
                objects = try model.table(rootedAt: "REMCDObject")
                sections = try model.table(rootedAt: "REMCDBaseSection")
            } catch let failure as StoreModel.Failure {
                throw Failure(missing: [failure.detail])
            }
            objectColumns = try RemindersShape.columns(of: "ZREMCDOBJECT", in: database)
            sectionColumns = try RemindersShape.columns(of: "ZREMCDBASESECTION", in: database)
        }

        mutating func shape() throws -> LibraryShape {
            let reminderColumns = try RemindersShape.columns(of: "ZREMCDREMINDER", in: database)
            missing += requiredReminderColumns.filter { !reminderColumns.contains($0) }.map { "ZREMCDREMINDER.\($0)" }
            missing += requiredSectionColumns.filter { !sectionColumns.contains($0) }.map { "ZREMCDBASESECTION.\($0)" }
            let labelColumns = try RemindersShape.columns(of: "ZREMCDHASHTAGLABEL", in: database)
            missing += ["Z_PK", "ZNAME"].filter { !labelColumns.contains($0) }.map { "ZREMCDHASHTAGLABEL.\($0)" }
            let listColumns = try RemindersShape.columns(of: "ZREMCDBASELIST", in: database)

            let section = Section(
                entity: entity("REMCDListSection"),
                list: column(sections, "REMCDListSection", "list", in: sectionColumns),
                order: sections.orderColumn("REMCDListSection", "list").flatMap {
                    sectionColumns.contains($0) ? $0 : nil
                },
                name: column(sections, "REMCDListSection", "displayName", in: sectionColumns))
            let alarm = Alarm(
                entity: entity("REMCDAlarm"), reminder: object("REMCDAlarm", "reminder"),
                order: order("REMCDAlarm", "reminder"), trigger: object("REMCDAlarm", "trigger"),
                original: object("REMCDAlarm", "originalAlarmUID"))
            let trigger = Trigger(
                kinds: kinds(triggerKinds),
                dateComponents: object("REMCDAlarmDateTrigger", "dateComponentsData"),
                interval: object("REMCDAlarmTimeIntervalTrigger", "timeInterval"),
                title: object("REMCDAlarmLocationTrigger", "title"),
                address: object("REMCDAlarmLocationTrigger", "address"),
                latitude: object("REMCDAlarmLocationTrigger", "latitude"),
                longitude: object("REMCDAlarmLocationTrigger", "longitude"),
                radius: object("REMCDAlarmLocationTrigger", "radius"),
                proximity: object("REMCDAlarmLocationTrigger", "proximity"),
                event: object("REMCDAlarmVehicleTrigger", "event"))
            let hashtag = Hashtag(
                entity: entity("REMCDHashtag"), reminder: object("REMCDHashtag", "reminder"),
                name: object("REMCDHashtag", "name"), label: object("REMCDHashtag", "hashtagLabel"))
            let attachment = Attachment(
                kinds: kinds(attachmentKinds), reminder: object("REMCDAttachment", "reminder"),
                order: order("REMCDAttachment", "reminder"), type: object("REMCDAttachment", "uti"),
                name: object("REMCDFileAttachment", "fileName"), size: object("REMCDFileAttachment", "fileSize"),
                url: object("REMCDURLAttachment", "url"))
            let rule = Repeat(
                entity: entity("REMCDRecurrenceRule"), reminder: object("REMCDRecurrenceRule", "reminder"),
                order: order("REMCDRecurrenceRule", "reminder"),
                columns: repeatProperties.map { object("REMCDRecurrenceRule", $0) })
            let reminderEntity = entity("REMCDReminder")

            guard missing.isEmpty else { throw Failure(missing: missing) }
            try confirmRows()
            return LibraryShape(
                reminderEntity: reminderEntity,
                reminderColumns: reminderColumns,
                listColumns: listColumns,
                section: section, alarm: alarm, trigger: trigger, hashtag: hashtag, attachment: attachment,
                repeat: rule, history: try hasHistory())
        }

        private mutating func entity(_ name: String) -> Int64 {
            guard let number = entities[name] else {
                missing.append("entity \(name)")
                return 0
            }
            return number
        }

        private mutating func kinds<Kind>(_ names: [(String, Kind)]) -> [Int64: Kind] {
            var kinds: [Int64: Kind] = [:]
            for (name, kind) in names { kinds[entity(name)] = kind }
            return kinds
        }

        private mutating func object(_ entity: String, _ property: String) -> String {
            let name = column(objects, entity, property, in: objectColumns)
            used[entity, default: []].append(name)
            return name
        }

        private mutating func order(_ entity: String, _ relationship: String) -> String? {
            guard let name = objects.orderColumn(entity, relationship), objectColumns.contains(name) else { return nil }
            used[entity, default: []].append(name)
            return name
        }

        private mutating func column(
            _ table: StoreModel.Table, _ entity: String, _ property: String, in present: Set<String>
        ) -> String {
            guard let name = table.column(entity, property), present.contains(name),
                name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
            else {
                missing.append("the column of \(entity).\(property)")
                return ""
            }
            return name
        }

        // A row that holds a value in another entity's column of the same name shows the model and the
        // table disagree: `ZREMINDER3` is one entity's reminder and `ZREMINDER4` another's.
        private func confirmRows() throws {
            for (entity, columns) in used.sorted(by: { $0.key < $1.key }) {
                let numbers = objects.family(of: entity).compactMap { entities[$0] }
                let others = Set(columns.flatMap(siblings)).subtracting(columns).sorted()
                guard !numbers.isEmpty, !others.isEmpty else { continue }
                let sql =
                    "SELECT 1 FROM ZREMCDOBJECT WHERE Z_ENT IN (\(numbers.map(String.init).joined(separator: ", "))) "
                    + "AND (\(others.map { "\($0) IS NOT NULL" }.joined(separator: " OR "))) LIMIT 1"
                if !(try database.rows(sql).isEmpty) {
                    throw Failure(missing: ["rows of \(entity) in the columns its model names"])
                }
            }
        }

        // The other columns of `ZREMCDOBJECT` whose names differ from `column` only in the number at the end.
        private func siblings(of column: String) -> [String] {
            let base = column.prefix(while: { !$0.isNumber })
            return objectColumns.filter { candidate in
                candidate != column && candidate.hasPrefix(base)
                    && candidate.dropFirst(base.count).allSatisfy(\.isNumber)
                    && candidate.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            }
        }

        private func hasHistory() throws -> Bool {
            let needed = [
                "ATRANSACTION": ["Z_PK", "ZTIMESTAMP", "ZAUTHORTS"],
                "ACHANGE": ["ZTRANSACTIONID", "ZENTITY", "ZENTITYPK", "ZCHANGETYPE", "ZTOMBSTONE1"],
                "ATRANSACTIONSTRING": ["Z_PK", "ZNAME"],
            ]
            for (table, columns) in needed {
                let present = try RemindersShape.columns(of: table, in: database)
                if !columns.allSatisfy(present.contains) { return false }
            }
            return true
        }
    }
}
