import Foundation
import Testing

@testable import AppleBridge

// Reads this Mac's own Notes library, so it runs only when asked and only from a terminal that has
// Full Disk Access. It prints counts, never a title or a body.
//
//     APPLE_BRIDGE_REAL_STORE=1 swift test --filter RealNotesStoreTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["APPLE_BRIDGE_REAL_STORE"] == "1"))
struct RealNotesStoreTests {
    @Test func theLibraryReaderReadsTheRealStore() async throws {
        let reader = NotesReader(messages: AvailabilityMessages(programName: "the test runner"))
        let clock = ContinuousClock()
        let start = clock.now
        let library = try await reader.library()
        let cold = clock.now - start
        let warmStart = clock.now
        let again = try await reader.library()
        let warm = clock.now - warmStart
        let revision = try await reader.revision()

        let accountIDs = Set(library.accounts.map(\.id))
        let folderIDs = Set(library.folders.map(\.id))
        let noteIDs = Set(library.notes.map(\.id))
        #expect(noteIDs.count == library.notes.count)
        #expect(folderIDs.count == library.folders.count)
        #expect(Set(library.attachments.map(\.id)).count == library.attachments.count)
        #expect(library.folders.allSatisfy { $0.account.map(accountIDs.contains) ?? true })
        #expect(library.folders.allSatisfy { $0.parent.map(folderIDs.contains) ?? true })
        #expect(library.notes.allSatisfy { folderIDs.contains($0.folder) })
        #expect(library.attachments.allSatisfy { noteIDs.contains($0.note) })
        #expect(library.notes.allSatisfy { !$0.locked || ($0.body == nil && $0.unreadable.isEmpty) })
        #expect(library.attachments.allSatisfy { $0.sha256.count == 64 && $0.size >= 0 })
        if again.revision == library.revision {
            #expect(again == library)
            #expect(revision == library.revision)
        }

        var byAccount: [String: Int] = [:]
        for note in library.notes { byAccount[note.account ?? "none", default: 0] += 1 }
        let counts: [String: Int] = [
            "accounts": library.accounts.count,
            "folders": library.folders.count,
            "sharedFolders": library.folders.filter(\.shared).count,
            "notes": library.notes.count,
            "locked": library.notes.filter(\.locked).count,
            "shared": library.notes.filter(\.shared).count,
            "pinned": library.notes.filter(\.pinned).count,
            "withTags": library.notes.filter { !$0.tags.isEmpty }.count,
            "withLinks": library.notes.filter { !$0.links.isEmpty }.count,
            "unreadableBody": library.notes.filter { $0.unreadable.contains(.body) }.count,
            "unreadableAttachments": library.notes.filter { $0.unreadable.contains(.attachments) }.count,
            "emptyBodies": library.notes.filter { $0.body == "" }.count,
            "attachments": library.attachments.count,
            "attachmentIDsNotRoutable": library.attachments.filter {
                Route.attachment(in: Route.notesFilesPrefix + $0.id) == nil
            }
            .count,
            "attachmentBytesLargerThanARange": library.attachments.filter { $0.size > Int64(NotesFiles.maximumRange) }
                .count,
        ]
        print(
            "Real Notes store:",
            counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        print("Real Notes store, notes by account:", byAccount.sorted { $0.key < $1.key }.map(\.value))
        print(
            "Real Notes store, mime types:",
            Dictionary(grouping: library.attachments, by: \.mimeType).mapValues(\.count).sorted { $0.key < $1.key })
        print("Real Notes store, first read: \(cold), second read: \(warm)")
        #expect(library.accounts.contains { $0.active })

        if let attachment = library.attachments.first(where: { $0.size > 0 }) {
            let bytes = try await reader.file(id: attachment.id, offset: 0, length: 16)
            guard case .bytes(let data) = bytes else {
                Issue.record("The first attachment's file could not be read")
                return
            }
            #expect(data.count == Int(min(16, attachment.size)))
        }
    }
}
