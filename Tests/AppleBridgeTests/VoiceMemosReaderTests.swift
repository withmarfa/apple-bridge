import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct VoiceMemosReaderTests {
    let temporary: TemporaryFolder
    let fixture: VoiceMemosFixture

    init() throws {
        temporary = try TemporaryFolder()
        fixture = try VoiceMemosFixture(in: temporary)
    }

    private func recording(_ id: String, in library: VoiceMemosLibrary) throws -> VoiceMemosRecording {
        try #require(library.recordings.first { $0.id == id })
    }

    // MARK: Which rows are served

    @Test func aRowIsServedOnlyWithAnIdNotInRecentlyDeletedAndAudioSomewhere() async throws {
        try fixture.recording(key: 1, id: "aaaa", path: "a.m4a")
        try fixture.recording(key: 2, id: "bbbb", path: "b.m4a", evicted: 700_000_000)
        try fixture.recording(key: 3, id: "cccc", path: nil)
        try fixture.recording(key: 4, id: "dddd", path: "", asset: true)
        try fixture.recording(key: 5, id: nil, path: "e.m4a")
        try fixture.recording(key: 6, id: "", path: "f.m4a")
        try fixture.recording(key: 7, id: "gggg", path: "g.m4a")

        let library = try await fixture.reader().library()

        #expect(library.recordings.map(\.id) == ["AAAA", "DDDD", "GGGG"])
    }

    @Test func aRecordingWithAnAssetOrAPathButNoFileOnThisMacIsServedAsUnknown() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "gone.m4a")
        try fixture.recording(key: 2, id: "BBBB", path: nil, asset: true)

        let library = try await fixture.reader().library()

        for recording in library.recordings {
            #expect(recording.transcriptState == .unknown)
            #expect(recording.transcript == nil && recording.locale == nil && recording.changed == nil)
        }
        #expect(library.recordings.count == 2)
    }

    @Test func withoutTheAssetColumnsTheRuleFallsBackToThePath() async throws {
        let other = try TemporaryFolder()
        let plain = try VoiceMemosFixture(in: other, assetColumns: false)
        try plain.recording(key: 1, id: "AAAA", path: "a.m4a")
        try plain.recording(key: 2, id: "BBBB", path: nil)

        let library = try await plain.reader().library()

        #expect(library.recordings.map(\.id) == ["AAAA"])
    }

    // MARK: Fields

    @Test func fieldsAreServedAsTheWireFormatSays() async throws {
        try fixture.folder(key: 1, uuid: "5e7a-1", name: "Legacy")
        try fixture.folder(key: 2, uuid: "0001", name: nil)
        try fixture.folder(key: 3, uuid: nil, name: "No id")
        try fixture.recording(
            key: 1, id: "9b20", title: "From the title", label: "Label", folder: 1, path: "a.m4a", date: 787_000_000.5,
            duration: 1467.2)
        try fixture.recording(key: 2, id: "0002", title: "", label: "From the label", folder: 3, path: "b.m4a")
        try fixture.recording(
            key: 3, id: "0003", title: nil, label: nil, folder: 99, path: "c.m4a", date: nil, duration: nil)
        let file = try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Hello", "there"]))

        let library = try await fixture.reader().library()

        #expect(library.folders == [.init(id: "0001", name: "Untitled Folder"), .init(id: "5E7A-1", name: "Legacy")])
        let first = try recording("9B20", in: library)
        #expect(first.title == "From the title" && first.folder == "5E7A-1")
        #expect(first.recorded == "2025-12-09T19:06:40.500Z" && first.duration == 1467.2)
        #expect(first.transcriptState == .present && first.transcript == "Hello there ")
        #expect(first.locale == "en-GB")
        let modified = try #require(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        #expect(first.changed == ReminderDecoding.instant(modified.timeIntervalSinceReferenceDate))
        let second = try recording("0002", in: library)
        #expect(first.favorite == false)
        #expect(second.title == "From the label" && second.folder == nil)
        let third = try recording("0003", in: library)
        #expect(third.title == "" && third.folder == nil && third.recorded == nil && third.duration == nil)
    }

    @Test func aRecordingIsAFavoriteWhenBitOneOfItsSharedFlagsIsSet() async throws {
        let flags: [(String, Int64?, Bool)] = [
            ("NULL", nil, false), ("ZERO", 0, false), ("ONE", 1, true), ("TWO", 2, false), ("THREE", 3, true),
        ]
        for (index, (id, value, _)) in flags.enumerated() {
            try fixture.recording(key: Int64(index + 1), id: id, path: "\(id).m4a", sharedFlags: value)
        }

        let library = try await fixture.reader().library()

        for (id, _, favorite) in flags { #expect(try recording(id, in: library).favorite == favorite, "\(id)") }
    }

    @Test func withoutTheSharedFlagsColumnNoRecordingIsAFavoriteAndTheLibraryIsServed() async throws {
        let other = try TemporaryFolder()
        let plain = try VoiceMemosFixture(in: other, flagsColumn: false)
        try plain.recording(key: 1, id: "AAAA", path: "a.m4a")

        let library = try await plain.reader().library()

        #expect(library.recordings.map(\.favorite) == [false])
    }

    @Test func aFavoriteChangeChangesTheEtagAndTheRevisionEvenWithTheRowVersionUnchanged() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.recording(key: 2, id: "BBBB", path: "b.m4a")
        let reader = fixture.reader()
        let start = try await reader.library()

        try fixture.execute("UPDATE ZCLOUDRECORDING SET ZSHAREDFLAGS = 1 WHERE Z_PK = 1")
        let favorited = try await reader.library()
        #expect(try recording("AAAA", in: favorited).favorite)
        #expect(try recording("AAAA", in: favorited).etag != recording("AAAA", in: start).etag)
        #expect(try recording("BBBB", in: favorited).etag == recording("BBBB", in: start).etag)
        #expect(favorited.revision != start.revision)
        #expect(try await reader.revision() == favorited.revision)

        try fixture.update(1, "ZSHAREDFLAGS = ?", [.integer(0)])
        let unfavorited = try await reader.library()
        #expect(try recording("AAAA", in: unfavorited).favorite == false)
        #expect(unfavorited.revision != favorited.revision)
    }

    // MARK: Transcript states

    @Test func everyTranscriptStateIsServedWithItsFields() async throws {
        let words = VoiceMemosFixture.transcript(["Spoken"], locale: "fr_CA")
        let names = [
            "m4a.m4a", "none.m4a", "qta.qta", "silent.m4a", "bad.m4a", "empty.m4a", "new.m4a", "badjson.m4a",
            "noneqta.qta",
        ]
        for (index, name) in names.enumerated() {
            try fixture.recording(key: Int64(index + 1), id: "R\(index + 1)", path: name)
        }
        let truncated = Array(VoiceMemosFixture.movie(.m4a, transcript: words).prefix(40))
        try fixture.recording(key: 10, id: "R10", path: "truncated.m4a")
        try fixture.file("truncated.m4a", truncated)
        try fixture.recording(key: 11, id: "R11", path: "mp3.m4a")
        try fixture.file("mp3.m4a", Array("ID3".utf8) + [4, 0, 0, 0, 0, 0, 0x21] + [UInt8](repeating: 0xFF, count: 64))
        try fixture.recording(key: 12, id: "R12", path: "future.m4a")
        try fixture.audio("future.m4a", transcript: words, age: -3600)
        try fixture.audio("m4a.m4a", transcript: words)
        try fixture.audio("none.m4a")
        try fixture.audio("qta.qta", .qta, transcript: words)
        try fixture.audio("silent.m4a", transcript: VoiceMemosFixture.silent)
        try fixture.file("bad.m4a", [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
        try fixture.file("empty.m4a", [])
        let new = try fixture.audio("new.m4a", transcript: words, age: 0)
        let modified = try #require(FileManager.default.attributesOfItem(atPath: new.path)[.modificationDate] as? Date)
        try fixture.audio("badjson.m4a", transcript: Data("not json".utf8))
        try fixture.audio("noneqta.qta", .qta)

        let library = try await fixture.reader(now: { modified.addingTimeInterval(1) }).library()

        func state(_ id: String) throws -> VoiceMemosTranscriptState { try recording(id, in: library).transcriptState }
        #expect(try state("R1") == .present && state("R3") == .present && state("R4") == .present)
        #expect(try state("R12") == .present)
        #expect(try state("R2") == .none && state("R9") == .none && state("R5") == .none && state("R11") == .none)
        #expect(try state("R8") == .unreadable && state("R10") == .unreadable)
        #expect(try state("R6") == .unknown && state("R7") == .unknown)
        #expect(try recording("R1", in: library).transcript == "Spoken ")
        #expect(try recording("R3", in: library).locale == "fr-CA")
        #expect(try recording("R4", in: library).transcript == "" && recording("R4", in: library).locale == "en-US")
        for id in ["R2", "R5", "R6", "R7", "R8", "R9", "R10", "R11"] {
            let served = try recording(id, in: library)
            #expect(served.transcript == nil && served.locale == nil, "\(id)")
        }
        #expect(try recording("R6", in: library).changed != nil && recording("R2", in: library).changed != nil)
    }

    // MARK: etag and revision

    @Test func aTranscriptThatAppearsLaterChangesTheEtagAndTheRevision() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.audio("a.m4a")
        let reader = fixture.reader()
        let before = try await reader.library()
        #expect(try recording("AAAA", in: before).transcriptState == .none)
        #expect(try await reader.revision() == before.revision)

        try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Late"]), age: 30)
        let after = try await reader.library()

        #expect(try recording("AAAA", in: after).transcriptState == .present)
        #expect(try recording("AAAA", in: after).etag != recording("AAAA", in: before).etag)
        #expect(after.revision != before.revision)
        #expect(try await reader.revision() == after.revision)
    }

    @Test func aTitleChangeAndAFolderMoveEachChangeTheEtagAndTheRevision() async throws {
        try fixture.folder(key: 1, uuid: "F1", name: "One")
        try fixture.folder(key: 2, uuid: "F2", name: "Two")
        try fixture.recording(key: 1, id: "AAAA", title: "Old", folder: 1, path: "a.m4a")
        try fixture.audio("a.m4a")
        try fixture.recording(key: 2, id: "BBBB", path: "b.m4a")
        try fixture.audio("b.m4a")
        let reader = fixture.reader()
        let start = try await reader.library()

        try fixture.update(1, "ZENCRYPTEDTITLE = ?", [.text("New")])
        let renamed = try await reader.library()
        #expect(try recording("AAAA", in: renamed).etag != recording("AAAA", in: start).etag)
        #expect(try recording("BBBB", in: renamed).etag == recording("BBBB", in: start).etag)
        #expect(renamed.revision != start.revision)

        try fixture.update(1, "ZFOLDER = ?", [.integer(2)])
        let moved = try await reader.library()
        #expect(try recording("AAAA", in: moved).folder == "F2")
        #expect(try recording("AAAA", in: moved).etag != recording("AAAA", in: renamed).etag)
        #expect(moved.revision != renamed.revision)

        try fixture.execute("UPDATE ZFOLDER SET ZENCRYPTEDNAME = 'Renamed', Z_OPT = 2 WHERE Z_PK = 2")
        let folderRenamed = try await reader.library()
        #expect(folderRenamed.revision != moved.revision)
        #expect(try recording("AAAA", in: folderRenamed).etag == recording("AAAA", in: moved).etag)
    }

    @Test func aRecordingMovedToRecentlyDeletedLeavesTheLibrary() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        let reader = fixture.reader()
        let before = try await reader.library()

        try fixture.update(1, "ZEVICTIONDATE = 700000000")
        let after = try await reader.library()

        #expect(before.recordings.count == 1 && after.recordings.isEmpty && after.revision != before.revision)
    }

    // MARK: Settling

    @Test func aFileModifiedWithinThreeSecondsIsUnknownUntilItHasSettled() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        let url = try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Soon"]), age: 0)
        let modified = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        let clock = Mutex(modified.addingTimeInterval(1))
        let reader = fixture.reader(now: { clock.withLock { $0 } })

        let early = try await reader.library()
        clock.withLock { $0 = modified.addingTimeInterval(2) }
        let stillEarly = try await reader.library()
        clock.withLock { $0 = modified.addingTimeInterval(3.5) }
        let settled = try await reader.library()

        #expect(try recording("AAAA", in: early).transcriptState == .unknown)
        #expect(stillEarly.revision == early.revision)
        #expect(try recording("AAAA", in: stillEarly).etag == recording("AAAA", in: early).etag)
        #expect(try recording("AAAA", in: settled).transcriptState == .present)
        #expect(settled.revision != early.revision)
        #expect(try await reader.revision() == settled.revision)
    }

    @Test func aFileThatCannotBeReadIsUnknownAndReadAgainAfterAMinute() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        let url = try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Later"]))
        let start = Date()
        let clock = Mutex(start)
        let decoded = Mutex(0)
        var reader = fixture.reader(now: { clock.withLock { $0 } })
        reader.afterDecode = { _ in decoded.withLock { $0 += 1 } }
        #expect(chmod(url.path, 0o000) == 0)
        defer { chmod(url.path, 0o600) }

        let failed = try await reader.library()
        #expect(try recording("AAAA", in: failed).transcriptState == .unknown)
        #expect(try await reader.revision() == failed.revision)

        #expect(chmod(url.path, 0o600) == 0)
        clock.withLock { $0 = start.addingTimeInterval(30) }
        let waiting = try await reader.library()
        #expect(try recording("AAAA", in: waiting).transcriptState == .unknown)
        #expect(waiting.revision == failed.revision && decoded.withLock { $0 } == 1)

        clock.withLock { $0 = start.addingTimeInterval(61) }
        let revision = try await reader.revision()
        #expect(revision != failed.revision)
        let retried = try await reader.library()
        #expect(try recording("AAAA", in: retried).transcript == "Later ")
        #expect(retried.revision == revision && decoded.withLock { $0 } == 2)
    }

    @Test func aFileThatChangesWhileItIsDecodedIsUnknownAndNothingOfItIsKept() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["First"]))
        let fixture = fixture
        var reader = fixture.reader()
        reader.afterDecode = { _ in
            _ = try? fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Second", "version"]), age: 30)
        }

        let during = try await reader.library()
        #expect(try recording("AAAA", in: during).transcriptState == .unknown)
        #expect(try recording("AAAA", in: during).transcript == nil)

        let after = try await fixture.reader().library()
        #expect(try recording("AAAA", in: after).transcript == "Second version ")
    }

    @Test func anUnchangedFileIsDecodedOnceAndAChangedOneAgain() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["One"]))
        let decoded = Mutex(0)
        var reader = fixture.reader()
        reader.afterDecode = { _ in decoded.withLock { $0 += 1 } }

        _ = try await reader.library()
        _ = try await reader.library()
        #expect(decoded.withLock { $0 } == 1)

        try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Two"]), age: 30)
        let changed = try await reader.library()
        #expect(decoded.withLock { $0 } == 2)
        #expect(try recording("AAAA", in: changed).transcript == "Two ")
    }

    // MARK: ZPATH

    @Test func aPathResolvesToAFileInsideTheRecordingsFolderOnly() async throws {
        let outside = try temporary.folder("Outside")
        let words = VoiceMemosFixture.transcript(["Inside"])
        try Data(VoiceMemosFixture.movie(.m4a, transcript: VoiceMemosFixture.transcript(["Outside"]))).write(
            to: outside.appending(path: "x.m4a"))
        try fixture.audio("plain.m4a", transcript: words)
        try fixture.audio("sub/nested.m4a", transcript: words)
        try fixture.audio("absolute.m4a", transcript: words)
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appending(path: "link.m4a"), withDestinationURL: outside.appending(path: "x.m4a"))
        let paths = [
            "plain.m4a", "sub/nested.m4a", "/Users/someone/elsewhere/absolute.m4a", "../Outside/x.m4a",
            "sub/../../Outside/x.m4a", "link.m4a", "sub", ".",
        ]
        for (index, path) in paths.enumerated() {
            try fixture.recording(key: Int64(index + 1), id: "P\(index + 1)", path: path)
        }

        let library = try await fixture.reader().library()

        func state(_ id: String) throws -> VoiceMemosTranscriptState { try recording(id, in: library).transcriptState }
        #expect(try state("P1") == .present && state("P2") == .present && state("P3") == .present)
        #expect(try state("P4") == .unknown && state("P5") == .unknown && state("P6") == .unknown)
        #expect(try state("P7") == .unknown && state("P8") == .unknown)
        #expect(library.recordings.allSatisfy { $0.transcript != "Outside " })
    }

    // MARK: Duplicates

    @Test func twoLiveRowsWithTheSameIdAreServedOnceTheOneWithASettledFileThenTheHighestKey() async throws {
        try fixture.recording(key: 1, id: "dup1", title: "Settled", path: "settled.m4a")
        try fixture.recording(key: 2, id: "DUP1", title: "Missing", path: "missing.m4a")
        try fixture.audio("settled.m4a", transcript: VoiceMemosFixture.transcript(["Here"]))
        try fixture.recording(key: 3, id: "dup2", title: "Low", path: "a.m4a")
        try fixture.recording(key: 4, id: "DUP2", title: "High", path: "b.m4a")
        try fixture.audio("a.m4a")
        try fixture.audio("b.m4a")
        try fixture.recording(key: 5, id: "dup3", title: "Old", path: "c.m4a")
        try fixture.recording(key: 6, id: "dup3", title: "Newer", path: "d.m4a", asset: true)

        let library = try await fixture.reader().library()

        #expect(library.recordings.map(\.id) == ["DUP1", "DUP2", "DUP3"])
        #expect(library.recordings.map(\.title) == ["Settled", "High", "Newer"])
    }

    // MARK: Unavailable

    private func reason(_ call: () async throws(Unavailable) -> some Any) async -> Unavailable.Reason? {
        do {
            _ = try await call()
            return nil
        } catch {
            return error.reason
        }
    }

    @Test func aMissingFolderOrDatabaseIsStoreMissing() async throws {
        let messages = AvailabilityMessages(programName: "Test Bridge")
        let nowhere = VoiceMemosReader(
            folder: temporary.url.appending(path: "Nowhere"), messages: messages, allowed: { true })
        let empty = VoiceMemosReader(folder: try temporary.folder("Empty"), messages: messages, allowed: { true })

        for reader in [nowhere, empty] {
            #expect(await reason { () async throws(Unavailable) in try await reader.library() } == .storeMissing)
            #expect(await reason { () async throws(Unavailable) in try await reader.revision() } == .storeMissing)
        }
    }

    @Test func aDatabaseThatCannotBeReadIsFullDiskAccess() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        #expect(chmod(fixture.database.path, 0o000) == 0)
        defer { chmod(fixture.database.path, 0o600) }

        let reader = fixture.reader()
        #expect(await reason { () async throws(Unavailable) in try await reader.revision() } == .fullDiskAccess)
    }

    @Test func aShapeTheBridgeDoesNotKnowIsStoreShapeNeverAnEmptyLibrary() async throws {
        let notADatabase = try TemporaryFolder()
        try Data("not a database".utf8).write(to: try notADatabase.folder("R").appending(path: "CloudRecordings.db"))
        var readers = [
            VoiceMemosReader(
                folder: notADatabase.url.appending(path: "R"), messages: AvailabilityMessages(programName: "Test"),
                allowed: { true })
        ]
        var keep: [TemporaryFolder] = []
        for statement in [
            "DROP TABLE Z_PRIMARYKEY",
            "DELETE FROM Z_PRIMARYKEY WHERE Z_NAME = 'CloudRecording'",
            "DELETE FROM Z_PRIMARYKEY WHERE Z_NAME = 'Folder'",
            "ALTER TABLE ZCLOUDRECORDING DROP COLUMN ZUNIQUEID",
            "ALTER TABLE ZCLOUDRECORDING DROP COLUMN ZPATH",
            "ALTER TABLE ZFOLDER DROP COLUMN ZUUID",
            "DROP TABLE ZFOLDER",
        ] {
            let other = try TemporaryFolder()
            let broken = try VoiceMemosFixture(in: other)
            try broken.execute(statement)
            keep.append(other)
            readers.append(broken.reader())
        }

        for reader in readers {
            #expect(await reason { () async throws(Unavailable) in try await reader.library() } == .storeShape)
            #expect(await reason { () async throws(Unavailable) in try await reader.revision() } == .storeShape)
        }
        #expect(keep.count == 7)
    }

    // MARK: The re-read rule

    @Test func aLockedDatabaseIsStoreBusyAndRetryable() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.execute("PRAGMA journal_mode=DELETE; BEGIN EXCLUSIVE;")

        let reader = fixture.reader(busyTimeout: .milliseconds(50))
        do {
            _ = try await reader.library()
            Issue.record("a locked database was read")
        } catch {
            #expect(error.reason == .storeBusy && error.retry)
        }
        try fixture.execute("ROLLBACK;")
        #expect(try await reader.library().recordings.count == 1)
    }

    @Test func aDatabaseThatChangesWhileItIsReadIsReadAgainAndThenGivesUp() async throws {
        try fixture.recording(key: 1, id: "AAAA", title: "Before", path: "a.m4a")
        let fixture = fixture
        let reads = Mutex(0)
        var reader = fixture.reader()
        reader.afterRead = {
            if reads.withLock({ value in
                value += 1
                return value
            }) == 1 {
                try? fixture.update(1, "ZENCRYPTEDTITLE = 'After'")
            }
        }

        let library = try await reader.library()
        #expect(library.recordings.map(\.title) == ["After"])
        #expect(reads.withLock { $0 } == 2)

        let busy = Mutex(0)
        var restless = fixture.reader()
        restless.afterRead = {
            let value = busy.withLock { value in
                value += 1
                return value
            }
            try? fixture.update(1, "ZENCRYPTEDTITLE = ?", [.text("Change \(value)")])
        }
        do {
            _ = try await restless.library()
            Issue.record("a library that kept changing was served")
        } catch {
            #expect(error.reason == .storeBusy && error.retry)
        }
        #expect(busy.withLock { $0 } == 3)
    }

    @Test func aFileThatChangesNeverMakesTheLibraryReadAgain() async throws {
        try fixture.recording(key: 1, id: "AAAA", path: "a.m4a")
        try fixture.audio("a.m4a")
        let fixture = fixture
        let reads = Mutex(0)
        var reader = fixture.reader()
        reader.afterRead = {
            reads.withLock { $0 += 1 }
            _ = try? fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Changed"]), age: 1)
        }

        _ = try await reader.library()

        #expect(reads.withLock { $0 } == 1)
    }
}
