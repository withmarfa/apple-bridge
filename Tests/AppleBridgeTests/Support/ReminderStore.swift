import Foundation
import SQLite3

@testable import AppleBridge

// A synthetic Reminders store, built from a schema modelled on the Core Data store macOS 27 writes.
// Every name and value in it is made up.
final class ReminderStore {
    // The columns Core Data numbers because several entities of one table have a property of that name,
    // and the two whose names carry an entity number.
    struct Columns {
        var extraReminder: String?
        var alarmReminder = "ZREMINDER"
        var assignmentReminder = "ZREMINDER1"
        var attachmentReminder = "ZREMINDER2"
        var hashtagReminder = "ZREMINDER3"
        var ruleReminder = "ZREMINDER4"
        var placeholderReminder = "ZREMINDER5"
        var alarmOrder = "Z_FOK_REMINDER"
        var attachmentOrder = "Z_FOK_REMINDER1"
        var ruleOrder = "Z_FOK_REMINDER2"
        var hashtagName = "ZNAME1"
        var hashtagType = "ZTYPE1"
    }

    struct Model {
        var name: String
        var numbers: [String: Int64]
        var history = true
        var urgentColumn = true
        var extraEntity: String?
        var extraListColumns: [String] = []
        var columns = Columns()

        var list: Int64 { numbers["REMCDList", default: 0] }
        var smartList: Int64 { numbers["REMCDSmartList", default: 0] }
        var object: Int64 { numbers["REMCDObject", default: 0] }
        var account: Int64 { numbers["REMCDAccount", default: 0] }
        var sharee: Int64 { numbers["REMCDSharee", default: 0] }
        var reminder: Int64 { numbers["REMCDReminder", default: 0] }
        var triggerEntityColumn: String { "Z\(numbers["REMCDAlarmTrigger", default: 0])_TRIGGER" }
        var accountRemindersColumn: String { "Z\(account)REMINDERS" }

        static let lists = [
            "REMCDAccountListData", "REMCDBaseList", "REMCDList", "REMCDSmartList", "REMCDBaseSection",
            "REMCDListSection", "REMCDSmartListSection", "REMCDTemplateSection",
        ]
        static let objects = [
            "REMCDHashtagLabel", "REMCDMigrationState", "REMCDObject", "REMCDAccount", "REMCDAlarm",
            "REMCDAlarmTrigger", "REMCDAlarmDateTrigger", "REMCDAlarmLocationTrigger",
            "REMCDAlarmTimeIntervalTrigger", "REMCDAlarmVehicleTrigger", "REMCDAssignment", "REMCDAttachment",
            "REMCDFileAttachment", "REMCDAudioAttachment", "REMCDImageAttachment", "REMCDURLAttachment",
            "REMCDAuxiliaryChangeInfo", "REMCDAuxiliaryReminderChangeInfo",
            "REMCDAuxiliaryReminderChangeDeleteInfo", "REMCDAuxiliaryReminderChangeMoveInfo",
            "REMCDCalDAVNotification", "REMCDHashtag", "REMCDManualSortHint_v1", "REMCDRecurrenceRule",
            "REMCDSharedToMeReminderPlaceholder", "REMCDSharee",
        ]

        private static func numbered(objectsFrom first: Int64) -> [String: Int64] {
            var numbers: [String: Int64] = ["REMCDReminder": 39]
            for (index, name) in lists.enumerated() { numbers[name] = Int64(index + 1) }
            for (index, name) in objects.enumerated() { numbers[name] = first + Int64(index) }
            return numbers
        }

        // As in macOS 27.0.1's stores.
        static let current = Model(
            name: "current", numbers: numbered(objectsFrom: 11),
            extraListColumns: ["ZCACHEDGROCERYITEMSCOUNT INTEGER", "ZSHOULDAUTOCATEGORIZEITEMS INTEGER"])

        // As in an older `Data-local.sqlite`: one more entity before `REMCDHashtagLabel` moves the later
        // numbers, the reminder has no urgent column, and the history tables are there with no entity rows.
        static let older: Model = {
            var model = Model(
                name: "older", numbers: numbered(objectsFrom: 12), history: false, urgentColumn: false,
                extraListColumns: ["ZGROCERYLOCALCORRECTIONSASDATA BLOB"])
            model.numbers["REMCDGroceryOperationQueueItem"] = 11
            return model
        }()

        // A model no Mac has: other entity numbers, and one more entity with a `reminder` that sorts
        // before the rest, so each `ZREMINDER` column belongs to another entity than on macOS 27.0.1.
        static let moved: Model = {
            var model = Model(name: "moved", numbers: numbered(objectsFrom: 28), extraEntity: "REMCDAardvark")
            model.numbers.merge(
                [
                    "REMCDBaseSection": 3, "REMCDListSection": 4, "REMCDSmartListSection": 5, "REMCDList": 21,
                    "REMCDSmartList": 22, "REMCDAardvark": 27, "REMCDReminder": 60,
                ], uniquingKeysWith: { _, new in new })
            model.columns = Columns(
                extraReminder: "ZREMINDER", alarmReminder: "ZREMINDER1", assignmentReminder: "ZREMINDER2",
                attachmentReminder: "ZREMINDER3", hashtagReminder: "ZREMINDER4", ruleReminder: "ZREMINDER5",
                placeholderReminder: "ZREMINDER6")
            return model
        }()
    }

    enum Value: Sendable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob([UInt8])

        static func json(_ text: String) -> Value { .blob(Array(text.utf8)) }
    }

    enum Trigger: Sendable {
        case date(String)
        case interval(Double)
        case location(title: String)
        case vehicle(Int64)
        // A trigger row the alarm names that holds `values`, of the entity `entity`.
        case row(entity: String, [String: Value])
        case missing
    }

    // 2026-07-01T12:00:00Z and 2026-07-01T12:00:05.25Z, in seconds since 2001.
    static let created = 804_600_000.0
    static let modified = 804_600_005.25

    let url: URL
    let model: Model
    private var handle: OpaquePointer?

    init(folder: URL, name: String, model: Model = .current, wal: Bool = true) throws {
        url = folder.appending(path: name, directoryHint: .notDirectory)
        self.model = model
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw FixtureError("cannot create \(name)")
        }
        if wal { try execute("PRAGMA journal_mode = WAL") }
        try execute(Self.schema(model))
        try insert("Z_MODELCACHE", ["Z_CONTENT": .blob(try SyntheticModel.modelCache(for: model))])
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func close() {
        sqlite3_close_v2(handle)
        handle = nil
    }

    static func schema(_ model: Model) -> String {
        let columns = model.columns
        let listColumns =
            [
                "Z_PK INTEGER PRIMARY KEY", "Z_ENT INTEGER", "Z_OPT INTEGER", "ZMARKEDFORDELETION INTEGER",
                "ZACCOUNT INTEGER", "ZDADISPLAYORDER INTEGER", "ZDAISREADONLY INTEGER", "ZISGROUP INTEGER",
                "ZSHARINGSTATUS INTEGER", "ZPARENTACCOUNT INTEGER", "ZPARENTLIST INTEGER", "ZPARENTACCOUNT1 INTEGER",
                "ZPARENTLIST1 INTEGER", "ZCKIDENTIFIER VARCHAR", "ZCKZONEOWNERNAME VARCHAR",
                "ZEXTERNALIDENTIFIER VARCHAR",
                "ZNAME VARCHAR", "ZSHAREDOWNERADDRESS VARCHAR", "ZSHAREDOWNERNAME VARCHAR", "ZSMARTLISTTYPE VARCHAR",
                "ZIDENTIFIER BLOB", "ZSHAREDOWNERIDENTIFIER BLOB", "ZCOLOR BLOB", "ZFILTERDATA BLOB",
                "ZCKSERVERSHAREDATA BLOB", "ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA BLOB",
                "ZSECTIONIDSORDERINGASDATA BLOB",
            ] + model.extraListColumns
        let objectColumns =
            [
                "Z_PK INTEGER PRIMARY KEY", "Z_ENT INTEGER", "Z_OPT INTEGER", "ZMARKEDFORDELETION INTEGER",
                "ZACCOUNT INTEGER", "ZINACTIVE INTEGER", "ZTYPE INTEGER", "ZISEXTRANEOUS INTEGER",
                "\(columns.alarmReminder) INTEGER", "ZTRIGGER INTEGER", "\(model.triggerEntityColumn) INTEGER",
                "ZISEXTRANEOUS1 INTEGER", "ZALARM INTEGER", "ZPROXIMITY INTEGER", "ZEVENT INTEGER", "ZSTATUS INTEGER",
                "\(columns.assignmentReminder) INTEGER", "\(columns.attachmentReminder) INTEGER", "ZFILESIZE INTEGER",
                "ZHEIGHT INTEGER", "ZWIDTH INTEGER", "\(columns.hashtagType) INTEGER", "ZHASHTAGLABEL INTEGER",
                "\(columns.hashtagReminder) INTEGER", "ZFIRSTDAYOFTHEWEEK INTEGER", "ZFREQUENCY INTEGER",
                "ZINTERVAL INTEGER", "ZOCCURRENCECOUNT INTEGER", "\(columns.ruleReminder) INTEGER",
                "\(columns.placeholderReminder) INTEGER", "ZSTATUS1 INTEGER", "ZLIST INTEGER",
                "\(columns.alarmOrder) INTEGER", "\(columns.attachmentOrder) INTEGER", "\(columns.ruleOrder) INTEGER",
                "ZACKNOWLEDGEDDATE TIMESTAMP", "ZLATITUDE FLOAT", "ZLONGITUDE FLOAT", "ZRADIUS FLOAT",
                "ZTIMEINTERVAL FLOAT", "ZLENGTH FLOAT", "ZCREATIONDATE TIMESTAMP", "ZENDDATE TIMESTAMP",
                "ZCKIDENTIFIER VARCHAR", "ZNAME VARCHAR", "ZALARMUID VARCHAR", "ZORIGINALALARMUID VARCHAR",
                "ZADDRESS VARCHAR", "ZTITLE VARCHAR", "ZUTI VARCHAR", "ZFILENAME VARCHAR",
                "\(columns.hashtagName) VARCHAR", "ZADDRESS1 VARCHAR", "ZIDENTIFIER BLOB", "ZURL VARCHAR",
                "ZDATECOMPONENTSDATA BLOB", "ZMETADATA BLOB", "ZDAYSOFTHEMONTH BLOB", "ZDAYSOFTHEWEEK BLOB",
                "ZDAYSOFTHEYEAR BLOB", "ZMONTHSOFTHEYEAR BLOB", "ZSETPOSITIONS BLOB", "ZWEEKSOFTHEYEAR BLOB",
            ] + (columns.extraReminder.map { ["\($0) INTEGER"] } ?? [])
        let reminderColumns =
            [
                "Z_PK INTEGER PRIMARY KEY", "Z_ENT INTEGER", "Z_OPT INTEGER", "ZALLDAY INTEGER", "ZCOMPLETED INTEGER",
                "ZFLAGGED INTEGER", "ZICSDISPLAYORDER INTEGER", "ZMARKEDFORDELETION INTEGER", "ZPRIORITY INTEGER",
                "ZACCOUNT INTEGER", "ZLIST INTEGER", "ZPARENTREMINDER INTEGER",
                "ZSHAREDTOMEREMINDERPLACEHOLDER INTEGER", "\(model.accountRemindersColumn) INTEGER",
                "Z_FOK_LIST INTEGER", "ZCOMPLETIONDATE TIMESTAMP", "ZCREATIONDATE TIMESTAMP", "ZDUEDATE TIMESTAMP",
                "ZLASTBANNERPRESENTATIONDATE TIMESTAMP", "ZLASTMODIFIEDDATE TIMESTAMP", "ZSTARTDATE TIMESTAMP",
                "ZCKIDENTIFIER VARCHAR", "ZCKPARENTREMINDERIDENTIFIER VARCHAR",
                "ZDACALENDARITEMUNIQUEIDENTIFIER VARCHAR", "ZNOTES VARCHAR", "ZTIMEZONE VARCHAR", "ZTITLE VARCHAR",
                "ZICSURL VARCHAR", "ZIDENTIFIER BLOB", "ZDUEDATEDELTAALERTSDATA BLOB",
            ] + (model.urgentColumn ? ["ZISURGENTSTATEENABLEDFORCURRENTUSER INTEGER"] : [])
        let supers = SyntheticModel.supers(for: model)
        var entities = model.numbers.map { name, number in
            "(\(number), '\(name)', \(supers[name].flatMap { model.numbers[$0] } ?? 0), 0)"
        }
        if model.history {
            entities += [
                "(16001, 'CHANGE', 0, 0)", "(16002, 'TRANSACTION', 0, 0)", "(16003, 'TRANSACTIONSTRING', 0, 0)",
            ]
        }
        return """
            CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
            CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB);
            CREATE TABLE Z_MODELCACHE (Z_CONTENT BLOB);
            CREATE TABLE ZREMCDBASELIST (\(listColumns.joined(separator: ", ")));
            CREATE TABLE ZREMCDOBJECT (\(objectColumns.joined(separator: ", ")));
            CREATE TABLE ZREMCDREMINDER (\(reminderColumns.joined(separator: ", ")));
            CREATE TABLE ZREMCDBASESECTION (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
                ZMARKEDFORDELETION INTEGER, ZACCOUNT INTEGER, ZLIST INTEGER, ZSMARTLIST INTEGER, Z_FOK_LIST INTEGER,
                ZCREATIONDATE TIMESTAMP, ZCKIDENTIFIER VARCHAR, ZDISPLAYNAME VARCHAR, ZCANONICALNAME VARCHAR,
                ZIDENTIFIER BLOB);
            CREATE TABLE ZREMCDHASHTAGLABEL (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZNAME VARCHAR,
                ZCANONICALNAME VARCHAR);
            CREATE TABLE ATRANSACTION (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZAUTHORTS INTEGER,
                ZBUNDLEIDTS INTEGER, ZCONTEXTNAMETS INTEGER, ZPROCESSIDTS INTEGER, ZTIMESTAMP FLOAT, ZAUTHOR VARCHAR,
                ZBUNDLEID VARCHAR, ZCONTEXTNAME VARCHAR, ZPROCESSID VARCHAR, ZQUERYGEN BLOB);
            CREATE TABLE ACHANGE (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZCHANGETYPE INTEGER,
                ZENTITY INTEGER, ZENTITYPK INTEGER, ZTRANSACTIONID INTEGER, ZCOLUMNS BLOB, ZTOMBSTONE0 BLOB,
                ZTOMBSTONE1 BLOB, ZTOMBSTONE2 BLOB, ZTOMBSTONE3 BLOB, ZTOMBSTONE4 BLOB);
            CREATE TABLE ATRANSACTIONSTRING (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZNAME VARCHAR);
            INSERT INTO Z_PRIMARYKEY VALUES \(entities.joined(separator: ", "));
            INSERT INTO Z_METADATA VALUES (1, '\(UUID().uuidString)', NULL);
            """
    }

    @discardableResult
    func account(
        id: UUID = UUID(), type: Int64? = 2, name: String? = "Synthetic Account", inactive: Bool = false,
        deleted: Bool = false
    ) throws -> Int64 {
        try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.account), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZTYPE": type.map(Value.integer) ?? .null, "ZNAME": name.map(Value.text) ?? .null,
                "ZINACTIVE": .integer(inactive ? 1 : 0), "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func list(
        id: UUID = UUID(), name: String? = "Synthetic List", account: Int64?, group: Bool = false,
        parent: Int64? = nil, deleted: Bool = false, sharingStatus: Int64? = nil, ownerIdentifier: UUID? = nil,
        ownerName: String? = nil, ckIdentifier: String? = nil, color: [UInt8]? = nil, readOnly: Int64? = nil
    ) throws -> Int64 {
        try insert(
            "ZREMCDBASELIST",
            [
                "Z_ENT": .integer(model.list), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZNAME": name.map(Value.text) ?? .null, "ZACCOUNT": account.map(Value.integer) ?? .null,
                "ZPARENTACCOUNT": account.map(Value.integer) ?? .null, "ZISGROUP": .integer(group ? 1 : 0),
                "ZPARENTLIST": parent.map(Value.integer) ?? .null, "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
                "ZSHARINGSTATUS": sharingStatus.map(Value.integer) ?? .null,
                "ZSHAREDOWNERIDENTIFIER": ownerIdentifier.map { .blob(Self.bytes($0)) } ?? .null,
                "ZSHAREDOWNERNAME": ownerName.map(Value.text) ?? .null,
                "ZCKIDENTIFIER": ckIdentifier.map(Value.text) ?? .null, "ZCOLOR": color.map(Value.blob) ?? .null,
                "ZDAISREADONLY": readOnly.map(Value.integer) ?? .null,
            ])
    }

    @discardableResult
    func smartList(
        id: UUID = UUID(), type: String, name: String? = nil, account: Int64?, parent: Int64? = nil,
        deleted: Bool = false
    ) throws -> Int64 {
        try insert(
            "ZREMCDBASELIST",
            [
                "Z_ENT": .integer(model.smartList), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZNAME": name.map(Value.text) ?? .null, "ZACCOUNT": account.map(Value.integer) ?? .null,
                "ZPARENTACCOUNT1": account.map(Value.integer) ?? .null,
                "ZPARENTLIST1": parent.map(Value.integer) ?? .null, "ZSMARTLISTTYPE": .text(type),
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func sharee(list: Int64, deleted: Bool = false) throws -> Int64 {
        try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.sharee), "ZIDENTIFIER": .blob(Self.bytes(UUID())), "ZLIST": .integer(list),
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    // A reminder as Reminders writes one in an iCloud account, with `values` over the defaults.
    @discardableResult
    func reminder(
        id: UUID = UUID(), list: Int64?, title: String? = "Synthetic Reminder", parent: Int64? = nil,
        deleted: Bool = false, _ values: [String: Value] = [:]
    ) throws -> Int64 {
        var row: [String: Value] = [
            "Z_ENT": .integer(model.reminder), "ZIDENTIFIER": .blob(Self.bytes(id)),
            "ZCKIDENTIFIER": .text(id.uuidString), "ZDACALENDARITEMUNIQUEIDENTIFIER": .text(id.uuidString),
            "ZTITLE": title.map(Value.text) ?? .null, "ZLIST": list.map(Value.integer) ?? .null,
            "ZPARENTREMINDER": parent.map(Value.integer) ?? .null, "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            "ZALLDAY": .integer(0), "ZCOMPLETED": .integer(0), "ZFLAGGED": .integer(0), "ZPRIORITY": .integer(0),
            "ZICSDISPLAYORDER": .integer(0), "ZCREATIONDATE": .real(Self.created),
            "ZLASTMODIFIEDDATE": .real(Self.modified),
        ]
        if let list {
            let account = try integers("SELECT ZACCOUNT FROM ZREMCDBASELIST WHERE Z_PK = \(list)").first
            row["ZACCOUNT"] = account.map(Value.integer) ?? .null
            let last = try integers("SELECT max(Z_FOK_LIST) FROM ZREMCDREMINDER WHERE ZLIST = \(list)").first
            row["Z_FOK_LIST"] = .integer((last ?? 0) + 1024)
        }
        row.merge(values, uniquingKeysWith: { _, new in new })
        return try insert("ZREMCDREMINDER", row)
    }

    @discardableResult
    func section(
        id: UUID = UUID(), list: Int64?, name: String? = "Synthetic Section", order: Int64? = nil,
        deleted: Bool = false, ckIdentifier: String?? = .none
    ) throws -> Int64 {
        let entity = model.numbers["REMCDListSection", default: 0]
        let last = try integers("SELECT max(Z_FOK_LIST) FROM ZREMCDBASESECTION").first
        let named: String? = ckIdentifier ?? id.uuidString
        return try insert(
            "ZREMCDBASESECTION",
            [
                "Z_ENT": .integer(entity), "ZIDENTIFIER": .blob(Self.bytes(id)),
                "ZCKIDENTIFIER": named.map(Value.text) ?? .null, "ZDISPLAYNAME": name.map(Value.text) ?? .null,
                "ZLIST": list.map(Value.integer) ?? .null, "Z_FOK_LIST": .integer(order ?? (last ?? 0) + 1024),
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    // The JSON a list keeps of which section each reminder is in. An entry is `[member, group]`.
    func memberships(list: Int64, _ entries: [(member: UUID, group: UUID?)], modified: Double = 800_000_000) throws {
        let items = entries.enumerated().map { index, entry in
            var item = #"{"modifiedOn":\#(modified + Double(index)),"memberID":"\#(entry.member.uuidString)""#
            if let group = entry.group { item += #","groupID":"\#(group.uuidString)""# }
            return item + "}"
        }
        try set(
            "ZREMCDBASELIST", list,
            [
                "ZMEMBERSHIPSOFREMINDERSINSECTIONSASDATA": .json(
                    #"{"memberships":[\#(items.joined(separator: ","))],"minimumSupportedVersion":20230430}"#)
            ])
    }

    func sectionOrder(list: Int64, _ ids: [UUID]) throws {
        let quoted = ids.map { "\"\($0.uuidString)\"" }.joined(separator: ",")
        try set(
            "ZREMCDBASELIST", list,
            [
                "ZSECTIONIDSORDERINGASDATA": .json(
                    #"{"minimumSupportedVersion":20230430,"orderedIdentifiers":[\#(quoted)]}"#)
            ])
    }

    @discardableResult
    func tag(reminder: Int64?, name: String?, label: String? = nil, deleted: Bool = false) throws -> Int64 {
        var labelKey: Int64?
        if let label = label ?? name {
            labelKey =
                try integers("SELECT Z_PK FROM ZREMCDHASHTAGLABEL WHERE ZNAME = '\(label)'").first
                ?? insert("ZREMCDHASHTAGLABEL", ["ZNAME": .text(label), "ZCANONICALNAME": .text(label.lowercased())])
        }
        return try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.numbers["REMCDHashtag", default: 0]), "ZIDENTIFIER": .blob(Self.bytes(UUID())),
                model.columns.hashtagReminder: deleted ? .null : reminder.map(Value.integer) ?? .null,
                model.columns.hashtagName: name.map(Value.text) ?? .null, model.columns.hashtagType: .integer(0),
                "ZHASHTAGLABEL": deleted ? .null : labelKey.map(Value.integer) ?? .null,
                "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
    }

    @discardableResult
    func alarm(
        reminder: Int64?, _ trigger: Trigger, order: Int64? = nil, deleted: Bool = false, original: String? = nil
    ) throws -> Int64 {
        var triggerKey: Int64?
        var triggerEntity: Int64?
        func triggerRow(_ entity: String, _ values: [String: Value]) throws {
            var row = values
            triggerEntity = model.numbers[entity, default: 0]
            row["Z_ENT"] = .integer(triggerEntity ?? 0)
            row["ZIDENTIFIER"] = .blob(Self.bytes(UUID()))
            row["ZMARKEDFORDELETION"] = .integer(0)
            triggerKey = try insert("ZREMCDOBJECT", row)
        }
        switch trigger {
        case .date(let json): try triggerRow("REMCDAlarmDateTrigger", ["ZDATECOMPONENTSDATA": .json(json)])
        case .interval(let seconds): try triggerRow("REMCDAlarmTimeIntervalTrigger", ["ZTIMEINTERVAL": .real(seconds)])
        case .location(let title):
            try triggerRow(
                "REMCDAlarmLocationTrigger",
                [
                    "ZTITLE": .text(title), "ZADDRESS": .text("1 Synthetic Street"), "ZLATITUDE": .real(51.5),
                    "ZLONGITUDE": .real(-0.25), "ZRADIUS": .real(100), "ZPROXIMITY": .integer(1),
                ])
        case .vehicle(let event): try triggerRow("REMCDAlarmVehicleTrigger", ["ZEVENT": .integer(event)])
        case .row(let entity, let values): try triggerRow(entity, values)
        case .missing: triggerKey = 987_654
        }
        let last = try integers("SELECT max(\(model.columns.alarmOrder)) FROM ZREMCDOBJECT").first
        let key = try insert(
            "ZREMCDOBJECT",
            [
                "Z_ENT": .integer(model.numbers["REMCDAlarm", default: 0]), "ZIDENTIFIER": .blob(Self.bytes(UUID())),
                model.columns.alarmReminder: reminder.map(Value.integer) ?? .null,
                model.columns.alarmOrder: .integer(order ?? (last ?? 0) + 1024),
                "ZTRIGGER": triggerKey.map(Value.integer) ?? .null,
                model.triggerEntityColumn: triggerEntity.map(Value.integer) ?? .null,
                "ZORIGINALALARMUID": original.map(Value.text) ?? .null, "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
            ])
        if let triggerKey, triggerEntity != nil { try set("ZREMCDOBJECT", triggerKey, ["ZALARM": .integer(key)]) }
        return key
    }

    @discardableResult
    func attachment(
        reminder: Int64?, entity: String = "REMCDURLAttachment", deleted: Bool = false, _ values: [String: Value]
    ) throws -> Int64 {
        let last = try integers("SELECT max(\(model.columns.attachmentOrder)) FROM ZREMCDOBJECT").first
        var row: [String: Value] = [
            "Z_ENT": .integer(model.numbers[entity, default: 0]), "ZIDENTIFIER": .blob(Self.bytes(UUID())),
            model.columns.attachmentReminder: reminder.map(Value.integer) ?? .null,
            model.columns.attachmentOrder: .integer((last ?? 0) + 1024),
            "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
        ]
        row.merge(values, uniquingKeysWith: { _, new in new })
        return try insert("ZREMCDOBJECT", row)
    }

    // A rule that repeats every day, as Reminders writes one, with `values` over it.
    @discardableResult
    func rule(reminder: Int64?, deleted: Bool = false, _ values: [String: Value] = [:]) throws -> Int64 {
        var row: [String: Value] = [
            "Z_ENT": .integer(model.numbers["REMCDRecurrenceRule", default: 0]),
            "ZIDENTIFIER": .blob(Self.bytes(UUID())),
            model.columns.ruleReminder: reminder.map(Value.integer) ?? .null, model.columns.ruleOrder: .integer(2048),
            "ZFREQUENCY": .integer(0), "ZINTERVAL": .integer(1), "ZFIRSTDAYOFTHEWEEK": .integer(0),
            "ZOCCURRENCECOUNT": .integer(0), "ZDAYSOFTHEWEEK": .json("[]"),
            "ZMARKEDFORDELETION": .integer(deleted ? 1 : 0),
        ]
        row.merge(values, uniquingKeysWith: { _, new in new })
        return try insert("ZREMCDOBJECT", row)
    }

    // One history transaction by `author` at `time`, changing each row in `changes`.
    @discardableResult
    func transaction(
        author: String?, at time: Double, _ changes: [(entity: Int64, key: Int64)], type: Int64 = 1,
        tombstone: [UInt8]? = nil
    ) throws -> Int64 {
        var authorKey: Int64?
        if let author {
            authorKey =
                try integers("SELECT Z_PK FROM ATRANSACTIONSTRING WHERE ZNAME = '\(author)'").first
                ?? insert("ATRANSACTIONSTRING", ["ZNAME": .text(author)])
        }
        let transaction = try insert(
            "ATRANSACTION", ["ZTIMESTAMP": .real(time), "ZAUTHORTS": authorKey.map(Value.integer) ?? .null])
        for change in changes {
            try insert(
                "ACHANGE",
                [
                    "ZTRANSACTIONID": .integer(transaction), "ZENTITY": .integer(change.entity),
                    "ZENTITYPK": .integer(change.key), "ZCHANGETYPE": .integer(type),
                    "ZTOMBSTONE1": tombstone.map(Value.blob) ?? .null,
                ])
        }
        return transaction
    }

    func set(_ table: String, _ key: Int64, _ values: [String: Value]) throws {
        let columns = values.keys.sorted()
        let sql = "UPDATE \(table) SET \(columns.map { "\($0) = ?" }.joined(separator: ", ")) WHERE Z_PK = \(key)"
        try run(sql, columns.map { values[$0] ?? .null })
    }

    @discardableResult
    func insert(_ table: String, _ values: [String: Value]) throws -> Int64 {
        let columns = values.keys.sorted()
        let sql =
            "INSERT INTO \(table) (\(columns.joined(separator: ", "))) VALUES "
            + "(\(columns.map { _ in "?" }.joined(separator: ", ")))"
        try run(sql, columns.map { values[$0] ?? .null })
        return sqlite3_last_insert_rowid(handle)
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw lastError(sql) }
    }

    private func run(_ sql: String, _ values: [Value]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(sql) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, Self.transient)
            case .blob(let bytes): sqlite3_bind_blob(statement, position, bytes, Int32(bytes.count), Self.transient)
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError(sql) }
    }

    private func integers(_ sql: String) throws -> [Int64] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw lastError(sql) }
        defer { sqlite3_finalize(statement) }
        var values: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if sqlite3_column_type(statement, 0) == SQLITE_INTEGER { values.append(sqlite3_column_int64(statement, 0)) }
        }
        return values
    }

    static func bytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    // A keyed archive shaped like the one Reminders keeps in `ZCOLOR`.
    static func color(red: Double, green: Double, blue: Double) throws -> [UInt8] {
        let archive: [String: Any] = [
            "$archiver": "NSKeyedArchiver", "$version": 100_000,
            "$top": ["root": 1],
            "$objects": ["$null", ["red": red, "green": green, "blue": blue, "alpha": 1.0, "daHexString": "#000000"]],
        ]
        return Array(try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0))
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func lastError(_ sql: String) -> FixtureError {
        FixtureError("\(String(cString: sqlite3_errmsg(handle))) in \(sql)")
    }
}

struct FixtureError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

// A folder under the temporary directory, removed when the value is released.
final class TemporaryFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(
            path: "apple-bridge-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        chmod(url.path, 0o700)
        try? FileManager.default.removeItem(at: url)
    }

    func folder(_ name: String) throws -> URL {
        let folder = url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

extension RemindersReader {
    static func fixture(_ folder: URL, busyTimeout: Duration = .milliseconds(200)) -> RemindersReader {
        RemindersReader(
            storesFolder: folder, messages: AvailabilityMessages(programName: "Test Bridge"), busyTimeout: busyTimeout,
            allowed: { true })
    }
}
