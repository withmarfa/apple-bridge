import AppleBridgeControl
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct NotesReaderTests {
    let temporary: TemporaryFolder
    let fixture: NotesFixture
    let reader: NotesReader

    init() throws {
        temporary = try TemporaryFolder()
        fixture = try NotesFixture(in: temporary)
        reader = fixture.reader()
    }

    private func note(_ id: String, in library: NotesLibrary) throws -> NotesNote {
        try #require(library.notes.first { $0.id == id }, "no note \(id)")
    }

    private func reason(_ body: () async throws -> Void) async -> Unavailable.Reason? {
        do {
            try await body()
            return nil
        } catch {
            return (error as? Unavailable)?.reason
        }
    }

    // MARK: Decoding

    @Test func aNoteIsDecodedToItsTitleAndMarkdown() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Groceries", pinned: true,
            runs: [
                Run("Groceries\n", style: 0),
                Run("Plain "), Run("bold", weight: 1), Run(" and "), Run("italic", weight: 2), Run(" "),
                Run("a link", link: "https://example.com"), Run("\n"),
                Run("Section\n", style: 1),
                Run("Milk\n", style: 103, checked: true),
                Run("Eggs\n", style: 103, checked: false),
                Run("First\n", style: 102),
                Run("Second\n", style: 102),
                Run("Dot\n", style: 100),
                Run("let x = 1\n", style: 4),
                Run("Tag "), .attachment("HASHTAG-1", Run.hashtag), Run(" and "), .attachment("LINK-1", Run.noteLink),
                Run("\n"),
                .attachment("TABLE-1", "com.apple.notes.table"), Run("\n"),
                Run("Last line"),
            ])
        try fixture.inline(id: "HASHTAG-1", in: key, type: Run.hashtag, text: "#groceries")
        try fixture.inline(
            id: "LINK-1", in: key, type: Run.noteLink, text: "Other note",
            token: "applenotes:note/0e5a3c7d-1111-4b4b-8c8c-000000000001?ownerIdentifier=_abc")
        try fixture.table(id: "TABLE-1", in: key, cells: [["Item", "Qty"], ["Milk", "1"]])

        let library = try await reader.library()
        let note = try note("NOTE-1", in: library)

        #expect(note.title == "Groceries")
        #expect(note.pinned && !note.locked && !note.shared)
        #expect(note.account == NotesFixture.account)
        #expect(note.folder == NotesFixture.defaultFolder)
        #expect(note.unreadable.isEmpty)
        let body = try #require(note.body)
        #expect(!body.contains("Groceries\n"))
        #expect(body.hasPrefix("Plain **bold** and *italic* [a link](https://example.com)"))
        #expect(body.contains("- [x] Milk"))
        #expect(body.contains("- [ ] Eggs"))
        #expect(body.contains("1. First"))
        #expect(body.contains("2. Second"))
        #expect(body.contains("| Item | Qty |"))
        #expect(body.contains("| Milk | 1 |"))
        #expect(body.hasSuffix("Last line"))
        #expect(note.tags == ["groceries"])
        #expect(note.links == ["0E5A3C7D-1111-4B4B-8C8C-000000000001"])
        #expect(note.created == ReminderDecoding.instant(700_000_000))
        #expect(note.modified == ReminderDecoding.instant(800_000_000))
        #expect(!note.etag.isEmpty)
    }

    @Test func aNoteWithNoTextRowIsServedWithoutABodyAndSaysSo() async throws {
        try fixture.note(id: "NOTE-NONE", title: "No body yet")
        try fixture.note(id: "NOTE-BAD", title: "Broken", data: Data([1, 2, 3]))
        try fixture.note(id: "NOTE-OK", title: "Fine", runs: [Run("Fine\n", style: 0), Run("Text")])

        let library = try await reader.library()

        for id in ["NOTE-NONE", "NOTE-BAD"] {
            let note = try note(id, in: library)
            #expect(note.body == nil)
            #expect(note.unreadable == [.body])
        }
        let fine = try note("NOTE-OK", in: library)
        #expect(fine.body == "Text")
        #expect(fine.unreadable.isEmpty)
    }

    @Test func aNoteWhoseFirstParagraphIsAnAttachmentKeepsThatParagraph() async throws {
        let key = try fixture.note(
            id: "NOTE-IMG", title: "Photo note", runs: [.attachment("IMG-1", "public.jpeg"), Run("\nCaption")])
        try fixture.media(id: "IMG-1", in: key, contents: Data("jpeg".utf8))

        let note = try note("NOTE-IMG", in: try await reader.settledLibrary())

        #expect(try #require(note.body).contains("Caption"))
    }

    @Test func theTitleIsTheNotesFirstLineAndTheBodyLeavesItOut() async throws {
        try fixture.note(id: "NOTE-1", title: "Only a title", runs: [Run("Only a title")])

        let note = try note("NOTE-1", in: try await reader.library())

        #expect(note.title == "Only a title")
        #expect(note.body == "")
    }

    @Test func entityNumbersAreLookedUpByNameNotAssumed() async throws {
        let moved = try NotesFixture(in: temporary, numbers: .moved)
        try moved.note(id: "NOTE-1", title: "Moved", runs: [Run("Moved\n", style: 0), Run("Body")])
        try fixture.note(id: "NOTE-1", title: "Moved", runs: [Run("Moved\n", style: 0), Run("Body")])

        let library = try await moved.reader().library()
        let normal = try await reader.library()

        #expect(library.notes.map(\.body) == ["Body"])
        #expect(library.notes.map(\.etag) == normal.notes.map(\.etag))
        #expect(library.folders == normal.folders)
    }

    // MARK: Accounts and folders

    @Test func accountsAndFoldersAreServedAndRecentlyDeletedIsNot() async throws {
        let recipes = try fixture.folder(id: "FOLDER-RECIPES", name: "Recipes")
        try fixture.folder(id: "FOLDER-DESSERTS", name: "Desserts", parent: recipes)
        try fixture.folder(id: "FOLDER-GONE", name: "Gone", deleted: true)
        try fixture.folder(id: "FOLDER-SMART", name: "Smart", type: 3)
        try fixture.row(
            "UPDATE ZICCLOUDSYNCINGOBJECT SET ZSMARTFOLDERQUERYJSON = '{\"tags\":[\"x\"]}' WHERE ZIDENTIFIER = 'FOLDER-SMART'"
        )

        let library = try await reader.library()

        #expect(
            library.accounts == [
                NotesAccount(id: NotesFixture.account, kind: .icloud, type: 1, name: "iCloud", active: true)
            ])
        #expect(library.folders.map(\.id) == ["DefaultFolder-CloudKit", "FOLDER-DESSERTS", "FOLDER-RECIPES"])
        let desserts = try #require(library.folders.first { $0.id == "FOLDER-DESSERTS" })
        #expect(desserts.parent == "FOLDER-RECIPES" && desserts.account == NotesFixture.account && !desserts.shared)
        #expect(try await reader.accounts() == library.accounts)
    }

    @Test func notesInRecentlyDeletedOrMarkedForDeletionAreNotServed() async throws {
        let trashed = try fixture.folder(id: "FOLDER-IN-TRASH", name: "Child of trash", parent: 3)
        try fixture.note(id: "NOTE-LIVE", title: "Live", runs: [Run("Live")])
        try fixture.note(id: "NOTE-TRASHED", title: "Trashed", in: 3, runs: [Run("Trashed")])
        try fixture.note(id: "NOTE-IN-CHILD", title: "In a child of trash", in: trashed, runs: [Run("Child")])
        try fixture.note(id: "NOTE-PURGED", title: "Marked", deleted: true, runs: [Run("Marked")])

        let library = try await reader.library()

        #expect(library.notes.map(\.id) == ["NOTE-LIVE"])
        #expect(!library.folders.contains { $0.id == NotesFixture.trash || $0.id == "FOLDER-IN-TRASH" })
    }

    // MARK: Sharing

    @Test(arguments: NotesFixture.Signal.allCases)
    func aNoteWithAnySignOfSharingIsSharedAndItsSiblingIsNot(signal: NotesFixture.Signal) async throws {
        let shared = try fixture.note(id: "NOTE-SHARED", title: "Shared", runs: [Run("Shared")])
        try fixture.note(id: "NOTE-OWN", title: "Own", runs: [Run("Own")])
        try fixture.share(note: shared, with: signal)

        let library = try await reader.library()

        #expect(try note("NOTE-SHARED", in: library).shared)
        #expect(try !note("NOTE-OWN", in: library).shared)
        #expect(library.folders.allSatisfy { !$0.shared })
    }

    @Test(arguments: NotesFixture.Signal.allCases)
    func aFolderWithAnySignOfSharingSharesItsSubfoldersAndNotes(signal: NotesFixture.Signal) async throws {
        let top = try fixture.folder(id: "FOLDER-TOP", name: "Top")
        let child = try fixture.folder(id: "FOLDER-CHILD", name: "Child", parent: top)
        let grandchild = try fixture.folder(id: "FOLDER-GRANDCHILD", name: "Grandchild", parent: child)
        try fixture.folder(id: "FOLDER-OTHER", name: "Other")
        try fixture.note(id: "NOTE-DEEP", title: "Deep", in: grandchild, runs: [Run("Deep")])
        try fixture.note(id: "NOTE-OTHER", title: "Elsewhere", runs: [Run("Elsewhere")])
        try fixture.share(folder: top, with: signal)

        let library = try await reader.library()

        let shared = Set(library.folders.filter(\.shared).map(\.id))
        #expect(shared == ["FOLDER-TOP", "FOLDER-CHILD", "FOLDER-GRANDCHILD"])
        #expect(try note("NOTE-DEEP", in: library).shared)
        #expect(try !note("NOTE-OTHER", in: library).shared)
    }

    @Test func aSharedNoteChangesTheLibrarysRevision() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        let before = try await reader.revision()

        try fixture.share(note: key, with: .participantRow)

        #expect(try await reader.revision() != before)
    }

    @Test func aSharingTableWithRowsThatNameNoObjectIsAShapeTheBridgeRefuses() async throws {
        try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        try fixture.execute("CREATE TABLE ZICSHAREDETAIL (Z_PK INTEGER PRIMARY KEY, ZNAME VARCHAR)")
        #expect(try await reader.library().notes.count == 1)

        try fixture.execute("INSERT INTO ZICSHAREDETAIL (ZNAME) VALUES ('x')")

        #expect(await reason { _ = try await reader.library() } == .storeShape)
    }

    @Test func aSharingColumnTheBridgeHasNotSeenAlsoCountsAsSharing() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        try fixture.note(id: "NOTE-2", title: "Other", runs: [Run("Other")])
        try fixture.execute("ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZCOLLABORATORTOKEN VARCHAR")
        #expect(try await reader.library().notes.allSatisfy { !$0.shared })

        try fixture.row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZCOLLABORATORTOKEN = 'x' WHERE Z_PK = ?", [.integer(key)])

        let library = try await reader.library()
        #expect(try note("NOTE-1", in: library).shared)
        #expect(try !note("NOTE-2", in: library).shared)
    }

    // MARK: Folders whose ancestry isn't read

    @Test func aFolderWhoseParentRowIsNotReadIsSharedAndSoAreItsSubfoldersAndNotes() async throws {
        let orphan = try fixture.folder(id: "FOLDER-ORPHAN", name: "Orphan", parent: 9999)
        let child = try fixture.folder(id: "FOLDER-CHILD", name: "Child", parent: orphan)
        try fixture.folder(id: "FOLDER-OTHER", name: "Other")
        try fixture.note(id: "NOTE-DEEP", title: "Deep", in: child, runs: [Run("Deep")])
        try fixture.note(id: "NOTE-OTHER", title: "Elsewhere", runs: [Run("Elsewhere")])

        let library = try await reader.library()

        #expect(Set(library.folders.filter(\.shared).map(\.id)) == ["FOLDER-ORPHAN", "FOLDER-CHILD"])
        #expect(try #require(library.folders.first { $0.id == "FOLDER-ORPHAN" }).parent == nil)
        #expect(try #require(library.folders.first { $0.id == "FOLDER-CHILD" }).parent == "FOLDER-ORPHAN")
        #expect(try note("NOTE-DEEP", in: library).shared)
        #expect(try !note("NOTE-OTHER", in: library).shared)
    }

    @Test func aFolderWhoseParentIsNotServedHasNoParentAndIsShared() async throws {
        let gone = try fixture.folder(id: "FOLDER-GONE", name: "Gone", deleted: true)
        let child = try fixture.folder(id: "FOLDER-CHILD", name: "Child", parent: gone)
        let grandchild = try fixture.folder(id: "FOLDER-GRANDCHILD", name: "Grandchild", parent: child)
        try fixture.note(id: "NOTE-DEEP", title: "Deep", in: grandchild, runs: [Run("Deep")])

        let library = try await reader.library()

        #expect(!library.folders.contains { $0.id == "FOLDER-GONE" })
        let served = Dictionary(uniqueKeysWithValues: library.folders.map { ($0.id, $0) })
        #expect(served["FOLDER-CHILD"]?.parent == nil && served["FOLDER-CHILD"]?.shared == true)
        #expect(served["FOLDER-GRANDCHILD"]?.parent == "FOLDER-CHILD" && served["FOLDER-GRANDCHILD"]?.shared == true)
        #expect(try note("NOTE-DEEP", in: library).shared)
    }

    // MARK: Share names and rows with no reference

    @Test func aSharingNameThatHoldsSharAndNotShareCountsToo() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        try fixture.note(id: "NOTE-2", title: "Other", runs: [Run("Other")])
        try fixture.execute("ALTER TABLE ZICCLOUDSYNCINGOBJECT ADD COLUMN ZSHARINGTOKEN VARCHAR")
        #expect(try await reader.library().notes.allSatisfy { !$0.shared })

        try fixture.row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZSHARINGTOKEN = 'x' WHERE Z_PK = ?", [.integer(key)])

        let library = try await reader.library()
        #expect(try note("NOTE-1", in: library).shared)
        #expect(try !note("NOTE-2", in: library).shared)
    }

    @Test func aTableWhoseNameHoldsSharAndNotShareCountsToo() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        try fixture.note(id: "NOTE-2", title: "Other", runs: [Run("Other")])
        try fixture.execute("CREATE TABLE ZICSHARINGRECORD (Z_PK INTEGER PRIMARY KEY, ZNOTE INTEGER)")
        #expect(try await reader.library().notes.allSatisfy { !$0.shared })

        try fixture.execute("INSERT INTO ZICSHARINGRECORD (ZNOTE) VALUES (\(key))")

        let library = try await reader.library()
        #expect(try note("NOTE-1", in: library).shared)
        #expect(try !note("NOTE-2", in: library).shared)
    }

    @Test(arguments: ["ZICNOTEPARTICIPANT", "ZICINVITATION"])
    func aSharingRowThatNamesNoObjectIsAShapeTheBridgeRefuses(table: String) async throws {
        try fixture.note(id: "NOTE-1", title: "Note", runs: [Run("Note")])
        let reference = table == "ZICINVITATION" ? "ZROOTOBJECT" : "ZNOTE"
        // A row that names an object that is not there is not a row that names none.
        try fixture.execute("INSERT INTO \(table) (\(reference)) VALUES (987654)")
        #expect(try await reader.library().notes.count == 1)

        try fixture.execute("INSERT INTO \(table) (\(reference)) VALUES (NULL)")

        #expect(await reason { _ = try await reader.library() } == .storeShape)
        #expect(await reason { _ = try await reader.revision() } == .storeShape)
    }

    // MARK: Locked notes

    @Test func aLockedNoteIsServedWithItsTitleAndNoBody() async throws {
        let key = try fixture.note(
            id: "NOTE-LOCKED", title: "Secret plans", locked: true, data: Data([9, 9, 9]))
        try fixture.media(id: "SECRET-IMG", in: key, contents: Data("secret".utf8))
        let decoded = Mutex<[String]>([])
        var reader = reader
        reader.decoded = { id in decoded.withLock { $0.append(id) } }

        let library = try await reader.settledLibrary()
        let note = try note("NOTE-LOCKED", in: library)

        #expect(note.locked && note.title == "Secret plans")
        #expect(note.body == nil && note.tags.isEmpty && note.links.isEmpty)
        #expect(note.unreadable.isEmpty)
        #expect(library.attachments.isEmpty)
        #expect(decoded.withLock { $0 }.isEmpty)
        #expect(try await reader.file(id: "SECRET-IMG", offset: 0, length: 10) == .missing)
    }

    // MARK: Attachments

    private static let photo = Data((0..<40).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    @Test func anAttachmentIsListedWithItsFileNameTypeSizeAndHash() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "With files",
            runs: [
                Run("With files\n", style: 0), .attachment("IMG-1", "public.jpeg"),
                .attachment("DRAW-1", "com.apple.drawing.2"),
            ])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        try fixture.drawing(id: "DRAW-1", in: key, contents: Data("png".utf8))
        try fixture.note(id: "NOTE-2", title: "Without", runs: [Run("Without")])

        let library = try await reader.settledLibrary()

        let photo = try #require(library.attachments.first { $0.id == "IMG-1" })
        #expect(photo.note == "NOTE-1" && photo.name == "photo.jpg" && photo.mimeType == "image/jpeg")
        #expect(photo.size == 40)
        #expect(photo.sha256 == SHA256.hash(data: Self.photo).map { String(format: "%02x", $0) }.joined())
        let drawing = try #require(library.attachments.first { $0.id == "DRAW-1" })
        #expect(drawing.name == "FallbackImage.png" && drawing.mimeType == "image/png" && drawing.size == 3)
        #expect(library.attachments.count == 2)
        #expect(try note("NOTE-1", in: library).unreadable.isEmpty)
    }

    @Test func anAttachmentWhoseFileIsMissingIsLeftOutAndTheNoteSaysSo() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Lost",
            runs: [
                Run("Lost\n", style: 0), .attachment("IMG-LOST", "public.jpeg"), .attachment("IMG-OK", "public.jpeg"),
            ])
        try fixture.media(id: "IMG-LOST", in: key, contents: Data(), write: false)
        try fixture.media(id: "IMG-OK", in: key, contents: Self.photo)

        let library = try await reader.settledLibrary()

        #expect(library.attachments.map(\.id) == ["IMG-OK"])
        #expect(try note("NOTE-1", in: library).unreadable == [.attachments])
    }

    @Test func aRangeOfAFileIsItsBytesAndTheEndIsShort() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Files", runs: [Run("Files\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)

        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 10) == .bytes(Self.photo.prefix(10)))
        #expect(try await reader.file(id: "IMG-1", offset: 30, length: 100) == .bytes(Self.photo.suffix(10)))
        #expect(try await reader.file(id: "IMG-1", offset: 40, length: 5) == .bytes(Data()))
        #expect(try await reader.file(id: "IMG-1", offset: 41, length: 5) == .beyondEnd)
        #expect(try await reader.file(id: "IMG-1", offset: -1, length: 5) == .beyondEnd)
        #expect(try await reader.file(id: "img-1", offset: 0, length: 4) == .bytes(Self.photo.prefix(4)))
        #expect(try await reader.file(id: "NOPE", offset: 0, length: 5) == .missing)
    }

    @Test func aFileOfANoteInRecentlyDeletedIsNotServed() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "Trashed", in: 3, runs: [Run("Trashed")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)

        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 5) == .missing)
    }

    @Test func aFileThatLeavesTheNotesFolderIsNotServed() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Linked", runs: [Run("Linked\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        let outside = temporary.url.appending(path: "outside.txt")
        try Data("outside".utf8).write(to: outside)
        try fixture.media(id: "IMG-1", in: key, contents: Data(), write: false)
        let link = fixture.root.appending(path: "Accounts/\(NotesFixture.account)/Media/MEDIA-IMG-1/GEN-1/photo.jpg")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 5) == .missing)
        let library = try await reader.settledLibrary()
        #expect(library.attachments.isEmpty)
        #expect(try note("NOTE-1", in: library).unreadable == [.attachments])
    }

    // MARK: Attachments the text names

    @Test func aNoteListsOnlyTheAttachmentsItsTextNamesInTheOrderOfTheText() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Two files",
            runs: [
                Run("Two files\n", style: 0), .attachment("IMG-B", "public.jpeg"), Run("\n"),
                .attachment("IMG-A", "public.jpeg"), Run("\n"), .attachment("DRAW-1", "com.apple.drawing.2"),
            ])
        try fixture.media(id: "IMG-A", in: key, contents: Self.photo)
        try fixture.media(id: "IMG-B", in: key, contents: Self.photo)
        try fixture.media(id: "IMG-REMOVED", in: key, contents: Data(), write: false)
        try fixture.drawing(id: "DRAW-1", in: key, contents: Data("png".utf8))

        let library = try await reader.settledLibrary()

        #expect(library.attachments.map(\.id) == ["IMG-B", "IMG-A", "DRAW-1"])
        #expect(library.attachments.last?.name == "FallbackImage.png")
        #expect(try note("NOTE-1", in: library).unreadable.isEmpty)
    }

    @Test func aNoteWhoseTextIsUnreadableListsEveryRowItHolds() async throws {
        let key = try fixture.note(id: "NOTE-BAD", title: "Broken", data: Data([1, 2, 3]))
        try fixture.media(id: "IMG-A", in: key, contents: Self.photo)
        try fixture.media(id: "IMG-B", in: key, contents: Self.photo)

        let library = try await reader.settledLibrary()

        #expect(Set(library.attachments.map(\.id)) == ["IMG-A", "IMG-B"])
        #expect(try note("NOTE-BAD", in: library).unreadable == [.body])
    }

    @Test func aFileIsServedOnlyForAnAttachmentTheLibraryLists() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "One file",
            runs: [Run("One file\n", style: 0), .attachment("IMG-LISTED", "public.jpeg")])
        try fixture.media(id: "IMG-LISTED", in: key, contents: Self.photo)
        try fixture.media(id: "IMG-REMOVED", in: key, contents: Self.photo)

        #expect(try await reader.file(id: "IMG-REMOVED", offset: 0, length: 4) == .missing)
        #expect(try await reader.file(id: "IMG-LISTED", offset: 0, length: 4) == .bytes(Self.photo.prefix(4)))
        let library = try await reader.settledLibrary()
        #expect(library.attachments.map(\.id) == ["IMG-LISTED"])
        #expect(try await reader.file(id: "IMG-REMOVED", offset: 0, length: 4) == .missing)
        #expect(try await reader.file(id: "IMG-LISTED", offset: 0, length: 4) == .bytes(Self.photo.prefix(4)))
    }

    @Test func everyRowOfANoteWhoseTextIsUnreadableIsServed() async throws {
        let key = try fixture.note(id: "NOTE-BAD", title: "Broken", data: Data([1, 2, 3]))
        try fixture.media(id: "IMG-A", in: key, contents: Self.photo)

        #expect(try await reader.file(id: "IMG-A", offset: 0, length: 4) == .bytes(Self.photo.prefix(4)))
    }

    // MARK: Files that arrive later

    @Test func aFileThatArrivesWithNoRowChangeMovesTheRevisionAndTheNotesEtag() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Late", runs: [Run("Late\n", style: 0), .attachment("IMG-LATE", "public.jpeg")])
        try fixture.media(id: "IMG-LATE", in: key, contents: Data(), write: false)
        let before = try await reader.settledLibrary()
        #expect(try note("NOTE-1", in: before).unreadable == [.attachments])
        #expect(try await reader.revision() == before.revision)
        #expect(try await reader.revision() == before.revision)

        try fixture.writeMedia(id: "IMG-LATE", contents: Self.photo)

        let moved = try await reader.revision()
        #expect(moved != before.revision)
        let after = try await reader.settledLibrary()
        #expect(after.revision == moved)
        #expect(after.attachments.map(\.id) == ["IMG-LATE"])
        #expect(try note("NOTE-1", in: after).unreadable.isEmpty)
        #expect(try note("NOTE-1", in: after).etag != (try note("NOTE-1", in: before)).etag)
        #expect(try await reader.revision() == after.revision)
    }

    @Test func theRevisionIsTheLibrarysBeforeAnyLibraryReadAndAfterARestart() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Late",
            runs: [
                Run("Late\n", style: 0), .attachment("IMG-LATE", "public.jpeg"), .attachment("IMG-OK", "public.jpeg"),
            ])
        try fixture.media(id: "IMG-LATE", in: key, contents: Data(), write: false)
        try fixture.media(id: "IMG-OK", in: key, contents: Self.photo)
        try fixture.media(id: "IMG-UNLISTED", in: key, contents: Data(), write: false)
        let before = try await reader.settledLibrary()

        let restarted = fixture.reader()
        let cold = try await restarted.revision()

        #expect(cold == before.revision)
        #expect(try await restarted.settledLibrary().revision == cold)
        #expect(try await restarted.revision() == cold)
    }

    @Test func aFileThatVanishesAfterBeingServedMovesTheRevision() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Gone", runs: [Run("Gone\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let before = try await reader.settledLibrary()

        try FileManager.default.removeItem(at: fixture.mediaFile(id: "IMG-1"))

        let moved = try await reader.revision()
        #expect(moved != before.revision)
        let after = try await reader.settledLibrary()
        #expect(after.revision == moved)
        #expect(after.attachments.isEmpty)
    }

    @Test func aFileReplacedInPlaceWithTheSameRowMovesTheRevision() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Swap", runs: [Run("Swap\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let before = try await reader.settledLibrary()

        try fixture.writeMedia(id: "IMG-1", contents: Self.photo + Data([9, 9]))

        let moved = try await reader.revision()
        #expect(moved != before.revision)
        let after = try await reader.settledLibrary()
        #expect(after.revision == moved)
        #expect(after.attachments.first?.size == Int64(Self.photo.count + 2))
    }

    // MARK: Hashing in the background

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private final class Gate: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let started = Mutex(0)
        func wait() {
            started.withLock { $0 += 1 }
            semaphore.wait()
        }
        func open() { semaphore.signal() }
        var hashes: Int { started.withLock { $0 } }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
    }

    @Test func aLibraryWhoseFilesAreStillBeingHashedIsBusyAndRetryable() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Photo", runs: [Run("Photo\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let gate = Gate()
        var reader = reader
        reader.willHash = { gate.wait() }

        let error = await #expect(throws: Unavailable.self) { _ = try await reader.library() }

        #expect(error?.reason == .storeBusy && error?.retry == true)
        try await eventually { gate.hashes == 1 }
        #expect(gate.hashes == 1)
        #expect(await self.reason { _ = try await reader.library() } == .storeBusy)
        #expect(gate.hashes == 1)

        gate.open()
        let library = try await reader.settledLibrary()
        #expect(library.attachments.map(\.sha256) == [Self.hex(Self.photo)])
        #expect(try await reader.library() == library)
        #expect(gate.hashes == 1)
    }

    @Test func aHashIsRemadeOnlyWhenTheFileChanges() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Photo", runs: [Run("Photo\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let count = Mutex(0)
        var reader = reader
        reader.willHash = { count.withLock { $0 += 1 } }
        _ = try await reader.settledLibrary()
        _ = try await reader.library()
        #expect(count.withLock { $0 } == 1)

        let longer = Self.photo + Data([1, 2, 3])
        try fixture.writeMedia(id: "IMG-1", contents: longer)

        let library = try await reader.settledLibrary()
        #expect(count.withLock { $0 } == 2)
        #expect(library.attachments.first?.size == Int64(longer.count))
        #expect(library.attachments.first?.sha256 == Self.hex(longer))
    }

    @Test func warmingHashesTheFilesBeforeAnyoneAsksForTheLibrary() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Photo", runs: [Run("Photo\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let count = Mutex(0)
        var reader = reader
        reader.willHash = { count.withLock { $0 += 1 } }

        reader.warm()
        try await eventually { count.withLock { $0 } == 1 }
        #expect(count.withLock { $0 } == 1)

        // The first read after the warm-up has no hash left to wait for.
        var library: NotesLibrary?
        for _ in 0..<80 where library == nil {
            library = try? await reader.library()
            if library == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        #expect(library?.attachments.count == 1)
        #expect(count.withLock { $0 } == 1)
    }

    @Test func aFileThatChangesWhileItIsHashedCostsItsNoteAndNotTheLibrary() async throws {
        let churning = try fixture.note(
            id: "NOTE-CHURN", title: "Churn", runs: [Run("Churn\n", style: 0), .attachment("IMG-CHURN", "public.jpeg")])
        try fixture.media(id: "IMG-CHURN", in: churning, contents: Self.photo)
        let stable = try fixture.note(
            id: "NOTE-STABLE", title: "Stable", runs: [Run("Stable\n", style: 0), .attachment("IMG-OK", "public.jpeg")])
        try fixture.media(id: "IMG-OK", in: stable, contents: Self.photo)
        try fixture.note(id: "NOTE-PLAIN", title: "Plain", runs: [Run("Plain")])
        let grown = Mutex(Self.photo)
        let count = Mutex(0)
        var reader = fixture.reader(settle: .seconds(60))
        reader.willHash = { [fixture] in
            count.withLock { $0 += 1 }
            let next = grown.withLock { data -> Data in
                data.append(1)
                return data
            }
            try? fixture.writeMedia(id: "IMG-CHURN", contents: next)
        }

        let library = try await reader.settledLibrary()

        #expect(Set(library.attachments.map(\.id)) == ["IMG-OK"])
        #expect(try note("NOTE-CHURN", in: library).unreadable == [.attachments])
        #expect(try note("NOTE-STABLE", in: library).unreadable.isEmpty)
        #expect(try note("NOTE-PLAIN", in: library).unreadable.isEmpty)
        let hashed = count.withLock { $0 }
        for _ in 0..<5 {
            #expect(try await reader.library() == library)
        }
        #expect(count.withLock { $0 } == hashed)
        #expect(try await reader.revision() == library.revision)
    }

    @Test func aFileBeingHashedIsNotQueuedAgainWhenItChanges() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Photo", runs: [Run("Photo\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let gate = Gate()
        var reader = reader
        reader.willHash = { gate.wait() }

        #expect(await self.reason { _ = try await reader.library() } == .storeBusy)
        try await eventually { gate.hashes == 1 }
        try fixture.writeMedia(id: "IMG-1", contents: Self.photo + Data([1]))
        #expect(await self.reason { _ = try await reader.library() } == .storeBusy)
        try fixture.writeMedia(id: "IMG-1", contents: Self.photo + Data([1, 2]))
        #expect(await self.reason { _ = try await reader.library() } == .storeBusy)
        gate.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.hashes == 1)
        gate.open()
    }

    @Test func aFileModifiedJustNowIsNotHashedAndTheNoteSaysSoUntilItSettles() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Fresh", runs: [Run("Fresh\n", style: 0), .attachment("IMG-NEW", "public.jpeg")])
        try fixture.media(id: "IMG-NEW", in: key, contents: Self.photo, modified: Date())
        let count = Mutex(0)
        var reader = fixture.reader(settle: .seconds(60))
        reader.willHash = { count.withLock { $0 += 1 } }

        let fresh = try await reader.library()

        #expect(fresh.attachments.isEmpty)
        #expect(try note("NOTE-1", in: fresh).unreadable == [.attachments])
        #expect(try await reader.revision() == fresh.revision)
        #expect(count.withLock { $0 } == 0)

        try fixture.writeMedia(id: "IMG-NEW", contents: Self.photo)

        let moved = try await reader.revision()
        #expect(moved != fresh.revision)
        let settled = try await reader.settledLibrary()
        #expect(settled.attachments.map(\.id) == ["IMG-NEW"])
        #expect(try note("NOTE-1", in: settled).unreadable.isEmpty)
        #expect(settled.revision == moved)
        #expect(count.withLock { $0 } == 1)
    }

    // MARK: Ranges and the scan

    @Test func readingRangesOfAFileDoesNotRescanTheLibraryUntilTheStoreMoves() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Files", runs: [Run("Files\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        let scans = Mutex(0)
        var reader = reader
        reader.scanned = { scans.withLock { $0 += 1 } }

        for offset in stride(from: Int64(0), to: 40, by: 10) {
            let range = try await reader.file(id: "IMG-1", offset: offset, length: 10)
            #expect(range == .bytes(Self.photo.dropFirst(Int(offset)).prefix(10)))
        }
        #expect(scans.withLock { $0 } == 1)

        try fixture.note(id: "NOTE-2", title: "More", runs: [Run("More")])
        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 10) == .bytes(Self.photo.prefix(10)))
        #expect(scans.withLock { $0 } == 2)
    }

    @Test func aNoteLockedAfterItsFileWasServedIsNotServedAgain() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Files", runs: [Run("Files\n", style: 0), .attachment("IMG-1", "public.jpeg")])
        try fixture.media(id: "IMG-1", in: key, contents: Self.photo)
        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 4) == .bytes(Self.photo.prefix(4)))

        try fixture.row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED = 1 WHERE Z_PK = ?", [.integer(key)])

        #expect(try await reader.file(id: "IMG-1", offset: 0, length: 4) == .missing)
    }

    // MARK: Revision and the cache

    @Test func theRevisionChangesWhenANoteIsAddedEditedMovedOrPurged() async throws {
        let recipes = try fixture.folder(id: "FOLDER-RECIPES", name: "Recipes")
        let key = try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), Run("Body")])
        var seen = [try await reader.revision()]
        func changed() async throws -> Bool {
            let now = try await reader.revision()
            defer { seen.append(now) }
            return !seen.contains(now)
        }

        #expect(try await reader.revision() == seen[0])
        try fixture.note(id: "NOTE-2", title: "Two", runs: [Run("Two")])
        #expect(try await changed())
        try fixture.edit(key, modified: 810_000_000, runs: [Run("One\n", style: 0), Run("Edited body")])
        #expect(try await changed())
        try fixture.move(key, to: recipes)
        #expect(try await changed())
        try fixture.purge(key)
        #expect(try await changed())
    }

    @Test func theRevisionIgnoresWhatTheLibraryDoesNotServe() async throws {
        let before = try await reader.revision()
        try fixture.note(id: "NOTE-TRASHED", title: "Trashed", in: 3, runs: [Run("Trashed")])
        try fixture.note(id: "NOTE-MARKED", title: "Marked", deleted: true, runs: [Run("Marked")])
        #expect(try await reader.revision() == before)

        try fixture.note(id: "NOTE-LIVE", title: "Live", runs: [Run("Live")])
        #expect(try await reader.revision() != before)
    }

    @Test func theLibraryCarriesTheRevisionTheCheapReadGives() async throws {
        try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])

        let library = try await reader.library()

        #expect(library.revision == (try await reader.revision()))
    }

    @Test func theRevisionDecodesNoNoteAndAnUnchangedNoteIsDecodedOnce() async throws {
        let one = try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One\n", style: 0), Run("First")])
        try fixture.note(id: "NOTE-2", title: "Two", runs: [Run("Two\n", style: 0), Run("Second")])
        let decoded = Mutex<[String]>([])
        var reader = reader
        reader.decoded = { id in decoded.withLock { $0.append(id) } }

        _ = try await reader.revision()
        #expect(decoded.withLock { $0 }.isEmpty)

        let first = try await reader.library()
        #expect(decoded.withLock { $0.sorted() } == ["NOTE-1", "NOTE-2"])

        let again = try await reader.library()
        #expect(decoded.withLock { $0.count } == 2)
        #expect(again == first)

        try fixture.edit(one, modified: 810_000_000, runs: [Run("One\n", style: 0), Run("Changed")])
        let edited = try await reader.library()
        #expect(decoded.withLock { $0.sorted() } == ["NOTE-1", "NOTE-1", "NOTE-2"])
        #expect(try note("NOTE-1", in: edited).body == "Changed")
        #expect(try note("NOTE-1", in: edited).etag != (try note("NOTE-1", in: first)).etag)
        #expect(try note("NOTE-2", in: edited) == (try note("NOTE-2", in: first)))
    }

    @Test func anEditOfATableOrAnAttachmentChangesTheNotesEtag() async throws {
        let key = try fixture.note(
            id: "NOTE-1", title: "Table",
            runs: [Run("Table\n", style: 0), .attachment("TABLE-1", "com.apple.notes.table")])
        try fixture.table(id: "TABLE-1", in: key, cells: [["A", "B"], ["1", "2"]])
        let before = try note("NOTE-1", in: try await reader.library())

        try fixture.row(
            "UPDATE ZICCLOUDSYNCINGOBJECT SET ZMERGEABLEDATA1 = ? WHERE ZIDENTIFIER = 'TABLE-1'",
            [.blob(tableData([["A", "B"], ["1", "changed and longer"]]))])

        let after = try note("NOTE-1", in: try await reader.library())
        #expect(after.etag != before.etag)
        #expect(try #require(after.body).contains("changed and longer"))
    }

    @Test func aLibraryThatKeepsChangingWhileItIsReadIsBusyNotAShorterOne() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])
        let counter = Mutex(0)
        let writer = fixture
        var reader = reader
        reader.afterRead = {
            let step = counter.withLock { value -> Int in
                value += 1
                return value
            }
            try? writer.edit(key, modified: 810_000_000 + Double(step))
        }

        #expect(await self.reason { _ = try await reader.library() } == .storeBusy)
        #expect(counter.withLock { $0 } == NotesReader.attempts)
    }

    // MARK: Unavailable and empty

    @Test func aStoreWithAnAccountAndNoNotesIsEmptyNotUnavailable() async throws {
        let library = try await reader.library()

        #expect(library.notes.isEmpty && library.attachments.isEmpty)
        #expect(library.accounts.count == 1)
        #expect(library.folders.map(\.id) == [NotesFixture.defaultFolder])
    }

    @Test func aMissingFolderOrDatabaseIsStoreMissing() async throws {
        let none = NotesReader(
            folder: temporary.url.appending(path: "Nowhere", directoryHint: .isDirectory),
            messages: AvailabilityMessages(programName: "Test Bridge"), allowed: { true })
        #expect(await reason { _ = try await none.library() } == .storeMissing)
        #expect(await reason { _ = try await none.revision() } == .storeMissing)
        #expect(await reason { _ = try await none.accounts() } == .storeMissing)

        let emptyFolder = NotesReader(
            folder: try temporary.folder("Empty"), messages: AvailabilityMessages(programName: "Test Bridge"),
            allowed: { true })
        #expect(await reason { _ = try await emptyFolder.library() } == .storeMissing)
    }

    @Test func aFolderOrDatabaseTheBridgeMayNotReadIsFullDiskAccess() async throws {
        try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])
        let database = fixture.database.path
        #expect(chmod(database, 0o000) == 0)
        defer { chmod(database, 0o600) }
        #expect(await reason { _ = try await reader.library() } == .fullDiskAccess)

        chmod(database, 0o600)
        let folder = fixture.root.path
        #expect(chmod(folder, 0o000) == 0)
        defer { chmod(folder, 0o700) }
        #expect(await reason { _ = try await reader.library() } == .fullDiskAccess)
    }

    @Test func aDatabaseThatIsNotNotesIsStoreShape() async throws {
        let folder = try temporary.folder("Other")
        try Data("not a database at all, only some text".utf8).write(to: folder.appending(path: "NoteStore.sqlite"))
        let other = NotesReader(
            folder: folder, messages: AvailabilityMessages(programName: "Test Bridge"), allowed: { true })
        #expect(await reason { _ = try await other.library() } == .storeShape)

        try fixture.execute("DROP TABLE ZICNOTEDATA")
        #expect(await reason { _ = try await reader.library() } == .storeShape)
    }

    @Test func aStoreWithoutAnActiveAccountIsNoAccount() async throws {
        try fixture.row("UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION = 1 WHERE Z_PK = 1")

        #expect(await reason { _ = try await reader.library() } == .noAccount)
        #expect(await reason { _ = try await reader.revision() } == .noAccount)
    }

    @Test func aDateOfTheWrongTypeIsStoreShapeNotAGuess() async throws {
        let key = try fixture.note(id: "NOTE-1", title: "One", runs: [Run("One")])
        try fixture.row(
            "UPDATE ZICCLOUDSYNCINGOBJECT SET ZMODIFICATIONDATE1 = 'yesterday' WHERE Z_PK = ?", [.integer(key)])

        #expect(await reason { _ = try await reader.library() } == .storeShape)
    }
}
