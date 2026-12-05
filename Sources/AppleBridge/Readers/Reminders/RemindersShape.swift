// The tables, columns and entities the lists reader needs. Entity numbers move between releases and
// between stores of one Mac, so each read looks them up by name in that store.
struct RemindersShape {
    static let requiredEntities = ["REMCDBaseList", "REMCDList", "REMCDSmartList", "REMCDAccount", "REMCDSharee"]
    static let requiredListColumns = [
        "Z_PK", "Z_ENT", "ZIDENTIFIER", "ZCKIDENTIFIER", "ZEXTERNALIDENTIFIER", "ZNAME", "ZMARKEDFORDELETION",
        "ZACCOUNT", "ZISGROUP", "ZPARENTLIST", "ZPARENTLIST1", "ZSHARINGSTATUS", "ZSHAREDOWNERIDENTIFIER",
        "ZSHAREDOWNERNAME", "ZSHAREDOWNERADDRESS", "ZSMARTLISTTYPE",
    ]
    static let optionalListColumns = ["ZCOLOR", "ZDAISREADONLY"]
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

    // Whether a store whose shape failed holds nothing a reader could miss: no tables at all, or both
    // list tables present with no live row in either. A store missing only some tables is not one.
    static func holdsNothingToRead(_ database: ReadOnlyDatabase) throws -> Bool {
        let tables = Set(
            try database.rows(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\'"
            ).compactMap(\.first?.text))
        if tables.isEmpty { return true }
        let listTables = ["ZREMCDBASELIST", "ZREMCDOBJECT"]
        guard listTables.allSatisfy(tables.contains) else { return false }
        for table in listTables {
            let live = try columns(of: table, in: database).contains("ZMARKEDFORDELETION")
            let sql = "SELECT count(*) FROM \(table)" + (live ? " WHERE coalesce(ZMARKEDFORDELETION, 0) = 0" : "")
            if (try database.rows(sql).first?.first?.integer ?? 1) != 0 { return false }
        }
        return true
    }

    private static func columns(of table: String, in database: ReadOnlyDatabase) throws -> Set<String> {
        Set(try database.rows("SELECT name FROM pragma_table_info('\(table)')").compactMap(\.first?.text))
    }
}
