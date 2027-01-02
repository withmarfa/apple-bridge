import AppleBridgeControl
import Darwin
import Foundation
import Synchronization
import TopoText

/// Reads Notes' library from its database, read only.
///
/// Throws ``Unavailable`` when the database cannot be read, so a failed read is never mistaken for an
/// empty or a shorter one. A single note whose text cannot be decoded is served without it and says so.
public struct NotesReader: Sendable {
    public static var defaultFolder: URL {
        realHomeDirectory().appending(
            path: "Library/Group Containers/group.com.apple.notes", directoryHint: .isDirectory)
    }

    static let databaseName = "NoteStore.sqlite"
    static let batchSize = 25
    static let attempts = 3
    static let fileBatchSize = 200

    public let folder: URL
    public let messages: AvailabilityMessages
    let busyTimeout: Duration
    let store: Store
    let renders = NotesRenderCache()
    let hashes: NotesFileHashes
    let state = NotesReaderState()
    var allowed: @Sendable () -> Bool
    var decoded: @Sendable (String) -> Void = { _ in }
    var afterRead: @Sendable () -> Void = {}
    var willHash: @Sendable () -> Void = {}
    var scanned: @Sendable () -> Void = {}

    /// Makes a reader that opens no database or attachment file while `allowed` answers `false`.
    public init(
        folder: URL = NotesReader.defaultFolder, messages: AvailabilityMessages, busyTimeout: Duration = .seconds(2),
        allowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.init(folder: folder, messages: messages, busyTimeout: busyTimeout, settle: .seconds(3), allowed: allowed)
    }

    init(
        folder: URL, messages: AvailabilityMessages, busyTimeout: Duration, settle: Duration,
        allowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.folder = folder
        self.messages = messages
        self.busyTimeout = busyTimeout
        self.allowed = allowed
        hashes = NotesFileHashes(settle: settle)
        store = Store(root: folder, configuration: (try? Store.Configuration(timeLimit: .seconds(60))) ?? .default)
    }

    /// Every account Notes holds.
    public func accounts() async throws(Unavailable) -> [NotesAccount] {
        try await scan().accounts
    }

    /// A hash of the state the library serves, read without decoding any note.
    public func revision() async throws(Unavailable) -> String {
        let scan = try await scan()
        let index = try await fileIndex(of: scan)
        let observations = await observe(index) { _ in .churners }
        return Self.revision(of: scan, index: index, observations: observations)
    }

    /// The whole library: accounts, folders, notes and the files of their attachments.
    ///
    /// Throws `store_busy` while the bridge is still hashing attachment files in the background.
    public func library() async throws(Unavailable) -> NotesLibrary {
        for _ in 0..<Self.attempts {
            let before = try await scan()
            let assembled = try await assemble(before)
            afterRead()
            if try await scan().revision == before.revision { return assembled }
        }
        Log.notes.notice("Notes kept changing while the library was read")
        throw messages.storeBusy(.notes)
    }

    func warm() {
        guard state.beginWarming() else { return }
        let reader = self
        Task.detached(priority: .utility) {
            _ = try? await reader.library()
            reader.state.endWarming()
        }
    }

    func file(id: String, offset: Int64, length: Int) async throws(Unavailable) -> NotesFiles.Range {
        let identifier = id.uppercased()
        let index = try await currentFileIndex()
        guard let owner = index.owners[identifier], let note = index.notes[owner.note],
            try await listed(note).contains(where: { $0.uppercased() == identifier }),
            let url = index.urls[owner.row]
        else { return .missing }
        try checkAllowed()
        return await Self.blocking { NotesFiles.read(url, offset: offset, length: length) }
    }

    private func currentFileIndex() async throws(Unavailable) -> NotesFileIndex {
        let mark = NotesStoreMark(folder: folder, database: Self.databaseName)
        if mark.isReadable, let known = state.index(matching: mark) { return try await withFilesArrived(known) }
        return try await fileIndex(of: try await scan())
    }

    func fileIndex(of scan: NotesScan) async throws(Unavailable) -> NotesFileIndex {
        if let known = state.index(matching: scan.revision) { return try await withFilesArrived(known) }
        var notes: [String: NotesFileIndex.Note] = [:]
        for note in scan.notes where !note.locked {
            notes[note.id] = NotesFileIndex.Note(id: note.id, etag: note.etag, rows: [])
        }
        var owners: [String: NotesFileIndex.Owner] = [:]
        for attachment in scan.attachments where notes[attachment.note] != nil {
            notes[attachment.note]?.rows.append(attachment.id)
            owners[attachment.id.uppercased()] = NotesFileIndex.Owner(note: attachment.note, row: attachment.id)
        }
        let index = NotesFileIndex(
            revision: scan.revision, mark: scan.mark, notes: notes, owners: owners, urls: [:])
        let next = try await resolved(index)
        state.setIndex(next)
        return next
    }

    private func withFilesArrived(_ known: NotesFileIndex) async throws(Unavailable) -> NotesFileIndex {
        let next = try await resolved(known)
        if next.urls.count != known.urls.count { state.setIndex(next) }
        return next
    }

    // TopoText answers `nil` for a file that is not on this Mac, and the file can arrive with no change to the
    // database, so a row with no URL is asked about again on every use.
    private func resolved(_ index: NotesFileIndex) async throws(Unavailable) -> NotesFileIndex {
        let rows = index.owners.values.map(\.row).filter { index.urls[$0] == nil }
        var urls = index.urls
        for start in stride(from: 0, to: rows.count, by: Self.fileBatchSize) {
            let batch = Array(rows[start..<min(start + Self.fileBatchSize, rows.count)])
            let found = try await withSnapshot { snapshot in
                try batch.compactMap { id in try Self.fileURL(of: id, in: snapshot).map { (id, $0) } }
            }
            urls.merge(found) { first, _ in first }
        }
        return NotesFileIndex(
            revision: index.revision, mark: index.mark, notes: index.notes, owners: index.owners, urls: urls)
    }

    private func listed(_ note: NotesFileIndex.Note) async throws(Unavailable) -> [String] {
        var rendered = renders.value(for: note.etag)
        if rendered == nil {
            rendered = try await withSnapshot { snapshot in try Self.decode(note.id, in: snapshot) }
            decoded(note.id)
            if let rendered { renders.store(rendered, for: note.etag) }
        }
        return NotesRendered.listed(note.rows, in: rendered)
    }

    private func observe(
        _ index: NotesFileIndex, start: @escaping @Sendable (String) -> NotesFileHashes.Start
    ) async -> [String: NotesFileHashes.Observation] {
        await Self.blocking { [hashes, allowed, willHash] in
            index.urls.reduce(into: [:]) { result, file in
                result[file.key] = hashes.observe(
                    file.value, start: start(file.key), allowed: allowed, willHash: willHash)
            }
        }
    }

    private static func revision(
        of scan: NotesScan, index: NotesFileIndex, observations: [String: NotesFileHashes.Observation]
    ) -> String {
        let files = index.owners.values.map { "\($0.row)|\(observations[$0.row]?.token ?? "-")" }.sorted()
        return files.isEmpty ? scan.revision : Canonical.hash(["files": files, "revision": scan.revision])
    }

    // MARK: Reading

    private func checkAllowed() throws(Unavailable) {
        guard allowed() else { throw messages.notApproved(.notes) }
    }

    func withSnapshot<Value: Sendable>(
        _ body: @Sendable (Store.Snapshot) throws -> Value
    ) async throws(Unavailable) -> Value {
        try checkAllowed()
        do {
            return try await store.withSnapshot(body)
        } catch {
            throw unavailable(error)
        }
    }

    func open() throws -> ReadOnlyDatabase {
        try checkAllowed()
        let path = folder.appending(path: Self.databaseName, directoryHint: .notDirectory).path
        return try ReadOnlyDatabase(path: path, busyTimeout: busyTimeout)
    }

    func forget(hashes forgetsHashes: Bool) {
        renders.keep([])
        if forgetsHashes { hashes.keep([]) }
        state.forgetIndex()
    }

    func scan() async throws(Unavailable) -> NotesScan {
        try await Self.blocking { () throws(Unavailable) in try scanNow() }
    }

    private func scanNow() throws(Unavailable) -> NotesScan {
        try checkAllowed()
        scanned()
        let mark = NotesStoreMark(folder: folder, database: Self.databaseName)
        guard let directory = opendir(folder.path) else {
            switch errno {
            case ENOENT, ENOTDIR: throw messages.storeMissing(.notes)
            case EPERM, EACCES: throw messages.fullDiskAccess(.notes)
            default: throw messages.storeShape(.notes)
            }
        }
        closedir(directory)
        let path = folder.appending(path: Self.databaseName, directoryHint: .notDirectory).path
        var info = stat()
        guard stat(path, &info) == 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw messages.storeMissing(.notes)
            case EPERM, EACCES: throw messages.fullDiskAccess(.notes)
            default: throw messages.storeShape(.notes)
            }
        }
        do {
            let database = try open()
            var scan = try database.read { try NotesScan.read($0) }
            scan.mark = mark.isReadable ? mark : nil
            return scan
        } catch let error as Unavailable {
            throw error
        } catch let error as SQLiteError {
            switch error {
            case .busy, .missing:
                throw messages.storeBusy(.notes)
            case .denied:
                throw messages.fullDiskAccess(.notes)
            case .notADatabase:
                Log.notes.error("The Notes database is not a database")
                throw messages.storeShape(.notes)
            case .failed(let code, let message):
                Log.notes.error("The Notes database failed: \(code) \(message, privacy: .public)")
                throw messages.storeShape(.notes)
            }
        } catch is NotesScan.NoAccount {
            throw messages.noAccount(.notes)
        } catch let violation as NotesSchema.Violation {
            Log.notes.error("The Notes database has \(violation.detail, privacy: .public)")
            throw messages.storeShape(.notes)
        } catch {
            throw messages.storeShape(.notes)
        }
    }

    // SQLite may wait on its busy timeout and a file may be large, so the work runs off the cooperative pool.
    static func blocking<Value: Sendable, Failure: Error>(
        _ body: @escaping @Sendable () throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let result: Result<Value, Failure> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(Failure) in try body() })
            }
        }
        return try result.get()
    }

    private func unavailable(_ error: any Error) -> Unavailable {
        if error is CancellationError { return messages.storeBusy(.notes) }
        switch error as? NotesError {
        case .storeNotFound: return messages.storeMissing(.notes)
        case .storeNotReadable: return messages.fullDiskAccess(.notes)
        case .databaseBusy, .timedOut: return messages.storeBusy(.notes)
        default:
            Log.notes.error("TopoText failed: \(String(describing: error), privacy: .public)")
            return messages.storeShape(.notes)
        }
    }

    // MARK: Assembling

    private struct Plan {
        let note: NotesScan.Note
        let rendered: NotesRendered?
        let listed: [String]
    }

    private func assemble(_ scan: NotesScan) async throws(Unavailable) -> NotesLibrary {
        let index = try await fileIndex(of: scan)
        let undecoded = scan.notes.filter { !$0.locked && renders.value(for: $0.etag) == nil }.map(\.id)
        var fresh: [String: NotesRendered] = [:]
        for start in stride(from: 0, to: undecoded.count, by: Self.batchSize) {
            let batch = Array(undecoded[start..<min(start + Self.batchSize, undecoded.count)])
            let results = try await withSnapshot { snapshot in
                try batch.map { (id: String) -> (String, NotesRendered?) in (id, try Self.decode(id, in: snapshot)) }
            }
            for case (let id, let rendered?) in results { fresh[id] = rendered }
            for id in batch { decoded(id) }
        }

        var plans: [Plan] = []
        var named: Set<String> = []
        for note in scan.notes {
            var rendered: NotesRendered?
            if !note.locked {
                if let cached = renders.value(for: note.etag) {
                    rendered = cached
                } else if let found = fresh[note.id] {
                    renders.store(found, for: note.etag)
                    rendered = found
                }
            }
            let listed = note.locked ? [] : NotesRendered.listed(index.notes[note.id]?.rows ?? [], in: rendered)
            named.formUnion(listed)
            plans.append(Plan(note: note, rendered: rendered, listed: listed))
        }
        let observations = await observe(index) { [named] in named.contains($0) ? .any : .none }

        var notes: [NotesNote] = []
        var attachments: [NotesAttachment] = []
        var paths: Set<String> = []
        var hashing = false
        for plan in plans {
            let note = plan.note
            var unreadable: Set<NotesUnreadable> = []
            if !note.locked && plan.rendered == nil { unreadable.insert(.body) }
            var missingHere: [String] = []
            for id in plan.listed {
                guard let url = index.urls[id], let observation = observations[id] else {
                    missingHere.append(id)
                    continue
                }
                paths.insert(url.path)
                switch observation.outcome {
                case .ready(let description):
                    attachments.append(
                        NotesAttachment(
                            id: id, note: note.id, name: url.lastPathComponent, mimeType: NotesFiles.mimeType(of: url),
                            size: description.size, sha256: description.sha256))
                case .pending:
                    hashing = true
                case .absent, .unsettled:
                    missingHere.append(id)
                case .failed:
                    unreadable.insert(.attachments)
                }
            }
            if !missingHere.isEmpty { unreadable.insert(.attachments) }
            notes.append(
                NotesNote(
                    id: note.id, account: note.account, folder: note.folder, title: note.title,
                    body: plan.rendered?.body, created: note.created.map(ReminderDecoding.instant),
                    modified: note.modified.map(ReminderDecoding.instant), pinned: note.pinned, locked: note.locked,
                    shared: note.shared, tags: plan.rendered?.tags ?? [], links: plan.rendered?.links ?? [],
                    unreadable: unreadable.sorted(),
                    etag: missingHere.isEmpty
                        ? note.etag : Canonical.hash(["etag": note.etag, "missing": missingHere.sorted()])))
        }
        if hashing { throw messages.storeBusy(.notes) }
        renders.keep(Set(scan.notes.map(\.etag)))
        hashes.keep(paths)
        return NotesLibrary(
            accounts: scan.accounts,
            folders: scan.folders.map { folder in
                NotesFolder(
                    id: folder.id, name: folder.name, account: folder.account, parent: folder.parent,
                    shared: folder.shared)
            }, notes: notes, attachments: attachments,
            revision: Self.revision(of: scan, index: index, observations: observations))
    }

    private static func decode(_ id: String, in snapshot: Store.Snapshot) throws -> NotesRendered? {
        try content(of: id, in: snapshot).map(NotesRendered.init)
    }

    static func content(of id: String, in snapshot: Store.Snapshot) throws -> TopoText.Note.Content? {
        guard let noteID = TopoText.Note.ID(id) else { return nil }
        do {
            return try snapshot.content(for: noteID)
        } catch let error as NotesError {
            switch error {
            case .noteNotFound, .noteLocked, .contentNotFound, .unsupportedContent, .malformedContent:
                return nil
            default:
                throw error
            }
        }
    }

    private static func fileURL(of attachment: String, in snapshot: Store.Snapshot) throws -> URL? {
        guard let id = TopoText.Note.Attachment.ID(attachment) else { return nil }
        do {
            return try snapshot.fileURL(for: id)
        } catch NotesError.attachmentNotFound {
            return nil
        } catch NotesError.noteLocked {
            return nil
        }
    }
}

struct NotesFileIndex: Sendable {
    struct Note: Sendable {
        let id: String
        let etag: String
        var rows: [String]
    }

    struct Owner: Sendable {
        let note: String
        let row: String
    }

    let revision: String
    let mark: NotesStoreMark?
    let notes: [String: Note]
    let owners: [String: Owner]
    let urls: [String: URL]
}

final class NotesReaderState: Sendable {
    private struct Inner {
        var index: NotesFileIndex?
        var warming = false
    }

    private let inner = Mutex(Inner())

    func index(matching mark: NotesStoreMark) -> NotesFileIndex? {
        inner.withLock { $0.index.flatMap { $0.mark == mark ? $0 : nil } }
    }

    func index(matching revision: String) -> NotesFileIndex? {
        inner.withLock { $0.index.flatMap { $0.revision == revision ? $0 : nil } }
    }

    func setIndex(_ index: NotesFileIndex) {
        inner.withLock { $0.index = index }
    }

    func forgetIndex() {
        inner.withLock { $0.index = nil }
    }

    func beginWarming() -> Bool {
        inner.withLock { inner in
            defer { inner.warming = true }
            return !inner.warming
        }
    }

    func endWarming() {
        inner.withLock { $0.warming = false }
    }
}
