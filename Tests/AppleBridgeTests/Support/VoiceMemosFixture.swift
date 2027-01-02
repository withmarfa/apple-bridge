import Darwin
import Foundation
import SQLite3

@testable import AppleBridge

// A synthetic `Recordings` folder: a `CloudRecordings.db` with Voice Memos' column names on macOS 27 and
// audio files built here. The movie atoms follow the layout of TSRP's own test helpers
// (https://github.com/withmarfa/TSRP, MIT licence, Copyright 2026 Mattt).
// Sendable for the tests whose reader hooks write while the test awaits; no two writes overlap.
final class VoiceMemosFixture: @unchecked Sendable {
    enum Failure: Error { case sql(String) }

    enum Container { case m4a, qta }

    static let recordingEntity: Int64 = 6
    static let folderEntity: Int64 = 3

    let root: URL
    private var writer: OpaquePointer?

    var database: URL { root.appending(path: "CloudRecordings.db", directoryHint: .notDirectory) }

    init(in temporary: TemporaryFolder, assetColumns: Bool = true, flagsColumn: Bool = true) throws {
        root = try temporary.folder("Recordings-\(UUID().uuidString)")
        guard sqlite3_open(database.path, &writer) == SQLITE_OK else { throw Failure.sql("open") }
        try execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        try execute(
            """
            CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER);
            INSERT INTO Z_PRIMARYKEY VALUES (\(Self.folderEntity), 'Folder', 0, 0),
                (\(Self.recordingEntity), 'CloudRecording', 0, 0);
            CREATE TABLE ZFOLDER (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER,
                ZCOUNTOFRECORDINGS INTEGER, ZRANK INTEGER, ZENCRYPTEDNAME VARCHAR, ZUUID VARCHAR);
            CREATE TABLE ZCLOUDRECORDING (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZFLAGS INTEGER\(flagsColumn ? ", ZSHAREDFLAGS INTEGER" : ""),
                ZFOLDER INTEGER, ZDATE TIMESTAMP, ZEVICTIONDATE TIMESTAMP, ZDURATION FLOAT, ZCUSTOMLABEL VARCHAR,
                ZENCRYPTEDTITLE VARCHAR, ZPATH VARCHAR, ZUNIQUEID VARCHAR\(assetColumns ? ", ZAUDIOFUTURE BLOB, ZVERSIONEDAUDIOFUTURE BLOB" : ""));
            """)
    }

    deinit {
        sqlite3_close(writer)
    }

    // MARK: Rows

    @discardableResult
    func folder(key: Int64, uuid: String?, name: String?) throws -> Int64 {
        try row(
            "INSERT INTO ZFOLDER (Z_PK, Z_ENT, Z_OPT, ZENCRYPTEDNAME, ZUUID) VALUES (?, ?, 1, ?, ?)",
            [
                .integer(key), .integer(Self.folderEntity), name.map(Binding.text) ?? .null,
                uuid.map(Binding.text) ?? .null,
            ])
        return key
    }

    @discardableResult
    func recording(
        key: Int64, id: String?, title: String? = "Title", label: String? = nil, folder: Int64? = nil,
        path: String? = nil, asset: Bool = false, evicted: Double? = nil, date: Double? = 787_000_000,
        duration: Double? = 12.5, sharedFlags: Int64? = nil
    ) throws -> Int64 {
        try row(
            """
            INSERT INTO ZCLOUDRECORDING (Z_PK, Z_ENT, Z_OPT, ZFOLDER, ZDATE, ZEVICTIONDATE, ZDURATION, ZCUSTOMLABEL,
                ZENCRYPTEDTITLE, ZPATH, ZUNIQUEID) VALUES (?, ?, 1, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(key), .integer(Self.recordingEntity), folder.map(Binding.integer) ?? .null,
                date.map(Binding.real) ?? .null, evicted.map(Binding.real) ?? .null,
                duration.map(Binding.real) ?? .null, label.map(Binding.text) ?? .null,
                title.map(Binding.text) ?? .null, path.map(Binding.text) ?? .null, id.map(Binding.text) ?? .null,
            ])
        if let sharedFlags {
            try row(
                "UPDATE ZCLOUDRECORDING SET ZSHAREDFLAGS = ? WHERE Z_PK = ?", [.integer(sharedFlags), .integer(key)])
        }
        if asset { try row("UPDATE ZCLOUDRECORDING SET ZAUDIOFUTURE = x'01' WHERE Z_PK = ?", [.integer(key)]) }
        return key
    }

    // Changes a row the way Voice Memos does: the row's version goes up with the change.
    func update(_ key: Int64, _ set: String, _ bindings: [Binding] = []) throws {
        try row("UPDATE ZCLOUDRECORDING SET \(set), Z_OPT = Z_OPT + 1 WHERE Z_PK = ?", bindings + [.integer(key)])
    }

    // MARK: Audio

    // Writes `name` in the folder and sets its modification time `age` seconds ago.
    @discardableResult
    func audio(
        _ name: String, _ container: Container = .m4a, transcript: Data? = nil, age: Double = 60
    ) throws -> URL {
        try file(name, Self.movie(container, transcript: transcript), age: age)
    }

    @discardableResult
    func file(_ name: String, _ bytes: [UInt8], age: Double = 60) throws -> URL {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
        try touch(url, by: age)
        return url
    }

    func touch(_ url: URL, by seconds: Double) throws {
        let moment = Date().timeIntervalSince1970 - seconds
        let time = timeval(tv_sec: Int(moment), tv_usec: Int32((moment - moment.rounded(.down)) * 1e6))
        var times = [time, time]
        guard utimes(url.path, &times) == 0 else { throw Failure.sql("utimes") }
    }

    static func transcript(_ words: [String], locale: String = "en_GB") -> Data {
        let runs = words.enumerated().map { #""\#($0.element) ",{"timeRange":[\#($0.offset),\#($0.offset + 1)]}"# }
        return Data(
            #"{"attributedString":[\#(runs.joined(separator: ","))],"locale":{"identifier":"\#(locale)","current":0}}"#
                .utf8)
    }

    static let silent = Data(#"{"attributedString":"","locale":{"identifier":"en_US","current":0}}"#.utf8)

    static func movie(_ container: Container, transcript: Data?) -> [UInt8] {
        let header = atom(
            "mvhd",
            [UInt8](repeating: 0, count: 12) + integer(1000, 4) + integer(2500, 4) + [UInt8](repeating: 0, count: 80))
        let trackHeader = atom("tkhd", [UInt8](repeating: 0, count: 84))
        let mediaHeader =
            atom("mdhd", [UInt8](repeating: 0, count: 24)) + atom("hdlr", [UInt8](repeating: 0, count: 25))
        var track = trackHeader + atom("mdia", mediaHeader)
        if let transcript {
            switch container {
            case .m4a:
                track += atom("udta", atom("tsrp", Array(transcript)))
            case .qta:
                track += qtaMetadata(transcript)
            }
        }
        let brand = container == .m4a ? "M4A " : "qt  "
        return atom("ftyp", Array(brand.utf8) + integer(0, 4)) + atom("moov", header + atom("trak", track))
            + atom("mdat", [UInt8](repeating: 0, count: 16))
    }

    private static func qtaMetadata(_ transcript: Data) -> [UInt8] {
        let key = atom("mdta", Array("com.apple.VoiceMemos.tsrp".utf8))
        let keys = atom("keys", integer(0, 4) + integer(1, 4) + key)
        let item = atom32(1, atom("data", integer(0, 4) + integer(0, 4) + Array(transcript)))
        let handler = atom("hdlr", integer(0, 8) + Array("mdta".utf8) + [UInt8](repeating: 0, count: 13))
        return atom("meta", handler + keys + atom("ilst", item))
    }

    private static func atom(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        integer(UInt64(8 + payload.count), 4) + Array(type.utf8) + payload
    }

    private static func atom32(_ type: UInt32, _ payload: [UInt8]) -> [UInt8] {
        integer(UInt64(8 + payload.count), 4) + integer(UInt64(type), 4) + payload
    }

    private static func integer(_ value: UInt64, _ length: Int) -> [UInt8] {
        (0..<length).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    // MARK: SQL

    enum Binding {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
    }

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
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.sql(String(cString: sqlite3_errmsg(writer))) }
    }

    // MARK: Readers

    func reader(
        busyTimeout: Duration = .milliseconds(200), settle: TimeInterval = 3,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> VoiceMemosReader {
        VoiceMemosReader(
            folder: root, messages: AvailabilityMessages(programName: "Test Bridge"), busyTimeout: busyTimeout,
            settle: settle, now: now, allowed: { true })
    }
}
