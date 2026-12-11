import Foundation

struct NotesScan {
    struct Folder {
        let key: Int64
        let id: String
        let name: String
        let account: String?
        let parent: String?
        let shared: Bool
    }

    struct Note {
        let key: Int64
        let id: String
        let account: String?
        let folder: String
        let title: String
        let created: Double?
        let modified: Double?
        let pinned: Bool
        let locked: Bool
        let shared: Bool
        let etag: String
    }

    struct Attachment {
        let id: String
        let note: String
    }

    let accounts: [NotesAccount]
    let folders: [Folder]
    let notes: [Note]
    let attachments: [Attachment]
    let revision: String
    var mark: NotesStoreMark?
    // For writes: every folder row, served or not, the notes in Recently Deleted, the notes in folders neither
    // served nor in Recently Deleted, and each account's row key. None is in `revision`.
    var allFolders: [FolderRow] = []
    var deleted: [Note] = []
    var unserved: [Note] = []
    var accountKeys: [String: Int64] = [:]

    // Bumped when a change to the bridge changes what it serves for an unchanged store.
    static let format = 1

    static func read(_ database: ReadOnlyDatabase) throws -> NotesScan {
        let schema = try NotesSchema(database)
        let marked = { (alias: String) in "COALESCE(\(schema.column(alias, "ZMARKEDFORDELETION")), 0) = 0" }
        let sharedFolder = try schema.sharing("f", database: database)
        let sharedNote = try schema.sharing("n", database: database)

        let accounts = try readAccounts(database, schema, marked: marked)
        guard accounts.rows.contains(where: { $0.active }) else { throw NoAccount() }
        let folders = try readFolders(database, schema, marked: marked, shared: sharedFolder, accounts: accounts.keys)
        let attachmentRows = try readAttachmentRows(database, schema, marked: marked)
        let inlineRows = try readInlineRows(database, schema)
        let noteRows = try readNotes(database, schema, marked: marked, shared: sharedNote, folders: folders)

        var attachmentsByNote: [Int64: [String]] = [:]
        for row in attachmentRows.rows {
            guard let note = attachmentRows.note(of: row) else { continue }
            attachmentsByNote[note, default: []].append(row.fingerprint)
        }
        var inlineByNote: [Int64: [String]] = [:]
        for row in inlineRows { inlineByNote[row.note, default: []].append(row.fingerprint) }

        var notes: [Note] = []
        var deleted: [Note] = []
        var unserved: [Note] = []
        var served: [[String]] = []
        for row in noteRows {
            guard let folder = folders.byKey[row.folderKey] else { continue }
            guard folder.served else {
                let note = Note(
                    key: row.key, id: row.id, account: folder.folder.account, folder: folder.folder.id,
                    title: row.title, created: row.created, modified: row.modified, pinned: row.pinned,
                    locked: row.locked, shared: folder.folder.shared || row.shared, etag: "")
                if folder.trashed { deleted.append(note) } else { unserved.append(note) }
                continue
            }
            let rowFingerprint = row.fingerprint + [folder.folder.id, folder.folder.shared || row.shared ? "s" : "p"]
            let etag = Canonical.hash([
                "attachments": attachmentsByNote[row.key] ?? [], "inline": inlineByNote[row.key] ?? [],
                "note": rowFingerprint,
            ])
            served.append(rowFingerprint + (attachmentsByNote[row.key] ?? []) + (inlineByNote[row.key] ?? []))
            notes.append(
                Note(
                    key: row.key, id: row.id, account: folder.folder.account, folder: folder.folder.id,
                    title: row.title, created: row.created, modified: row.modified, pinned: row.pinned,
                    locked: row.locked, shared: folder.folder.shared || row.shared, etag: etag))
        }
        let noteIDs = Dictionary(notes.map { ($0.key, $0.id) }, uniquingKeysWith: { first, _ in first })
        let attachments = attachmentRows.rows.compactMap { row -> Attachment? in
            guard row.mayHoldFile, let note = attachmentRows.note(of: row), let id = noteIDs[note] else { return nil }
            return Attachment(id: row.id, note: id)
        }
        let revision = Canonical.hash([
            "accounts": accounts.rows.map(\.fingerprint),
            "folders": folders.rows.filter(\.served).map(\.fingerprint),
            "format": format,
            "notes": served,
        ])
        return NotesScan(
            accounts: accounts.rows.map(\.account), folders: folders.rows.filter(\.served).map(\.folder),
            notes: notes, attachments: attachments, revision: revision, allFolders: folders.rows, deleted: deleted,
            unserved: unserved,
            accountKeys: Dictionary(accounts.keys.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first }))
    }

    struct NoAccount: Error {}

    // MARK: Accounts

    private struct AccountRow {
        let account: NotesAccount
        let active: Bool
        var fingerprint: [String] { [account.id, account.name ?? "-", String(account.type ?? -1), "\(active)"] }
    }

    private static func readAccounts(
        _ database: ReadOnlyDatabase, _ schema: NotesSchema, marked: (String) -> String
    ) throws -> (rows: [AccountRow], keys: [Int64: String]) {
        guard let entity = schema.entity("ICAccount") else { return ([], [:]) }
        let rows = try database.rows(
            """
            SELECT a.Z_PK, a.ZIDENTIFIER, \(schema.column("a", "ZNAME")), \(schema.column("a", "ZACCOUNTTYPE")),
                \(marked("a")) FROM \(NotesSchema.objects) a
            WHERE a.Z_ENT = ? AND a.ZIDENTIFIER IS NOT NULL ORDER BY a.ZIDENTIFIER
            """, [entity])
        var accounts: [AccountRow] = []
        var keys: [Int64: String] = [:]
        for row in rows {
            guard let key = row[0].integer, let id = row[1].text else { continue }
            let type = row[3].integer
            let kind: NotesAccount.Kind = type == 1 ? .icloud : id == "LocalAccount" ? .local : .other
            let active = row[4].integer == 1
            accounts.append(
                AccountRow(
                    account: NotesAccount(id: id, kind: kind, type: type, name: row[2].text, active: active),
                    active: active))
            keys[key] = id
        }
        return (accounts, keys)
    }

    // MARK: Folders

    struct FolderRow {
        let folder: Folder
        let served: Bool
        let fingerprint: [String]
        // The name as stored, which Recently Deleted doesn't have.
        var storedName: String?
        // In Recently Deleted, or Recently Deleted itself.
        var trashed = false
        var recentlyDeleted = false
        var smart = false
        // Not a tombstone of a deleted folder.
        var live = true
    }

    struct Folders {
        var rows: [FolderRow]
        var byKey: [Int64: FolderRow]
    }

    private static func readFolders(
        _ database: ReadOnlyDatabase, _ schema: NotesSchema, marked: (String) -> String, shared: String,
        accounts: [Int64: String]
    ) throws -> Folders {
        guard let entity = schema.entity("ICFolder") else { return Folders(rows: [], byKey: [:]) }
        let rows = try database.rows(
            """
            SELECT f.Z_PK, f.ZIDENTIFIER, \(schema.column("f", "ZTITLE2")), f.ZPARENT, f.ZOWNER, f.ZFOLDERTYPE,
                \(marked("f")), COALESCE(length(\(schema.column("f", "ZSMARTFOLDERQUERYJSON"))), 0),
                COALESCE(\(schema.column("f", "ZNEEDSINITIALFETCHFROMCLOUD")), 0), \(shared)
            FROM \(NotesSchema.objects) f WHERE f.Z_ENT = ? AND f.ZIDENTIFIER IS NOT NULL
            """, [entity])
        struct Raw {
            let key: Int64
            let id: String
            let name: String?
            let parent: Int64?
            let owner: Int64?
            let type: Int64
            let listed: Bool
            let smart: Bool
            let live: Bool
            let shared: Bool
        }
        var raw: [Int64: Raw] = [:]
        for row in rows {
            guard let key = row[0].integer, let id = row[1].text else { continue }
            let type = row[5].integer ?? 0
            let trash = type == 1 || id.hasPrefix("TrashFolder")
            let listed = row[6].integer == 1 && (row[7].integer ?? 0) == 0 && (row[8].integer ?? 0) == 0
            raw[key] = Raw(
                key: key, id: id, name: row[2].text, parent: row[3].integer, owner: row[4].integer,
                type: trash ? 1 : type, listed: listed, smart: (row[7].integer ?? 0) != 0, live: row[6].integer == 1,
                shared: (row[9].integer ?? 0) != 0)
        }
        let limit = raw.count + 1
        var trashed: [Int64: Bool] = [:]
        var looped: Set<Int64> = []
        for (key, row) in raw {
            var trash = false
            var ancestor: Raw? = row
            var depth = 0
            while let current = ancestor {
                trash = trash || current.type == 1
                depth += 1
                if depth > limit {
                    looped.insert(key)
                    break
                }
                ancestor = current.parent.flatMap { raw[$0] }
            }
            trashed[key] = trash
        }
        let served = Set(raw.keys.filter { raw[$0]?.listed == true && trashed[$0] == false })

        var folders = Folders(rows: [], byKey: [:])
        for key in raw.keys.sorted() {
            guard let row = raw[key] else { continue }
            // A folder is shared when it or any folder above it is, or when a folder above it is one the
            // bridge doesn't read or doesn't serve, since nothing then shows that it isn't shared.
            var shared = looped.contains(key)
            var ancestor: Raw? = row
            var depth = 0
            while let current = ancestor, depth <= limit {
                shared = shared || current.shared
                if let parent = current.parent, !served.contains(parent) { shared = true }
                depth += 1
                ancestor = current.parent.flatMap { raw[$0] }
            }
            let parentID = row.parent.flatMap { served.contains($0) ? raw[$0]?.id : nil }
            let folder = Folder(
                key: key, id: row.id, name: row.name ?? "Notes", account: row.owner.flatMap { accounts[$0] },
                parent: parentID, shared: shared)
            let value = FolderRow(
                folder: folder, served: served.contains(key),
                fingerprint: [
                    row.id, folder.name, folder.account ?? "-", parentID ?? "-", "\(shared)",
                ], storedName: row.name, trashed: trashed[key] == true, recentlyDeleted: row.type == 1,
                smart: row.smart,
                live: row.live)
            folders.rows.append(value)
            folders.byKey[key] = value
        }
        folders.rows.sort { $0.folder.id < $1.folder.id }
        return folders
    }

    // MARK: Notes

    private struct NoteRow {
        let key: Int64
        let id: String
        let title: String
        let folderKey: Int64
        let created: Double?
        let modified: Double?
        let pinned: Bool
        let locked: Bool
        let shared: Bool
        let fingerprint: [String]
    }

    private static func readNotes(
        _ database: ReadOnlyDatabase, _ schema: NotesSchema, marked: (String) -> String, shared: String,
        folders: Folders
    ) throws -> [NoteRow] {
        guard let entity = schema.entity("ICNote") else { return [] }
        let rows = try database.rows(
            """
            SELECT n.Z_PK, n.ZIDENTIFIER, n.ZTITLE1, n.ZFOLDER, n.ZMODIFICATIONDATE1,
                \(schema.column("n", "ZCREATIONDATE3", "ZCREATIONDATE2", "ZCREATIONDATE1")),
                COALESCE(\(schema.column("n", "ZISPINNED")), 0), COALESCE(n.ZISPASSWORDPROTECTED, 0),
                (SELECT length(d.ZDATA) FROM ZICNOTEDATA d WHERE d.ZNOTE = n.Z_PK ORDER BY d.Z_PK DESC LIMIT 1),
                \(shared)
            FROM \(NotesSchema.objects) n
            WHERE n.Z_ENT = ? AND n.ZIDENTIFIER IS NOT NULL AND \(marked("n")) AND n.ZTITLE1 IS NOT NULL
                AND n.ZFOLDER IS NOT NULL
            ORDER BY n.ZIDENTIFIER
            """, [entity])
        var notes: [NoteRow] = []
        for row in rows {
            guard let key = row[0].integer, let id = row[1].text, let folder = row[3].integer else { continue }
            let modified = try seconds(row[4])
            let created = try seconds(row[5])
            let locked = row[7].integer == 1
            let isShared = (row[9].integer ?? 0) != 0
            notes.append(
                NoteRow(
                    key: key, id: id, title: row[2].text ?? "", folderKey: folder, created: created,
                    modified: modified, pinned: row[6].integer == 1, locked: locked, shared: isShared,
                    fingerprint: [
                        id, modified.map { "\($0)" } ?? "-", created.map { "\($0)" } ?? "-", row[2].text ?? "",
                        "\(row[6].integer ?? 0)", "\(locked)", row[8].integer.map { "\($0)" } ?? "-",
                    ]))
        }
        return notes
    }

    private static func seconds(_ value: SQLiteValue) throws -> Double? {
        do {
            return try ReminderDecoding.optionalSeconds(value, "date")
        } catch {
            throw NotesSchema.Violation(detail: "a date of the wrong type or out of range")
        }
    }

    // MARK: Attachments

    struct AttachmentRow {
        let key: Int64
        let id: String
        let note: Int64?
        let parent: Int64?
        let mayHoldFile: Bool
        let fingerprint: String
    }

    struct AttachmentRows {
        var rows: [AttachmentRow]
        private var byKey: [Int64: AttachmentRow]

        init(rows: [AttachmentRow]) {
            self.rows = rows
            byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }

        func note(of row: AttachmentRow) -> Int64? {
            var current = row
            for _ in 0..<8 {
                if let note = current.note { return note }
                guard let parent = current.parent, let next = byKey[parent] else { return nil }
                current = next
            }
            return nil
        }
    }

    private static func readAttachmentRows(
        _ database: ReadOnlyDatabase, _ schema: NotesSchema, marked: (String) -> String
    ) throws -> AttachmentRows {
        guard let entity = schema.entity("ICAttachment") else { return AttachmentRows(rows: []) }
        let rows = try database.rows(
            """
            SELECT a.Z_PK, a.ZIDENTIFIER, \(schema.column("a", "ZNOTE")), \(schema.column("a", "ZPARENTATTACHMENT")),
                \(schema.column("a", "ZTYPEUTI", "ZTYPEUTI1")),
                \(schema.column("a", "ZMODIFICATIONDATE", "ZMODIFICATIONDATE1")),
                \(schema.column("a", "ZFILESIZE")), \(schema.column("a", "ZMEDIA")),
                \(schema.column("m", "ZIDENTIFIER")), \(schema.column("m", "ZFILENAME")),
                \(schema.column("m", "ZGENERATION1", "ZGENERATION")),
                \(schema.column("a", "ZFALLBACKIMAGEGENERATION")), \(schema.column("a", "ZFALLBACKPDFGENERATION")),
                length(\(schema.column("a", "ZMERGEABLEDATA1", "ZMERGEABLEDATA"))),
                \(schema.column("a", "ZTITLE", "ZUSERTITLE")), \(schema.column("a", "ZURLSTRING"))
            FROM \(NotesSchema.objects) a
            LEFT JOIN \(NotesSchema.objects) m ON m.Z_PK = \(schema.column("a", "ZMEDIA"))
            WHERE a.Z_ENT = ? AND a.ZIDENTIFIER IS NOT NULL AND \(marked("a")) ORDER BY a.Z_PK
            """, [entity])
        var result: [AttachmentRow] = []
        for row in rows {
            guard let key = row[0].integer, let id = row[1].text else { continue }
            let holds = !row[7].isNull || !row[11].isNull || !row[12].isNull
            result.append(
                AttachmentRow(
                    key: key, id: id, note: row[2].integer, parent: row[3].integer, mayHoldFile: holds,
                    fingerprint: ([id] + (4...15).map { Self.part(row[$0]) }).joined(separator: "|")))
        }
        return AttachmentRows(rows: result)
    }

    private struct InlineRow {
        let note: Int64
        let fingerprint: String
    }

    private static func readInlineRows(_ database: ReadOnlyDatabase, _ schema: NotesSchema) throws -> [InlineRow] {
        guard let entity = schema.entity("ICInlineAttachment") else { return [] }
        let rows = try database.rows(
            """
            SELECT i.ZIDENTIFIER, \(schema.column("i", "ZNOTE1", "ZNOTE")), \(schema.column("i", "ZTYPEUTI1", "ZTYPEUTI")),
                \(schema.column("i", "ZALTTEXT")), \(schema.column("i", "ZTOKENCONTENTIDENTIFIER")),
                COALESCE(\(schema.column("i", "ZMARKEDFORDELETION")), 0)
            FROM \(NotesSchema.objects) i WHERE i.Z_ENT = ? ORDER BY i.Z_PK
            """, [entity])
        return rows.compactMap { row in
            guard let note = row[1].integer else { return nil }
            return InlineRow(note: note, fingerprint: (0...5).map { Self.part(row[$0]) }.joined(separator: "|"))
        }
    }

    private static func part(_ value: SQLiteValue) -> String {
        switch value {
        case .null: "-"
        case .integer(let number): String(number)
        case .real(let number): String(number)
        case .text(let text): text
        case .blob(let bytes): "b\(bytes.count)"
        }
    }
}
