import AppleBridgeControl
import Foundation
import Testing

@testable import AppleBridge

// Reads this Mac's own Reminders store, Voice Memos library and Music library, so it runs only when asked and only
// from a terminal that has Full Disk Access and may control Music. It prints counts and kinds, never a name.
//
//     APPLE_BRIDGE_REAL_STORE=1 swift test --filter RealStoreTests
//
// `APPLE_BRIDGE_REAL_STORE_EXPECT` adds the counts to compare, such as
// `stores=4,lists=8,groups=3,smart=13,shared=1,activeAccounts=2,reminders=120,subtasks=4`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["APPLE_BRIDGE_REAL_STORE"] == "1"))
struct RealStoreTests {
    @Test func theListsReaderReadsTheRealStore() throws {
        let reader = RemindersReader(messages: AvailabilityMessages(programName: "the test runner"), allowed: { true })
        let files = try reader.storeFiles()
        let result = try reader.lists()

        let accountIDs = Set(result.accounts.map(\.id))
        let groupIDs = Set(result.lists.filter { $0.kind == .group }.map(\.id))
        #expect(accountIDs.count == result.accounts.count)
        #expect(Set(result.lists.map(\.id)).count == result.lists.count)
        #expect(result.lists.allSatisfy { $0.account.map(accountIDs.contains) ?? true })
        #expect(result.lists.allSatisfy { $0.group.map(groupIDs.contains) ?? true })
        #expect(result.lists.allSatisfy { ($0.kind == .smart) == ($0.smartType != nil) })

        let counts: [String: Int] = [
            "stores": files.count,
            "lists": result.lists.filter { $0.kind == .list }.count,
            "groups": groupIDs.count,
            "smart": result.lists.filter { $0.kind == .smart }.count,
            "shared": result.lists.filter(\.shared).count,
            "grouped": result.lists.filter { $0.group != nil }.count,
            "unnamed": result.lists.filter { $0.name == nil }.count,
            "accounts": result.accounts.count,
            "activeAccounts": result.accounts.filter(\.active).count,
            "icloudAccounts": result.accounts.filter { $0.kind == .icloud }.count,
            "listsWithoutAccount": result.lists.filter { $0.account == nil }.count,
        ]
        print("Real store:", counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        #expect(counts["activeAccounts", default: 0] >= 1)
        Self.compare(counts, among: ["stores", "lists", "groups", "smart", "shared", "grouped", "activeAccounts"])
    }

    @Test func theLibraryReaderReadsTheRealStore() throws {
        let reader = RemindersReader(messages: AvailabilityMessages(programName: "the test runner"), allowed: { true })
        let clock = ContinuousClock()
        let start = clock.now
        let library = try reader.library()
        let elapsed = clock.now - start

        let reminders = library.reminders
        let ids = Set(reminders.map(\.id))
        let lists = Dictionary(library.lists.map { ($0.list.id, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(ids.count == reminders.count)
        #expect(reminders.allSatisfy { lists[$0.list] != nil })
        #expect(reminders.allSatisfy { $0.parent.map(ids.contains) ?? true })
        let sectionIDs = library.lists.map { ($0.list.id, Set($0.sections.map(\.id))) }
        let sectionsByList = Dictionary(sectionIDs, uniquingKeysWith: { first, _ in first })
        let inTheirListsSections = reminders.allSatisfy { reminder in
            reminder.section.map { sectionsByList[reminder.list]?.contains($0) ?? false } ?? true
        }
        #expect(inTheirListsSections)
        #expect(reminders.allSatisfy { $0.completed == ($0.completionDate != nil) })
        #expect(reminders.allSatisfy { $0.changedAt != nil })

        // Two reads of a store nothing wrote to in between agree; Reminders may write between them.
        let warmStart = clock.now
        let again = try reader.library()
        let warmElapsed = clock.now - warmStart
        if again.stores == library.stores {
            #expect(again.reminders.map(\.etag) == reminders.map(\.etag))
            #expect(again.revision(timeZone: "UTC") == library.revision(timeZone: "UTC"))
        }
        if let any = reminders.first {
            #expect(try reader.reminder(any.id) == .live(try #require(again.reminders.first { $0.id == any.id })))
        }
        #expect(try reader.reminder(UUID().uuidString) == .absent)

        let shared = Set(library.lists.filter(\.list.shared).map(\.list.id))
        let alarms = reminders.flatMap(\.alarms)
        let attachments = reminders.flatMap(\.attachments)
        let pageBytes = reminders.map { Answer.encode($0).count }.reduce(0, +)
        var counts: [String: Int] = [
            "reminders": reminders.count,
            "open": reminders.filter { !$0.completed }.count,
            "subtasks": reminders.filter { $0.parent != nil }.count,
            "tagOccurrences": reminders.map(\.tags.count).reduce(0, +),
            "tagged": reminders.filter { !$0.tags.isEmpty }.count,
            "sections": library.lists.map(\.sections.count).reduce(0, +),
            "listsWithSections": library.lists.filter { !$0.sections.isEmpty }.count,
            "inASection": reminders.filter { $0.section != nil }.count,
            "inASharedList": reminders.filter { shared.contains($0.list) }.count,
            "listsWithReminders": Set(reminders.map(\.list)).count,
            "dueAllDay": reminders.filter { $0.due != nil && $0.due?.time == nil }.count,
            "dueFloating": reminders.filter { $0.due?.time != nil && $0.due?.timeZone == nil }.count,
            "dueZoned": reminders.filter { $0.due?.timeZone != nil }.count,
            "noDue": reminders.filter { $0.due == nil }.count,
            "start": reminders.filter { $0.start != nil }.count,
            "priority": reminders.filter { $0.priority != 0 }.count,
            "flagged": reminders.filter(\.flagged).count,
            "urgent": reminders.filter { $0.urgent == true }.count,
            "notes": reminders.filter { $0.notes != nil }.count,
            "urlField": reminders.filter { $0.urlSource == .field }.count,
            "urlAttachment": reminders.filter { $0.urlSource == .attachment }.count,
            "repeating": reminders.filter { $0.repeat != nil }.count,
            "earlyReminders": reminders.filter { !$0.earlyReminders.isEmpty }.count,
            "alarms": alarms.count,
            "alarmCopies": alarms.filter(\.copy).count,
            "attachments": attachments.count,
            "unreadableReminders": reminders.filter { !$0.unreadable.isEmpty }.count,
            "changedAfterCreation": reminders.filter { ($0.changedAt ?? "") > ($0.creationDate ?? "") }.count,
            "encodedKilobytes": pageBytes / 1024,
            "milliseconds": Int(elapsed / .milliseconds(1)),
            "warmMilliseconds": Int(warmElapsed / .milliseconds(1)),
        ]
        for kind in [ReminderAlarm.Kind.date, .interval, .location, .vehicle, .unreadable] {
            counts["alarms.\(kind.rawValue)"] = alarms.filter { $0.type == kind }.count
        }
        for kind in [ReminderAttachment.Kind.image, .audio, .file, .url, .unreadable] {
            counts["attachments.\(kind.rawValue)"] = attachments.filter { $0.kind == kind }.count
        }
        for part in [LibraryReminder.Part.alarms, .attachments, .earlyReminders, .repeat] {
            counts["unreadable.\(part.rawValue)"] = reminders.filter { $0.unreadable.contains(part) }.count
        }
        print(
            "Real library:", counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        Self.compare(
            counts,
            among: ["reminders", "open", "subtasks", "tagOccurrences", "sections", "inASharedList", "repeating"])
    }

    @Test func theVoiceMemosReaderReadsTheRealLibrary() async throws {
        let reader = VoiceMemosReader(messages: AvailabilityMessages(programName: "the test runner"), allowed: { true })
        let library = try await reader.library()

        let ids = library.recordings.map(\.id)
        let folders = Set(library.folders.map(\.id))
        #expect(Set(ids).count == ids.count && ids == ids.sorted())
        #expect(library.recordings.allSatisfy { $0.folder.map(folders.contains) ?? true })
        #expect(library.recordings.allSatisfy { ($0.transcriptState == .present) == ($0.transcript != nil) })
        #expect(try await reader.revision() == library.revision)

        var counts: [String: Int] = [
            "recordings": library.recordings.count, "folders": library.folders.count,
            "inAFolder": library.recordings.filter { $0.folder != nil }.count,
            "untitled": library.recordings.filter { $0.title.isEmpty }.count,
            "withoutAFile": library.recordings.filter { $0.changed == nil }.count,
        ]
        for state in [VoiceMemosTranscriptState.present, .none, .unknown, .unreadable] {
            counts["transcript.\(state.rawValue)"] = library.recordings.filter { $0.transcriptState == state }.count
        }
        print(
            "Real Voice Memos:",
            counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        Self.compare(counts, among: ["recordings", "folders"])
    }

    @Test func theMusicReaderReadsTheRealLibrary() async throws {
        let messages = AvailabilityMessages(programName: "the test runner")
        let reader = MusicReader(access: .system, messages: messages, allowed: { true })
        let clock = ContinuousClock()
        let start = clock.now
        let (library, catalog) = try reader.library(artwork: { _ in nil })
        let read = clock.now - start

        let temporary = try TemporaryFolder()
        let service = MusicService(
            reader: reader, pending: MemoryChangeJournal(),
            baseline: MusicBaselineFile(home: BridgeHome(folder: try temporary.folder("Home"))), now: { Date() })
        let pagesStart = clock.now
        let first = try await service.firstPage(for: .appleMusic)
        var sizes: [Int] = []
        var artwork: [(album: String, size: Int64, sha256: String)] = []
        var page: Data? = first
        while let body = page {
            sizes.append(body.count)
            let answer = try JSONDecoder().decode(JSONValue.self, from: body).object
            for album in answer?["albums"]?.array ?? [] {
                guard let fields = album.object, let picture = fields["artwork"]?.object,
                    case .integer(let size) = picture["size"], let sha256 = picture["sha256"]?.string,
                    let id = fields["id"]?.string
                else { continue }
                artwork.append((id, size, sha256))
            }
            page = answer?["next"]?.string.flatMap { service.page($0, for: .appleMusic) }
        }
        let paged = clock.now - pagesStart
        let cachedStart = clock.now
        let revision = try await service.revision()
        let cached = clock.now - cachedStart
        service.libraryChanged()
        let fullStart = clock.now
        #expect(try await service.revision() == revision)
        let full = clock.now - fullStart
        // The largest artwork, read back in ranges as a plugin reads it, matches its size and hash.
        let largest = try #require(artwork.max { $0.size < $1.size })
        var bytes = Data()
        while case .bytes(let range) = try await service.artwork(
            album: largest.album, offset: Int64(bytes.count), length: NotesFiles.maximumRange), !range.isEmpty
        {
            bytes.append(range)
        }
        #expect(Int64(bytes.count) == largest.size && BridgeSignature.sha256Hex(bytes) == largest.sha256)

        let playlists = Set(library.playlists.map(\.id))
        #expect(library.songs.allSatisfy { !$0.id.isEmpty })
        let songs = Set(library.songs.map(\.id))
        #expect(library.playlists.allSatisfy { $0.entries.allSatisfy(songs.contains) })
        #expect(library.folders.allSatisfy { folder in !playlists.contains(folder.id) })
        #expect(MusicBaseline.songs(in: catalog) == MusicBaseline(library).songs, "a write counts as a read does")
        let counts: [String: Int] = [
            "songs": library.songs.count,
            "librarySongs": library.songs.filter(\.inLibrary).count,
            "albums": library.albums.count,
            "playlists": library.playlists.count,
            "writable": library.playlists.filter { $0.readOnly == nil }.count,
            "smart": library.playlists.filter { $0.kind == "smart" }.count,
            "appleMusic": library.playlists.filter { $0.kind == "apple_music" }.count,
            "published": library.playlists.filter { $0.published == true }.count,
            "folders": library.folders.count,
            "catalogItems": catalog.items.count,
            "pages": sizes.count,
            "albumsWithArtwork": artwork.count,
            "artworkBytes": Int(artwork.reduce(0) { $0 + $1.size }),
            "largestArtwork": Int(largest.size),
        ]
        print(
            "Real Music:", counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        print(
            "Real Music timings: read without artwork \(read), every page with artwork hashed \(paged),",
            "cached revision \(cached),",
            "full revision with artwork hashes kept \(full);",
            "page bytes \(sizes)")
        Self.compare(counts, among: ["songs", "albums", "playlists", "folders"])
    }

    // Checks the counts `APPLE_BRIDGE_REAL_STORE_EXPECT` names among those this test prints.
    private static func compare(_ counts: [String: Int], among names: [String]) {
        let expected = ProcessInfo.processInfo.environment["APPLE_BRIDGE_REAL_STORE_EXPECT"] ?? ""
        for pair in expected.split(separator: ",") {
            let parts = pair.split(separator: "=")
            guard parts.count == 2, let value = Int(parts[1]) else {
                Issue.record("APPLE_BRIDGE_REAL_STORE_EXPECT has a malformed entry: \(pair)")
                continue
            }
            if names.contains(String(parts[0])) { #expect(counts[String(parts[0])] == value, "\(parts[0])") }
        }
    }
}
