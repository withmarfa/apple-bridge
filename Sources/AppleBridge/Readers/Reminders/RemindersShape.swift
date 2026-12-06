// The tables, columns and entities the lists reader needs. Entity numbers move between releases and
// between stores of one Mac, so each read looks them up by name in that store.
struct RemindersShape {
    static let requiredEntities = ["REMCDBaseList", "REMCDList", "REMCDSmartList", "REMCDAccount", "REMCDSharee"]
    static let requiredListColumns = [
        "Z_PK", "Z_ENT", "ZIDENTIFIER", "ZCKIDENTIFIER", "ZEXTERNALIDENTIFIER", "ZNAME", "ZMARKEDFORDELETION",
        "ZACCOUNT", "ZISGROUP", "ZPARENTLIST", "ZPARENTLIST1", "ZSHARINGSTATUS", "ZSHAREDOWNERIDENTIFIER",
        "ZSHAREDOWNERNAME", "ZSHAREDOWNERADDRESS", "ZSMARTLISTTYPE",
    ]
    static let optionalListColumns = ["ZCOLOR", "ZDAISREADONLY", "ZCKSERVERSHAREDATA"]
    static let requiredObjectColumns = [
        "Z_PK", "Z_ENT", "ZIDENTIFIER", "ZNAME", "ZTYPE", "ZINACTIVE", "ZMARKEDFORDELETION", "ZLIST",
    ]

    let listEntity: Int64
    let smartListEntity: Int64
    let accountEntity: Int64
    let shareeEntity: Int64
    let optionalListColumns: Set<String>

    struct Failure: Error {
        let missing: [String]
    }

    static func check(_ database: ReadOnlyDatabase) throws -> RemindersShape {
        let tables = Set(
            try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap(\.first?.text))
        var missing: [String] = []
        for table in ["Z_PRIMARYKEY", "ZREMCDBASELIST", "ZREMCDOBJECT"] where !tables.contains(table) {
            missing.append(table)
        }
        guard missing.isEmpty else { throw Failure(missing: missing) }

        var entities: [String: Int64] = [:]
        for row in try database.rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") {
            guard let name = row[0].text, let number = row[1].integer else { continue }
            entities[name] = number
        }
        missing += requiredEntities.filter { entities[$0] == nil }.map { "entity \($0)" }

        let listColumns = try columns(of: "ZREMCDBASELIST", in: database)
        missing += requiredListColumns.filter { !listColumns.contains($0) }.map { "ZREMCDBASELIST.\($0)" }
        let objectColumns = try columns(of: "ZREMCDOBJECT", in: database)
        missing += requiredObjectColumns.filter { !objectColumns.contains($0) }.map { "ZREMCDOBJECT.\($0)" }

        guard missing.isEmpty, let list = entities["REMCDList"], let smart = entities["REMCDSmartList"],
            let account = entities["REMCDAccount"], let sharee = entities["REMCDSharee"]
        else { throw Failure(missing: missing) }
        return RemindersShape(
            listEntity: list,
            smartListEntity: smart,
            accountEntity: account,
            shareeEntity: sharee,
            optionalListColumns: Set(optionalListColumns.filter(listColumns.contains))
        )
    }

    static let bookkeepingTables: Set<String> = ["Z_PRIMARYKEY", "Z_METADATA", "Z_MODELCACHE"]

    // A store of unknown shape may be passed over only when no table besides Core Data's own holds a row.
    static func holdsNothingToRead(_ database: ReadOnlyDatabase) throws -> Bool {
        let tables = try database.rows(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'"
        ).compactMap(\.first?.text)
        for table in tables where !bookkeepingTables.contains(table) {
            let quoted = "\"" + table.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            if !(try database.rows("SELECT 1 FROM \(quoted) LIMIT 1").isEmpty) { return false }
        }
        return true
    }

    static func columns(of table: String, in database: ReadOnlyDatabase) throws -> Set<String> {
        Set(try database.rows("SELECT name FROM pragma_table_info('\(table)')").compactMap(\.first?.text))
    }
}
