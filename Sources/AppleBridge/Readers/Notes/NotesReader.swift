import Darwin
import Foundation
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
    // Called with the identifier of each note TopoText decodes.
    var decoded: @Sendable (String) -> Void = { _ in }
    // Called after a library read has read the store and before it checks that the store did not move.
    var afterRead: @Sendable () -> Void = {}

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
        try await scan().revision
    }

    /// The whole library: accounts, folders, notes and the files of their attachments.
    public func library() async throws(Unavailable) -> NotesLibrary {
        for _ in 0..<Self.attempts {
            let before = try await scan()
            let library = try await assemble(before)
            afterRead()
            if try await scan().revision == before.revision { return library }
        }
        Log.notes.notice("Notes kept changing while the library was read")
        throw messages.storeBusy(.notes)
    }

    /// Up to `length` bytes of an attachment's file from `offset`.
    func file(id: String, offset: Int64, length: Int) async throws(Unavailable) -> NotesFiles.Range {
        let scan = try await scan()
        let identifier = id.uppercased()
        guard let attachment = scan.attachments.first(where: { $0.id == identifier }),
            scan.notes.first(where: { $0.id == attachment.note })?.locked == false,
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

    // MARK: Reading

    private func scan() async throws(Unavailable) -> NotesScan {
        try await Self.blocking { () throws(Unavailable) in try scanNow() }
    }

    private func scanNow() throws(Unavailable) -> NotesScan {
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
        var files: [String: URL] = [:]
    }

    private struct Job: Sendable {
        let id: String
        let decode: Bool
        let attachments: [String]
    }

    private func assemble(_ scan: NotesScan) async throws(Unavailable) -> NotesLibrary {
        var attachmentsOfNote: [String: [NotesScan.Attachment]] = [:]
        for attachment in scan.attachments { attachmentsOfNote[attachment.note, default: []].append(attachment) }
        var jobs: [Job] = []
        for note in scan.notes where !note.locked {
            let attachments = attachmentsOfNote[note.id, default: []].map(\.id)
            let decode = renders.value(for: note.etag) == nil
            if decode || !attachments.isEmpty {
                jobs.append(Job(id: note.id, decode: decode, attachments: attachments))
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
            for job in batch where job.decode { decoded(job.id) }
        }

        var notes: [NotesNote] = []
        var attachments: [NotesAttachment] = []
        var paths: Set<String> = []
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
            for attachment in attachmentsOfNote[note.id, default: []] where !note.locked {
                guard let url = outcome?.files[attachment.id] else {
                    unreadable.insert(.attachments)
                    continue
                }
                paths.insert(url.path)
                let description = await Self.blocking { NotesFiles.describe(url, cache: hashes) }
                guard let description else {
                    unreadable.insert(.attachments)
                    continue
                }
                attachments.append(
                    NotesAttachment(
                        id: attachment.id, note: note.id, name: url.lastPathComponent,
                        mimeType: NotesFiles.mimeType(of: url), size: description.size, sha256: description.sha256))
            }
            notes.append(
                NotesNote(
                    id: note.id, account: note.account, folder: note.folder, title: note.title,
                    body: rendered?.body, created: note.created.map(ReminderDecoding.instant),
                    modified: note.modified.map(ReminderDecoding.instant), pinned: note.pinned, locked: note.locked,
                    shared: note.shared, tags: rendered?.tags ?? [], links: rendered?.links ?? [],
                    unreadable: unreadable.sorted(), etag: note.etag))
        }
        renders.keep(Set(scan.notes.map(\.etag)))
        hashes.keep(paths)
        return NotesLibrary(
            accounts: scan.accounts,
            folders: scan.folders.map { folder in
                NotesFolder(
                    id: folder.id, name: folder.name, account: folder.account, parent: folder.parent,
                    shared: folder.shared)
            }, notes: notes, attachments: attachments,
            revision: scan.revision)
    }

    // Decodes one note and finds its files in an open snapshot. A note whose text can't be decoded comes
    // back without it; any other failure is the store's and ends the read.
    private static func decode(_ job: Job, in snapshot: Store.Snapshot) throws -> Decoded {
        var outcome = Decoded()
        if job.decode, let id = TopoText.Note.ID(job.id) {
            do {
                outcome.rendered = NotesRendered(try snapshot.content(for: id))
            } catch let error as NotesError {
                switch error {
                case .noteNotFound, .noteLocked, .contentNotFound, .unsupportedContent, .malformedContent:
                    break
                default:
                    throw error
                }
            }
        }
        for attachment in job.attachments {
            guard let id = TopoText.Note.Attachment.ID(attachment) else { continue }
            do {
                if let url = try snapshot.fileURL(for: id) { outcome.files[attachment] = url }
            } catch NotesError.attachmentNotFound {
                continue
            } catch NotesError.noteLocked {
                continue
            }
        }
        return outcome
    }
}
