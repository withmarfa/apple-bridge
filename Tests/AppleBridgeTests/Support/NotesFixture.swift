import Foundation
import SQLite3
import Testing

@testable import AppleBridge

// Sendable for the tests whose reader hook writes while the test awaits; no two writes overlap.
final class NotesFixture: @unchecked Sendable {
    enum Binding {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
    }

    // Core Data numbers entities per database, so a fixture can number them differently.
    struct Numbers {
        var account: Int64 = 14
        var folder: Int64 = 15
        var note: Int64 = 12
        var attachment: Int64 = 5
        var media: Int64 = 11
        var inline: Int64 = 9

        static let moved = Numbers(account: 31, folder: 32, note: 33, attachment: 34, media: 35, inline: 36)
    }

    static let account = "ACCOUNT-1"
    static let defaultFolder = "DefaultFolder-CloudKit"
    static let trash = "TrashFolder-CloudKit"

    let root: URL
    let numbers: Numbers
    private var writer: OpaquePointer?
    private var next: Int64 = 100

    var database: URL { root.appending(path: "NoteStore.sqlite", directoryHint: .notDirectory) }

    init(in temporary: TemporaryFolder, numbers: Numbers = Numbers(), shareColumns: Bool = true) throws {
        root = try temporary.folder("Notes-\(UUID().uuidString)")
        self.numbers = numbers
        guard sqlite3_open(database.path, &writer) == SQLITE_OK else { throw Failure.sql("open") }
        try execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try execute(Self.schema(numbers, shareColumns: shareColumns))
        try row(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZNAME, ZACCOUNTTYPE, ZMARKEDFORDELETION)
            VALUES (1, ?, ?, 'iCloud', 1, 0)
            """, [.integer(numbers.account), .text(Self.account)])
        try folder(id: Self.defaultFolder, name: "Notes", key: 2)
        try folder(id: Self.trash, name: nil, type: 1, key: 3)
        next = 100
    }

    deinit {
        sqlite3_close(writer)
    }

    enum Failure: Error { case sql(String) }

    private static func schema(_ numbers: Numbers, shareColumns: Bool) -> String {
        """
        CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
        INSERT INTO Z_PRIMARYKEY VALUES (\(numbers.attachment), 'ICAttachment', 0, 0), (\(numbers.folder), 'ICFolder', 0, 0),
            (\(numbers.media), 'ICMedia', 0, 0), (\(numbers.note), 'ICNote', 0, 0), (\(numbers.account), 'ICAccount', 0, 0),
            (\(numbers.inline), 'ICInlineAttachment', 0, 0);
        CREATE TABLE ZICCLOUDSYNCINGOBJECT (
            Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZMARKEDFORDELETION INTEGER,
            ZTITLE1 VARCHAR, ZSNIPPET VARCHAR, ZFOLDER INTEGER, ZCREATIONDATE1 TIMESTAMP, ZCREATIONDATE3 TIMESTAMP,
            ZMODIFICATIONDATE1 TIMESTAMP, ZISPINNED INTEGER, ZISPASSWORDPROTECTED INTEGER,
            ZTITLE2 VARCHAR, ZPARENT INTEGER, ZOWNER INTEGER, ZFOLDERTYPE INTEGER, ZSMARTFOLDERQUERYJSON VARCHAR,
            ZNEEDSINITIALFETCHFROMCLOUD INTEGER, ZNAME VARCHAR, ZACCOUNTTYPE INTEGER,
            ZTYPEUTI VARCHAR, ZTYPEUTI1 VARCHAR, ZALTTEXT VARCHAR, ZTOKENCONTENTIDENTIFIER VARCHAR, ZTITLE VARCHAR,
            ZURLSTRING VARCHAR, ZMEDIA INTEGER, ZFILENAME VARCHAR, ZGENERATION1 VARCHAR,
            ZFALLBACKIMAGEGENERATION VARCHAR, ZFALLBACKPDFGENERATION VARCHAR, ZPARENTATTACHMENT INTEGER,
            ZMERGEABLEDATA1 BLOB, ZNOTE INTEGER, ZNOTE1 INTEGER\(shareColumns ? """
            , ZSERVERSHAREDATA BLOB, ZINVITATION INTEGER, ZZONEOWNERNAME VARCHAR, ZISSHAREDIRTY INTEGER
            """ : ", ZSERVERSHAREDATA BLOB")
        );
        CREATE TABLE ZICNOTEDATA (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZNOTE INTEGER, ZDATA BLOB);
        CREATE TABLE ZICNOTEPARTICIPANT (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER);
        CREATE TABLE ZICINVITATION (Z_PK INTEGER PRIMARY KEY, ZROOTOBJECT INTEGER);
        """
    }

    // MARK: SQL

    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(writer, sql, nil, nil, &message) == SQLITE_OK else {
            defer { sqlite3_free(message) }
            throw Failure.sql(message.map { String(cString: $0) } ?? "")
        }
    }

    func row(_ sql: String, _ bindings: [Binding] = []) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(writer, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure.sql(String(cString: sqlite3_errmsg(writer)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, binding) in bindings.enumerated() {
            let position = Int32(index + 1)
            switch binding {
            case .null: sqlite3_bind_null(statement, position)
            case .integer(let value): sqlite3_bind_int64(statement, position, value)
            case .real(let value): sqlite3_bind_double(statement, position, value)
            case .text(let value): sqlite3_bind_text(statement, position, value, -1, transient)
            case .blob(let value):
                _ = value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(value.count), transient)
                }
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.sql(String(cString: sqlite3_errmsg(writer))) }
    }

    private func key() -> Int64 {
        next += 1
        return next
    }

    // MARK: Rows

    @discardableResult
    func folder(
        id: String, name: String?, parent: Int64? = nil, type: Int64 = 0, deleted: Bool = false, key: Int64? = nil
    ) throws -> Int64 {
        let key = key ?? self.key()
        try row(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE2, ZPARENT, ZOWNER, ZFOLDERTYPE, ZMARKEDFORDELETION)
            VALUES (?, ?, ?, ?, ?, 1, ?, ?)
            """,
            [
                .integer(key), .integer(numbers.folder), .text(id), name.map(Binding.text) ?? .null,
                parent.map(Binding.integer) ?? .null, .integer(type), .integer(deleted ? 1 : 0),
            ])
        return key
    }

    @discardableResult
    func note(
        id: String, title: String?, in folder: Int64 = 2, modified: Double = 800_000_000, created: Double = 700_000_000,
        pinned: Bool = false, locked: Bool = false, deleted: Bool = false, runs: [Run]? = nil, data: Data? = nil
    ) throws -> Int64 {
        let key = key()
        try row(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZFOLDER, ZCREATIONDATE3, ZMODIFICATIONDATE1,
                ZISPINNED, ZISPASSWORDPROTECTED, ZMARKEDFORDELETION) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(key), .integer(numbers.note), .text(id), title.map(Binding.text) ?? .null, .integer(folder),
                .real(created), .real(modified), .integer(pinned ? 1 : 0), .integer(locked ? 1 : 0),
                .integer(deleted ? 1 : 0),
            ])
        if let data {
            try body(of: key, data)
        } else if let runs {
            try body(of: key, noteData(runs))
        }
        return key
    }

    func body(of note: Int64, _ data: Data) throws {
        try row("INSERT INTO ZICNOTEDATA (ZNOTE, ZDATA) VALUES (?, ?)", [.integer(note), .blob(data)])
    }

    func edit(_ note: Int64, title: String? = nil, modified: Double? = nil, runs: [Run]? = nil) throws {
        if let title {
            try row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1 = ? WHERE Z_PK = ?", [.text(title), .integer(note)])
        }
        if let modified {
            try row(
                "UPDATE ZICCLOUDSYNCINGOBJECT SET ZMODIFICATIONDATE1 = ? WHERE Z_PK = ?",
                [.real(modified), .integer(note)])
        }
        if let runs { try body(of: note, noteData(runs)) }
    }

    func metadata(store: String) throws {
        try execute("CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB)")
        try row("INSERT INTO Z_METADATA VALUES (1, ?, NULL)", [.text(store)])
    }

    func pin(_ note: Int64, _ pinned: Bool) throws {
        try row(
            "UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPINNED = ? WHERE Z_PK = ?", [.integer(pinned ? 1 : 0), .integer(note)])
    }

    func move(_ note: Int64, to folder: Int64) throws {
        try row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZFOLDER = ? WHERE Z_PK = ?", [.integer(folder), .integer(note)])
    }

    func purge(_ note: Int64) throws {
        try row("DELETE FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK = ?", [.integer(note)])
        try row("DELETE FROM ZICNOTEDATA WHERE ZNOTE = ?", [.integer(note)])
    }

    @discardableResult
    func media(
        id: String, in note: Int64, type: String = "public.jpeg", name: String = "photo.jpg", contents: Data,
        generation: String = "GEN-1", write: Bool = true, modified: Date = NotesFixture.settled
    ) throws -> Int64 {
        let media = key()
        try row(
            "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME, ZGENERATION1) VALUES (?, ?, ?, ?, ?)",
            [.integer(media), .integer(numbers.media), .text("MEDIA-\(id)"), .text(name), .text(generation)])
        let attachment = key()
        try row(
            "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI, ZMEDIA, ZNOTE) VALUES (?, ?, ?, ?, ?, ?)",
            [
                .integer(attachment), .integer(numbers.attachment), .text(id), .text(type), .integer(media),
                .integer(note),
            ])
        if write { try writeMedia(id: id, name: name, generation: generation, contents: contents, modified: modified) }
        return attachment
    }

    static let settled = Date(timeIntervalSince1970: 1_700_000_000)

    func mediaFile(id: String, name: String = "photo.jpg", generation: String = "GEN-1") -> URL {
        root.appending(path: "Accounts/\(Self.account)/Media/MEDIA-\(id)/\(generation)/\(name)")
    }

    func writeMedia(
        id: String, name: String = "photo.jpg", generation: String = "GEN-1", contents: Data,
        modified: Date = NotesFixture.settled
    ) throws {
        let file = mediaFile(id: id, name: name, generation: generation)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
    }

    @discardableResult
    func drawing(id: String, in note: Int64, contents: Data) throws -> Int64 {
        let attachment = key()
        try row(
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI, ZFALLBACKIMAGEGENERATION, ZNOTE)
            VALUES (?, ?, ?, 'com.apple.drawing.2', 'GEN-2', ?)
            """, [.integer(attachment), .integer(numbers.attachment), .text(id), .integer(note)])
        let file = root.appending(path: "Accounts/\(Self.account)/FallbackImages/\(id)/GEN-2/FallbackImage.png")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Self.settled], ofItemAtPath: file.path)
        return attachment
    }

    @discardableResult
    func table(id: String, in note: Int64, cells: [[String]]) throws -> Int64 {
        let attachment = key()
        try row(
            "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI, ZMERGEABLEDATA1, ZNOTE) VALUES (?, ?, ?, 'com.apple.notes.table', ?, ?)",
            [.integer(attachment), .integer(numbers.attachment), .text(id), .blob(tableData(cells)), .integer(note)])
        return attachment
    }

    @discardableResult
    func inline(id: String, in note: Int64, type: String, text: String, token: String? = nil) throws -> Int64 {
        let inline = key()
        try row(
            "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTYPEUTI1, ZALTTEXT, ZTOKENCONTENTIDENTIFIER, ZNOTE1, ZMARKEDFORDELETION) VALUES (?, ?, ?, ?, ?, ?, ?, 0)",
            [
                .integer(inline), .integer(numbers.inline), .text(id), .text(type), .text(text),
                token.map(Binding.text) ?? .null, .integer(note),
            ])
        return inline
    }

    // MARK: Sharing

    func share(note: Int64, with signal: Signal) throws {
        try share(object: note, signal)
    }

    func share(folder: Int64, with signal: Signal) throws {
        try share(object: folder, signal)
    }

    enum Signal: CaseIterable {
        case serverShareData
        case invitationColumn
        case zoneOwner
        case participantRow
        case invitationRow
    }

    private func share(object: Int64, _ signal: Signal) throws {
        switch signal {
        case .serverShareData:
            try row(
                "UPDATE ZICCLOUDSYNCINGOBJECT SET ZSERVERSHAREDATA = ? WHERE Z_PK = ?",
                [.blob(Data([1, 2, 3])), .integer(object)])
        case .invitationColumn:
            try row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZINVITATION = 7 WHERE Z_PK = ?", [.integer(object)])
        case .zoneOwner:
            try row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZZONEOWNERNAME = '_synthetic' WHERE Z_PK = ?", [.integer(object)])
        case .participantRow:
            try row("INSERT INTO ZICNOTEPARTICIPANT (ZNOTE) VALUES (?)", [.integer(object)])
        case .invitationRow:
            try row("INSERT INTO ZICINVITATION (ZROOTOBJECT) VALUES (?)", [.integer(object)])
        }
    }

    // MARK: Readers

    func reader(busyTimeout: Duration = .milliseconds(200), settle: Duration = .seconds(3)) -> NotesReader {
        NotesReader(
            folder: root, messages: AvailabilityMessages(programName: "Test Bridge"), busyTimeout: busyTimeout,
            settle: settle, allowed: { true })
    }
}

extension NotesReader {
    func settledLibrary() async throws -> NotesLibrary {
        for _ in 0..<200 {
            do {
                return try await library()
            } catch  where error.reason == .storeBusy {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        return try await library()
    }
}

// MARK: Encoding

struct Run {
    var text: String
    var style: Int?
    var indent = 0
    var checked: Bool?
    var weight = 0
    var link: String?
    var attachment: (String, String)?

    init(_ text: String, style: Int? = nil, checked: Bool? = nil, weight: Int = 0, link: String? = nil) {
        self.text = text
        self.style = style
        self.checked = checked
        self.weight = weight
        self.link = link
    }

    static func attachment(_ id: String, _ type: String) -> Run {
        var run = Run("\u{FFFC}")
        run.attachment = (id, type)
        return run
    }

    static let hashtag = "com.apple.notes.inlinetextattachment.hashtag"
    static let noteLink = "com.apple.notes.inlinetextattachment.link"
}

struct PB {
    var data: [UInt8] = []

    private mutating func varint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    private mutating func key(_ field: Int, _ wire: Int) { varint(UInt64(field << 3 | wire)) }

    mutating func int(_ field: Int, _ value: Int) {
        key(field, 0)
        varint(UInt64(bitPattern: Int64(value)))
    }

    mutating func float(_ field: Int, _ value: Float) {
        key(field, 5)
        let bits = value.bitPattern
        data += [UInt8(bits & 0xFF), UInt8(bits >> 8 & 0xFF), UInt8(bits >> 16 & 0xFF), UInt8(bits >> 24)]
    }

    mutating func bytes(_ field: Int, _ value: [UInt8]) {
        key(field, 2)
        varint(UInt64(value.count))
        data += value
    }

    mutating func string(_ field: Int, _ value: String) { bytes(field, Array(value.utf8)) }
    mutating func message(_ field: Int, _ value: PB) { bytes(field, value.data) }
}

// Compresses with `/usr/bin/gzip`, which writes the header Notes' own data has.
func gzip(_ bytes: [UInt8]) -> Data {
    let folder = FileManager.default.temporaryDirectory.appending(path: "apple-bridge-gzip-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let input = folder.appending(path: "in")
        try Data(bytes).write(to: input)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c", input.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return output
    } catch {
        Issue.record("gzip failed: \(error)")
        return Data()
    }
}

func noteMessage(_ runs: [Run]) -> PB {
    var note = PB()
    note.string(2, runs.map(\.text).joined())
    for run in runs {
        var attributes = PB()
        attributes.int(1, run.text.utf16.count)
        if run.style != nil || run.checked != nil || run.indent > 0 {
            var style = PB()
            if let kind = run.style { style.int(1, kind) }
            if run.indent > 0 { style.int(4, run.indent) }
            if let checked = run.checked {
                var checklist = PB()
                checklist.bytes(1, Array(repeating: 7, count: 16))
                checklist.int(2, checked ? 1 : 0)
                style.message(5, checklist)
            }
            attributes.message(2, style)
        }
        var font = PB()
        font.string(1, "Helvetica")
        font.float(2, 12)
        attributes.message(3, font)
        if run.weight != 0 { attributes.int(5, run.weight) }
        if let link = run.link { attributes.string(9, link) }
        if let (identifier, type) = run.attachment {
            var info = PB()
            info.string(1, identifier)
            info.string(2, type)
            attributes.message(12, info)
        }
        note.message(5, attributes)
    }
    return note
}

func noteData(_ runs: [Run]) -> Data {
    var document = PB()
    document.int(2, 0)
    document.message(3, noteMessage(runs))
    var root = PB()
    root.message(2, document)
    return gzip(root.data)
}

func tableData(_ cells: [[String]]) -> Data {
    let rowCount = cells.count
    let columnCount = cells[0].count
    var uuids: [[UInt8]] = []
    func newUUID() -> Int {
        uuids.append(withUnsafeBytes(of: UUID().uuid) { Array($0) })
        return uuids.count - 1
    }
    let keys = ["identity", "crTableColumnDirection", "self", "crRows", "UUIDIndex", "crColumns", "cellColumns"]
    func key(_ name: String) -> Int {
        guard let index = keys.firstIndex(of: name) else { fatalError("unknown key \(name)") }
        return index
    }
    let types = ["com.apple.CRDT.NSUUID", "com.apple.notes.ICTable", "com.apple.CRDT.NSString"]
    var entries: [PB] = []
    func add(_ entry: PB) -> Int {
        entries.append(entry)
        return entries.count - 1
    }
    func objectID(_ index: Int) -> PB {
        var object = PB()
        object.int(6, index)
        return object
    }
    func uuidObject(_ uuidIndex: Int) -> Int {
        var value = PB()
        value.int(2, uuidIndex)
        var entry = PB()
        entry.int(1, key("UUIDIndex"))
        entry.message(2, value)
        var map = PB()
        map.int(1, 0)
        map.message(3, entry)
        var object = PB()
        object.message(13, map)
        return add(object)
    }
    func orderedSet(_ count: Int) -> (Int, [Int]) {
        let orderingUUIDs = (0..<count).map { _ in newUUID() }
        let elementUUIDs = (0..<count).map { _ in newUUID() }
        var array = PB()
        var contentsNote = PB()
        contentsNote.string(2, "")
        array.message(1, contentsNote)
        for position in 0..<count {
            var attachment = PB()
            attachment.int(1, position)
            attachment.bytes(2, uuids[orderingUUIDs[position]])
            array.message(2, attachment)
        }
        var contents = PB()
        for index in 0..<count {
            var element = PB()
            element.message(1, objectID(uuidObject(orderingUUIDs[index])))
            element.message(2, objectID(uuidObject(elementUUIDs[index])))
            contents.message(1, element)
        }
        var elements = PB()
        for index in 0..<count {
            var element = PB()
            element.message(1, objectID(uuidObject(orderingUUIDs[index])))
            element.message(2, objectID(uuidObject(orderingUUIDs[index])))
            elements.message(1, element)
        }
        var ordering = PB()
        ordering.message(1, array)
        ordering.message(2, contents)
        var set = PB()
        set.message(1, ordering)
        set.message(2, elements)
        var object = PB()
        object.message(16, set)
        return (add(object), elementUUIDs)
    }

    let (rowsObject, rowUUIDs) = orderedSet(rowCount)
    let (columnsObject, columnUUIDs) = orderedSet(columnCount)
    var columnsDictionary = PB()
    for column in 0..<columnCount {
        var rowsDictionary = PB()
        for row in 0..<rowCount where !cells[row][column].isEmpty {
            var cell = PB()
            cell.message(10, noteMessage([Run(cells[row][column])]))
            let cellIndex = add(cell)
            var element = PB()
            element.message(1, objectID(uuidObject(rowUUIDs[row])))
            element.message(2, objectID(cellIndex))
            rowsDictionary.message(1, element)
        }
        var rows = PB()
        rows.message(6, rowsDictionary)
        let rowsIndex = add(rows)
        var element = PB()
        element.message(1, objectID(uuidObject(columnUUIDs[column])))
        element.message(2, objectID(rowsIndex))
        columnsDictionary.message(1, element)
    }
    var cellColumns = PB()
    cellColumns.message(6, columnsDictionary)
    let cellColumnsIndex = add(cellColumns)

    var directionValue = PB()
    directionValue.string(4, "CRTableColumnDirectionLeftToRight")
    var directionEntry = PB()
    directionEntry.int(1, key("self"))
    directionEntry.message(2, directionValue)
    var directionMap = PB()
    directionMap.int(1, 2)
    directionMap.message(3, directionEntry)
    var direction = PB()
    direction.message(13, directionMap)
    let directionIndex = add(direction)

    var tableMap = PB()
    tableMap.int(1, 1)
    for (name, index) in [
        ("crTableColumnDirection", directionIndex), ("crRows", rowsObject), ("crColumns", columnsObject),
        ("cellColumns", cellColumnsIndex),
    ] {
        var entry = PB()
        entry.int(1, key(name))
        entry.message(2, objectID(index))
        tableMap.message(3, entry)
    }
    var table = PB()
    table.message(13, tableMap)
    _ = add(table)

    var objectData = PB()
    for entry in entries { objectData.message(3, entry) }
    for name in keys { objectData.string(4, name) }
    for type in types { objectData.string(5, type) }
    for uuid in uuids { objectData.bytes(6, uuid) }
    var object = PB()
    object.int(2, 0)
    object.message(3, objectData)
    var root = PB()
    root.message(2, object)
    return gzip(root.data)
}
