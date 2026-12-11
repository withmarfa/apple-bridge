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
    // Notes a TopoText snapshot decodes before it closes, so none holds Notes' database open for long.
    static let batchSize = 25
    static let attempts = 3

    public let folder: URL
    public let messages: AvailabilityMessages
    let busyTimeout: Duration
    let store: Store
    let renders = NotesRenderCache()
    let hashes = NotesFileHashes()
    let state = NotesReaderState()
    // Called with the identifier of each note TopoText decodes.
    var decoded: @Sendable (String) -> Void = { _ in }
    // Called after a library read has read the store and before it checks that the store did not move.
    var afterRead: @Sendable () -> Void = {}
    // Called before each file is hashed, on the hashing queue.
    var willHash: @Sendable () -> Void = {}
    // Called each time the whole library's rows are read.
    var scanned: @Sendable () -> Void = {}

    public init(
        folder: URL = NotesReader.defaultFolder, messages: AvailabilityMessages, busyTimeout: Duration = .seconds(2)
    ) {
        self.folder = folder
        self.messages = messages
        self.busyTimeout = busyTimeout
        // A limit of a minute is far over what a batch of notes takes, and positive, which is all the initializer checks.
        store = Store(root: folder, configuration: (try? Store.Configuration(timeLimit: .seconds(60))) ?? .default)
    }

    /// Every account Notes holds.
    public func accounts() async throws(Unavailable) -> [NotesAccount] {
        try await scan().accounts
    }

    /// A hash of the state the library serves, read without decoding any note.
    public func revision() async throws(Unavailable) -> String {
        let scan = try await scan()
        let candidates = state.missing.intersection(scan.attachments.map(\.id))
        return Self.revision(of: scan, missing: try await stillMissing(candidates))
    }

    /// The whole library: accounts, folders, notes and the files of their attachments.
    ///
    /// Throws `store_busy` while the bridge is still hashing attachment files in the background.
    public func library() async throws(Unavailable) -> NotesLibrary {
        for _ in 0..<Self.attempts {
            let before = try await scan()
            let assembled = try await assemble(before)
            afterRead()
            if try await scan().revision == before.revision {
                state.missing = assembled.missing
                return assembled.library
            }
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
        guard try await attachmentIDs().contains(identifier),
            let attachmentID = TopoText.Note.Attachment.ID(identifier)
        else { return .missing }
        let url: URL?
        do {
            url = try await store.fileURL(for: attachmentID)
        } catch NotesError.attachmentNotFound {
            return .missing
        } catch NotesError.noteLocked {
            return .missing
        } catch {
            throw unavailable(error)
        }
        guard let url else { return .missing }
        return await Self.blocking { NotesFiles.read(url, offset: offset, length: length) }
    }

    private func attachmentIDs() async throws(Unavailable) -> Set<String> {
        let mark = NotesStoreMark(folder: folder, database: Self.databaseName)
        if mark.isReadable, let known = state.attachmentIDs(for: mark) { return known }
        let scan = try await scan()
        let unlocked = Set(scan.notes.filter { !$0.locked }.map(\.id))
        let ids = Set(scan.attachments.filter { unlocked.contains($0.note) }.map(\.id))
        if mark.isReadable { state.setAttachmentIDs(ids, for: mark) }
        return ids
    }

    // The revision of a scan, and of the attachments of its notes that have no file on this Mac, so that
    // a file that arrives with no change to a row moves it.
    private static func revision(of scan: NotesScan, missing: Set<String>) -> String {
        missing.isEmpty ? scan.revision : Canonical.hash(["missing": missing.sorted(), "revision": scan.revision])
    }

    private func stillMissing(_ ids: Set<String>) async throws(Unavailable) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let list = ids.sorted()
        do {
            let present = try await store.withSnapshot { snapshot in
                try list.filter { id in
                    guard let url = try Self.fileURL(of: id, in: snapshot) else { return false }
                    return NotesFiles.Identity(url) != nil
                }
            }
            return ids.subtracting(present)
        } catch {
            throw unavailable(error)
        }
    }

    // MARK: Reading

    private func scan() async throws(Unavailable) -> NotesScan {
        try await Self.blocking { () throws(Unavailable) in try scanNow() }
    }

    private func scanNow() throws(Unavailable) -> NotesScan {
        scanned()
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
            let database = try ReadOnlyDatabase(path: path, busyTimeout: busyTimeout)
            return try database.read { try NotesScan.read($0) }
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
    private static func blocking<Value: Sendable, Failure: Error>(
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

    private struct Decoded: Sendable {
        var rendered: NotesRendered?
        var listed: [String] = []
        var files: [String: URL] = [:]
    }

    private struct Job: Sendable {
        let id: String
        let cached: NotesRendered?
        let rows: [String]
    }

    private func assemble(
        _ scan: NotesScan
    ) async throws(Unavailable) -> (library: NotesLibrary, missing: Set<String>) {
        var attachmentsOfNote: [String: [NotesScan.Attachment]] = [:]
        for attachment in scan.attachments { attachmentsOfNote[attachment.note, default: []].append(attachment) }
        var jobs: [Job] = []
        for note in scan.notes where !note.locked {
            let rows = attachmentsOfNote[note.id, default: []].map(\.id)
            let cached = renders.value(for: note.etag)
            if cached == nil || !NotesRendered.listed(rows, in: cached).isEmpty {
                jobs.append(Job(id: note.id, cached: cached, rows: rows))
            }
        }
        var outcomes: [String: Decoded] = [:]
        for start in stride(from: 0, to: jobs.count, by: Self.batchSize) {
            let batch = Array(jobs[start..<min(start + Self.batchSize, jobs.count)])
            do {
                let results = try await store.withSnapshot { snapshot in
                    try batch.map { (job: Job) -> (String, Decoded) in (job.id, try Self.decode(job, in: snapshot)) }
                }
                for (id, outcome) in results { outcomes[id] = outcome }
            } catch {
                throw unavailable(error)
            }
            for job in batch where job.cached == nil { decoded(job.id) }
        }

        var notes: [NotesNote] = []
        var attachments: [NotesAttachment] = []
        var paths: Set<String> = []
        var missing: Set<String> = []
        var hashing = false
        for note in scan.notes {
            let outcome = outcomes[note.id]
            var unreadable: Set<NotesUnreadable> = []
            var rendered: NotesRendered?
            if !note.locked {
                if let cached = renders.value(for: note.etag) {
                    rendered = cached
                } else if let fresh = outcome?.rendered {
                    renders.store(fresh, for: note.etag)
                    rendered = fresh
                } else {
                    unreadable.insert(.body)
                }
            }
            var missingHere: [String] = []
            let listed = note.locked ? [] : outcome?.listed ?? []
            let urls = listed.compactMap { id in outcome?.files[id].map { (id, $0) } }
            let hashed = await Self.blocking { [hashes, willHash] in
                urls.map { (id: $0.0, url: $0.1, outcome: hashes.outcome(for: $0.1, willHash: willHash)) }
            }
            let found = Dictionary(hashed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for id in listed {
                guard let entry = found[id] else {
                    missingHere.append(id)
                    continue
                }
                paths.insert(entry.url.path)
                switch entry.outcome {
                case .ready(let description):
                    attachments.append(
                        NotesAttachment(
                            id: id, note: note.id, name: entry.url.lastPathComponent,
                            mimeType: NotesFiles.mimeType(of: entry.url), size: description.size,
                            sha256: description.sha256))
                case .pending:
                    hashing = true
                case .absent:
                    missingHere.append(id)
                case .failed:
                    unreadable.insert(.attachments)
                }
            }
            if !missingHere.isEmpty {
                unreadable.insert(.attachments)
                missing.formUnion(missingHere)
            }
            notes.append(
                NotesNote(
                    id: note.id, account: note.account, folder: note.folder, title: note.title,
                    body: rendered?.body, created: note.created.map(ReminderDecoding.instant),
                    modified: note.modified.map(ReminderDecoding.instant), pinned: note.pinned, locked: note.locked,
                    shared: note.shared, tags: rendered?.tags ?? [], links: rendered?.links ?? [],
                    unreadable: unreadable.sorted(),
                    etag: missingHere.isEmpty
                        ? note.etag : Canonical.hash(["etag": note.etag, "missing": missingHere.sorted()])))
        }
        if hashing { throw messages.storeBusy(.notes) }
        renders.keep(Set(scan.notes.map(\.etag)))
        hashes.keep(paths)
        let library = NotesLibrary(
            accounts: scan.accounts,
            folders: scan.folders.map { folder in
                NotesFolder(
                    id: folder.id, name: folder.name, account: folder.account, parent: folder.parent,
                    shared: folder.shared)
            }, notes: notes, attachments: attachments,
            revision: Self.revision(of: scan, missing: missing))
        return (library, missing)
    }

    // A note whose text can't be decoded comes back without it; any other failure is the store's and ends the read.
    private static func decode(_ job: Job, in snapshot: Store.Snapshot) throws -> Decoded {
        var outcome = Decoded()
        var rendered = job.cached
        if job.cached == nil, let id = TopoText.Note.ID(job.id) {
            do {
                rendered = NotesRendered(try snapshot.content(for: id))
                outcome.rendered = rendered
            } catch let error as NotesError {
                switch error {
                case .noteNotFound, .noteLocked, .contentNotFound, .unsupportedContent, .malformedContent:
                    break
                default:
                    throw error
                }
            }
        }
        outcome.listed = NotesRendered.listed(job.rows, in: rendered)
        for attachment in outcome.listed {
            if let url = try fileURL(of: attachment, in: snapshot) { outcome.files[attachment] = url }
        }
        return outcome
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

final class NotesReaderState: Sendable {
    private struct Inner {
        var missing: Set<String> = []
        var files: (mark: NotesStoreMark, ids: Set<String>)?
        var warming = false
    }

    private let inner = Mutex(Inner())

    // The attachments with no file on this Mac in the last library the reader served.
    var missing: Set<String> {
        get { inner.withLock { $0.missing } }
        set { inner.withLock { $0.missing = newValue } }
    }

    func attachmentIDs(for mark: NotesStoreMark) -> Set<String>? {
        inner.withLock { $0.files.flatMap { $0.mark == mark ? $0.ids : nil } }
    }

    func setAttachmentIDs(_ ids: Set<String>, for mark: NotesStoreMark) {
        inner.withLock { $0.files = (mark, ids) }
    }

    // `false` when a warm-up is already running.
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
