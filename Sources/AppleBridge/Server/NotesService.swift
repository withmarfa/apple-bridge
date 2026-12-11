import Foundation
import Synchronization

// Serves the Notes library in pages of one snapshot, as `LibraryService` does for Reminders.
final class NotesService: Sendable {
    private struct Snapshot {
        let id: String
        let made: Date
        let pages: [Data]
    }

    let reader: NotesReader
    let now: @Sendable () -> Date
    let limits: LibraryService.Limits
    private let snapshots = Mutex<[BridgePlugin: Snapshot]>([:])
    private let seen = Mutex<String?>(nil)

    init(
        reader: NotesReader, now: @escaping @Sendable () -> Date, limits: LibraryService.Limits = .init()
    ) {
        self.reader = reader
        self.now = now
        self.limits = limits
    }

    // The reader's revision. When it differs from the last one answered, the reader starts decoding and hashing.
    func revision() async throws(Unavailable) -> String {
        let revision = try await reader.revision()
        let moved = seen.withLock { seen in
            defer { seen = revision }
            return seen != revision
        }
        if moved { warm() }
        return revision
    }

    func warm() {
        reader.warm()
    }

    func firstPage(for plugin: BridgePlugin) async throws(Unavailable) -> Data {
        let library = try await reader.library()
        let id = BridgeSignature.makeNonce()
        let snapshot = Snapshot(id: id, made: now(), pages: pages(of: library, snapshot: id))
        snapshots.withLock { $0[plugin] = snapshot }
        // Frees the snapshot once it has expired even when no request follows.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limits.snapshotLifetime + 1) { [weak self] in
            self?.dropExpired()
        }
        Log.notes.info("Read the library: \(library.notes.count) notes in \(snapshot.pages.count) pages")
        return snapshot.pages[0]
    }

    // `nil` when `token` names no page of a snapshot the bridge still holds for `plugin`.
    func page(_ token: String, for plugin: BridgePlugin) -> Data? {
        dropExpired()
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let index = Int(parts[1]), String(index) == parts[1] else { return nil }
        return snapshots.withLock { snapshots in
            guard let snapshot = snapshots[plugin], snapshot.id == parts[0], snapshot.pages.indices.contains(index)
            else { return nil }
            return snapshot.pages[index]
        }
    }

    private func dropExpired() {
        let now = now()
        snapshots.withLock { snapshots in
            snapshots = snapshots.filter { now.timeIntervalSince($0.value.made) <= limits.snapshotLifetime }
        }
    }

    // Each page is the whole answer with a slice of the notes and the attachments of those notes.
    private func pages(of library: NotesLibrary, snapshot id: String) -> [Data] {
        let encoder = Answer.encoder()
        func encode(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data("null".utf8) }
        var attachmentsOfNote: [String: [Data]] = [:]
        for attachment in library.attachments {
            attachmentsOfNote[attachment.note, default: []].append(encode(attachment))
        }

        struct Slice {
            var notes: [Data] = []
            var attachments: [Data] = []
            var size = 0
        }
        var slices = [Slice()]
        for note in library.notes {
            let encoded = encode(note)
            let files = attachmentsOfNote[note.id, default: []]
            let size = encoded.count + files.reduce(0) { $0 + $1.count + 1 } + 1
            if !slices[slices.count - 1].notes.isEmpty, slices[slices.count - 1].size + size > limits.pageBytes {
                slices.append(Slice())
            }
            slices[slices.count - 1].notes.append(encoded)
            slices[slices.count - 1].attachments += files
            slices[slices.count - 1].size += size
        }
        let comma = Data(",".utf8)
        var accounts = Data(#"{"accounts":"#.utf8)
        accounts.append(encode(library.accounts))
        accounts.append(Data(#","attachments":["#.utf8))
        var folders = Data(#"],"folders":"#.utf8)
        folders.append(encode(library.folders))
        folders.append(Data(#","next":"#.utf8))
        var tail = Data(#"],"revision":"#.utf8)
        tail.append(encode(library.revision))
        tail.append(Data("}".utf8))
        return slices.enumerated().map { index, slice in
            var page = accounts
            page.append(Data(slice.attachments.joined(separator: comma)))
            page.append(folders)
            page.append(encode(index + 1 < slices.count ? "\(id).\(index + 1)" : String?.none))
            page.append(Data(#","notes":["#.utf8))
            page.append(Data(slice.notes.joined(separator: comma)))
            page.append(tail)
            return page
        }
    }
}
