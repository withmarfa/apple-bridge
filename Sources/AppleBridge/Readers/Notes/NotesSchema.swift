import Foundation

// What Notes' database holds, found by name: Core Data numbers its entities differently between
// databases and numbers the columns that several entities share (`ZTITLE1` is a note's title,
// `ZTITLE2` a folder's name), so neither is assumed.
struct NotesSchema {
    struct Violation: Error, Equatable {
        let detail: String
    }

    static let objects = "ZICCLOUDSYNCINGOBJECT"

    let tables: Set<String>
    let columns: Set<String>
    let entities: [String: Int64]

    init(_ database: ReadOnlyDatabase) throws {
        tables = Set(
            try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0].text })
        guard tables.isSuperset(of: [Self.objects, "ZICNOTEDATA", "Z_PRIMARYKEY"]) else {
            throw Violation(detail: "no table of objects, note data or entities")
        }
        columns = Set(
            try database.rows("SELECT name FROM pragma_table_info('\(Self.objects)')").compactMap { $0[0].text })
        var entities: [String: Int64] = [:]
        for row in try database.rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") {
            if let name = row[0].text, let number = row[1].integer { entities[name] = number }
        }
        self.entities = entities
        let dataColumns = Set(
            try database.rows("SELECT name FROM pragma_table_info('ZICNOTEDATA')").compactMap { $0[0].text })
        let missingEntities = ["ICNote", "ICFolder", "ICAccount"].filter { entities[$0] == nil }
        let required = [
            "Z_PK", "Z_ENT", "ZIDENTIFIER", "ZTITLE1", "ZFOLDER", "ZPARENT", "ZOWNER", "ZFOLDERTYPE",
            "ZISPASSWORDPROTECTED", "ZMODIFICATIONDATE1", "ZMARKEDFORDELETION", "ZSERVERSHAREDATA",
        ]
        let missingColumns =
            required.filter { !columns.contains($0) } + ["ZNOTE", "ZDATA"].filter { !dataColumns.contains($0) }
        guard missingEntities.isEmpty, missingColumns.isEmpty else {
            throw Violation(detail: "no " + (missingEntities + missingColumns).joined(separator: ", "))
        }
    }

    func entity(_ name: String) -> Int64? { entities[name] }

    // The first of `names` that the objects table has, or the first non-null of those it has, in SQL.
    func column(_ alias: String, _ names: String...) -> String {
        let present = names.filter(columns.contains).map { "\(alias).\($0)" }
        switch present.count {
        case 0: return "NULL"
        case 1: return present[0]
        default: return "COALESCE(\(present.joined(separator: ", ")))"
        }
    }

    // A table that can hold a sign of sharing, such as the participants of a note or an invitation to a folder.
    static let sharingTablePattern = ["PARTICIPANT", "INVITATION", "SHAR"]
    // A column of the objects table that can hold one.
    static let sharingColumnPattern = ["SHAR", "INVITATION", "PARTICIPANT", "ZONEOWNER", "COLLABOR"]
    static let sharingReferences = ["ZNOTE", "ZFOLDER", "ZROOTOBJECT"]

    var sharingColumns: [String] {
        columns.filter { name in Self.sharingColumnPattern.contains { name.contains($0) } }.sorted()
    }

    var sharingTables: [String] {
        tables.filter { name in
            name.hasPrefix("ZIC") && Self.sharingTablePattern.contains { name.contains($0) }
        }.sorted()
    }

    // SQL that is true for a row of the objects table, as `alias`, that carries any sign of sharing.
    // A column counts when it holds a non-zero number or a non-empty text or blob, and a table counts
    // when it has a row that names the object. Failing closed, a table with rows and no way to tell
    // whom they name, or a row that names no one, is a shape the bridge does not know.
    func sharing(_ alias: String, database: ReadOnlyDatabase) throws -> String {
        var terms: [String] = []
        for name in sharingColumns where name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
            let column = "\(alias).\(name)"
            terms.append(
                "((typeof(\(column)) IN ('integer', 'real') AND \(column) != 0) "
                    + "OR (typeof(\(column)) IN ('text', 'blob') AND length(\(column)) > 0))")
        }
        for table in sharingTables where table.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) {
            let tableColumns = Set(
                try database.rows("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0[0].text })
            let references = Self.sharingReferences.filter(tableColumns.contains)
            if references.isEmpty {
                let count = try database.rows("SELECT count(*) FROM \"\(table)\"").first?.first?.integer ?? 0
                if count > 0 { throw Violation(detail: "rows of \(table) that name no object") }
                continue
            }
            let unnamed = references.map { "\"\($0)\" IS NULL" }.joined(separator: " AND ")
            let orphans =
                try database.rows("SELECT count(*) FROM \"\(table)\" WHERE \(unnamed)").first?.first?.integer ?? 0
            if orphans > 0 { throw Violation(detail: "rows of \(table) that name no object") }
            for reference in references {
                terms.append("EXISTS (SELECT 1 FROM \"\(table)\" s WHERE s.\"\(reference)\" = \(alias).Z_PK)")
            }
        }
        return terms.isEmpty ? "0" : "(" + terms.joined(separator: " OR ") + ")"
    }
}
