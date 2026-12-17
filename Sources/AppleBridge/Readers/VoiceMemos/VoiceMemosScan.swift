import Foundation

// What one read transaction of `CloudRecordings.db` holds, before any audio file is looked at.
struct VoiceMemosScan {
    struct Folder {
        let key: Int64
        let id: String
        let name: String
        let fingerprint: [String]
    }

    struct Recording {
        let key: Int64
        let version: Int64
        let id: String
        let folderKey: Int64?
        let path: String?
        let recorded: Double?
        let duration: Double?
        let favorite: Bool
        let title: String
        let fingerprint: [String]
    }

    struct Violation: Error, Equatable {
        let detail: String
    }

    let folders: [Folder]
    // The `id` of each folder row by its `Z_PK`, including a row whose `ZUUID` another row repeats.
    let folderIDs: [Int64: String]
    // Every live row that has audio somewhere, with a row for each duplicate id.
    let recordings: [Recording]
    // A hash of everything read, so two scans of an unchanged database agree.
    let hash: String

    static let recordingTable = "ZCLOUDRECORDING"
    static let folderTable = "ZFOLDER"
    static let untitledFolder = "Untitled Folder"
    // Bumped when a change to the bridge changes what it serves for an unchanged store.
    static let format = 2

    static func read(_ database: ReadOnlyDatabase) throws -> VoiceMemosScan {
        let tables = Set(
            try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0].text })
        guard tables.isSuperset(of: [recordingTable, folderTable, "Z_PRIMARYKEY"]) else {
            throw Violation(detail: "no table of recordings, folders or entities")
        }
        var entities: [String: Int64] = [:]
        for row in try database.rows("SELECT Z_NAME, Z_ENT FROM Z_PRIMARYKEY") {
            if let name = row[0].text, let number = row[1].integer { entities[name] = number }
        }
        guard let recordingEntity = entities["CloudRecording"], let folderEntity = entities["Folder"] else {
            throw Violation(detail: "no CloudRecording or Folder entity")
        }
        let recordingColumns = try columns(of: recordingTable, database)
        let folderColumns = try columns(of: folderTable, database)
        let missing =
            [
                "Z_PK", "Z_ENT", "Z_OPT", "ZFOLDER", "ZDATE", "ZDURATION", "ZEVICTIONDATE", "ZCUSTOMLABEL",
                "ZENCRYPTEDTITLE", "ZPATH", "ZUNIQUEID",
            ].filter { !recordingColumns.contains($0) }
            + ["Z_PK", "Z_ENT", "Z_OPT", "ZENCRYPTEDNAME", "ZUUID"].filter { !folderColumns.contains($0) }
        guard missing.isEmpty else { throw Violation(detail: "no " + missing.joined(separator: ", ")) }

        // Without either asset column the audio is known by its path alone.
        let assets = ["ZAUDIOFUTURE", "ZVERSIONEDAUDIOFUTURE"].filter(recordingColumns.contains)
        // Without `ZSHAREDFLAGS`, no recording is a favorite.
        let flags = recordingColumns.contains("ZSHAREDFLAGS") ? "r.ZSHAREDFLAGS" : "NULL"
        let hasAsset = assets.isEmpty ? "0" : assets.map { "r.\($0) IS NOT NULL" }.joined(separator: " OR ")

        let (folders, folderIDs) = try readFolders(database, entity: folderEntity)
        let recordings = try database.rows(
            """
            SELECT r.Z_PK, r.Z_OPT, r.ZUNIQUEID, r.ZFOLDER, r.ZPATH, r.ZDATE, r.ZDURATION, r.ZENCRYPTEDTITLE,
                r.ZCUSTOMLABEL, r.ZEVICTIONDATE, \(flags) FROM \(recordingTable) r
            WHERE r.Z_ENT = ? AND r.ZUNIQUEID IS NOT NULL AND r.ZUNIQUEID != '' AND r.ZEVICTIONDATE IS NULL
                AND (COALESCE(r.ZPATH, '') != '' OR \(hasAsset))
            ORDER BY r.Z_PK
            """, [recordingEntity]
        ).compactMap { row -> Recording? in
            guard let key = row[0].integer, let id = row[2].text else { return nil }
            let version = row[1].integer ?? 0
            let path = row[4].text.flatMap { $0.isEmpty ? nil : $0 }
            let title = [row[7].text, row[8].text].lazy.compactMap { $0 }.first { !$0.isEmpty } ?? ""
            let folderKey = row[3].integer
            let favorite = (row[10].integer ?? 0) & 1 != 0
            return Recording(
                key: key, version: version, id: id.uppercased(), folderKey: folderKey, path: path,
                recorded: number(row[5]), duration: number(row[6]), favorite: favorite,
                title: title,
                fingerprint: [
                    String(key), String(version), id, String(folderKey ?? -1), path ?? "-", title,
                    number(row[5]).map { String($0) } ?? "-", number(row[6]).map { String($0) } ?? "-",
                    String(favorite),
                ])
        }
        let hash = Canonical.hash([
            "folders": folders.map(\.fingerprint), "format": format, "recordings": recordings.map(\.fingerprint),
        ])
        return VoiceMemosScan(folders: folders, folderIDs: folderIDs, recordings: recordings, hash: hash)
    }

    private static func readFolders(_ database: ReadOnlyDatabase, entity: Int64) throws -> ([Folder], [Int64: String]) {
        var keys: [Int64: String] = [:]
        var byID: [String: Folder] = [:]
        let rows = try database.rows(
            """
            SELECT Z_PK, Z_OPT, ZUUID, ZENCRYPTEDNAME FROM \(folderTable)
            WHERE Z_ENT = ? AND ZUUID IS NOT NULL AND ZUUID != '' ORDER BY Z_PK
            """, [entity])
        for row in rows {
            guard let key = row[0].integer, let uuid = row[2].text else { continue }
            let id = uuid.uppercased()
            keys[key] = id
            let name = row[3].text.flatMap { $0.isEmpty ? nil : $0 } ?? untitledFolder
            // A repeated `ZUUID` serves once, the highest `Z_PK`.
            byID[id] = Folder(
                key: key, id: id, name: name, fingerprint: [String(key), String(row[1].integer ?? 0), id, name])
        }
        return (byID.values.sorted { $0.id < $1.id }, keys)
    }

    private static func columns(of table: String, _ database: ReadOnlyDatabase) throws -> Set<String> {
        Set(try database.rows("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0[0].text })
    }

    private static func number(_ value: SQLiteValue) -> Double? {
        switch value {
        case .integer(let number): Double(number)
        case .real(let number): number
        default: nil
        }
    }
}
