import AppleBridgeControl
import Darwin
import Foundation
import Synchronization

/// Reads Voice Memos' library from its database and its audio files, read only.
///
/// Throws ``Unavailable`` when the database cannot be read, so a failed read is never mistaken for an
/// empty or a shorter one. A single recording whose file cannot be decoded is served without a transcript
/// and says so.
public struct VoiceMemosReader: Sendable {
    public static var defaultFolder: URL {
        realHomeDirectory().appending(
            path: "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings", directoryHint: .isDirectory)
    }

    static let databaseName = "CloudRecordings.db"
    static let attempts = 3
    static let retryAfter: TimeInterval = 60

    /// The `Recordings` folder, which holds `CloudRecordings.db` and the audio files.
    public let folder: URL
    public let messages: AvailabilityMessages
    let busyTimeout: Duration
    let settle: TimeInterval
    let now: @Sendable () -> Date
    let decodes = VoiceMemosDecodes()
    var allowed: @Sendable () -> Bool
    var afterRead: @Sendable () -> Void = {}
    var afterDecode: @Sendable (String) -> Void = { _ in }

    /// Makes a reader that opens no database or audio file while `allowed` answers `false`.
    public init(
        folder: URL = VoiceMemosReader.defaultFolder, messages: AvailabilityMessages,
        busyTimeout: Duration = .seconds(2), allowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.init(
            folder: folder, messages: messages, busyTimeout: busyTimeout, settle: 3, now: { Date() }, allowed: allowed)
    }

    init(
        folder: URL, messages: AvailabilityMessages, busyTimeout: Duration, settle: TimeInterval,
        now: @escaping @Sendable () -> Date, allowed: @escaping @Sendable () -> Bool = { true }
    ) {
        self.folder = folder
        self.messages = messages
        self.busyTimeout = busyTimeout
        self.settle = settle
        self.now = now
        self.allowed = allowed
    }

    /// A hash of the rows the library serves and of each served audio file's size and modification time,
    /// read without decoding any transcript.
    public func revision() async throws(Unavailable) -> String {
        let scan = try await scan()
        let observed = await observe(scan)
        return revision(of: observed, scan: scan)
    }

    /// The whole library: folders, and every recording with the transcript in its audio file.
    ///
    /// Throws `store_busy` when the database kept changing while it was read.
    public func library() async throws(Unavailable) -> VoiceMemosLibrary {
        for _ in 0..<Self.attempts {
            let before = try await scan()
            let observed = await observe(before)
            let recordings = await decoded(observed, scan: before)
            let revision = revision(of: observed, scan: before)
            afterRead()
            if try await scan().hash == before.hash {
                decodes.keep(Set(observed.entries.compactMap { $0.identity.map(Self.key) }))
                return VoiceMemosLibrary(
                    folders: before.folders.map { VoiceMemosFolder(id: $0.id, name: $0.name) }, recordings: recordings,
                    revision: revision)
            }
        }
        Log.voiceMemos.notice("Voice Memos kept changing while the library was read")
        throw messages.storeBusy(.voiceMemos)
    }

    // MARK: Files

    struct Entry {
        let recording: VoiceMemosScan.Recording
        let url: URL?
        let identity: NotesFiles.Identity?
        var settled: Bool
    }

    struct Observed {
        let entries: [Entry]
    }

    // The served recordings, sorted by id, each with the state of its file now.
    private func observe(_ scan: VoiceMemosScan) async -> Observed {
        await NotesReader.blocking { [self] in
            let root = folder.standardizedFileURL.resolvingSymlinksInPath()
            let clock = now()
            var chosen: [String: Entry] = [:]
            for recording in scan.recordings {
                let url = recording.path.flatMap { Self.fileURL(of: $0, in: root) }
                let identity = url.flatMap(NotesFiles.Identity.init)
                let entry = Entry(
                    recording: recording, url: url, identity: identity,
                    settled: identity.map { abs(clock.timeIntervalSince($0.modifiedDate)) > settle } ?? false)
                if let held = chosen[recording.id], !Self.prefers(entry, over: held) { continue }
                chosen[recording.id] = entry
            }
            return Observed(entries: chosen.values.sorted { $0.recording.id < $1.recording.id })
        }
    }

    // A file that failed to read counts in the revision until its retry time passes, so the revision moves
    // when the bridge will read the file again.
    private func revision(of observed: Observed, scan: VoiceMemosScan) -> String {
        let failing = decodes.failing(at: now())
        return Canonical.hash([
            "files": observed.entries.map { [$0.recording.id, Self.token($0, failing: failing)] },
            "folders": scan.folders.map(\.fingerprint), "format": VoiceMemosScan.format,
            "recordings": observed.entries.map(\.recording.fingerprint),
        ])
    }

    // A duplicate id is served once: the row with a settled file, then the highest `Z_PK`.
    private static func prefers(_ entry: Entry, over held: Entry) -> Bool {
        if entry.settled != held.settled { return entry.settled }
        return entry.recording.key > held.recording.key
    }

    private static func token(_ entry: Entry, failing: Set<String>) -> String {
        guard let identity = entry.identity else { return "-" }
        guard entry.settled else { return "u" }
        let token = "\(identity.size)|\(identity.modified)"
        return failing.contains(key(identity)) ? "f|" + token : token
    }

    static func key(_ identity: NotesFiles.Identity) -> String {
        "\(identity.path)|\(identity.size)|\(identity.modified)|\(identity.inode)"
    }

    // Only a file name inside the `Recordings` folder: an absolute path keeps its last component, and a path
    // or a link that leads out of the folder finds no file.
    static func fileURL(of path: String, in root: URL) -> URL? {
        let relative = path.hasPrefix("/") ? (path as NSString).lastPathComponent : path
        let url = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        return url.path.hasPrefix(root.path + "/") ? url : nil
    }

    // MARK: Assembling

    private func decoded(_ observed: Observed, scan: VoiceMemosScan) async -> [VoiceMemosRecording] {
        await NotesReader.blocking { [self] in
            observed.entries.map { entry in
                let recording = entry.recording
                let (state, text, locale) = outcome(of: entry)
                let identity = entry.identity
                let recorded = recording.recorded
                let folder = recording.folderKey.flatMap { scan.folderIDs[$0] }
                let etag = Canonical.hash([
                    "duration": Canonical.orNull(recording.duration), "favorite": recording.favorite,
                    "folder": Canonical.orNull(folder),
                    "id": recording.id, "mtime": Canonical.orNull(identity?.modified),
                    "recorded": Canonical.orNull(recorded), "size": Canonical.orNull(identity?.size),
                    "state": state.rawValue, "title": recording.title, "version": recording.version,
                ])
                return VoiceMemosRecording(
                    id: recording.id, title: recording.title, recorded: recorded.map(ReminderDecoding.instant),
                    duration: recording.duration, favorite: recording.favorite, folder: folder, transcript: text,
                    locale: locale,
                    transcriptState: state,
                    changed: identity.map {
                        ReminderDecoding.instant(
                            Date(timeIntervalSince1970: Double($0.modified) / 1e9).timeIntervalSinceReferenceDate)
                    }, etag: etag)
            }
        }
    }

    private func outcome(of entry: Entry) -> (VoiceMemosTranscriptState, String?, String?) {
        guard let url = entry.url, let identity = entry.identity, identity.size > 0, entry.settled else {
            return (.unknown, nil, nil)
        }
        let key = Self.key(identity)
        var result = decodes.value(for: key)
        if result == nil {
            guard allowed(), !decodes.failing(at: now()).contains(key) else { return (.unknown, nil, nil) }
            let fresh = VoiceMemosTranscripts.decode(url)
            afterDecode(entry.recording.id)
            // A file that changed while it was decoded has not settled, and nothing of the decode is kept.
            guard NotesFiles.Identity(url) == identity else { return (.unknown, nil, nil) }
            if fresh == .failed {
                decodes.fail(key, until: now().addingTimeInterval(Self.retryAfter))
            } else {
                decodes.store(fresh, for: key)
            }
            result = fresh
        }
        switch result {
        case .present(let text, let locale): return (.present, text, locale)
        case .noTranscript: return (.none, nil, nil)
        case .unreadable: return (.unreadable, nil, nil)
        case .failed, nil: return (.unknown, nil, nil)
        }
    }

    // MARK: Reading

    func scan() async throws(Unavailable) -> VoiceMemosScan {
        try await NotesReader.blocking { () throws(Unavailable) in try scanNow() }
    }

    private func scanNow() throws(Unavailable) -> VoiceMemosScan {
        guard allowed() else { throw messages.notApproved(.voiceMemos) }
        guard let directory = opendir(folder.path) else { throw missing(errno) }
        closedir(directory)
        let path = folder.appending(path: Self.databaseName, directoryHint: .notDirectory).path
        var info = stat()
        guard stat(path, &info) == 0 else { throw missing(errno) }
        do {
            let database = try ReadOnlyDatabase(path: path, busyTimeout: busyTimeout)
            return try database.read { try VoiceMemosScan.read($0) }
        } catch let error as SQLiteError {
            switch error {
            case .busy, .missing:
                throw messages.storeBusy(.voiceMemos)
            case .denied:
                throw messages.fullDiskAccess(.voiceMemos)
            case .notADatabase:
                Log.voiceMemos.error("The Voice Memos database is not a database")
                throw messages.storeShape(.voiceMemos)
            case .failed(let code, let message):
                Log.voiceMemos.error("The Voice Memos database failed: \(code) \(message, privacy: .public)")
                throw messages.storeShape(.voiceMemos)
            }
        } catch let violation as VoiceMemosScan.Violation {
            Log.voiceMemos.error("The Voice Memos database has \(violation.detail, privacy: .public)")
            throw messages.storeShape(.voiceMemos)
        } catch {
            throw messages.storeShape(.voiceMemos)
        }
    }

    private func missing(_ code: Int32) -> Unavailable {
        switch code {
        case ENOENT, ENOTDIR: messages.storeMissing(.voiceMemos)
        case EPERM, EACCES: messages.fullDiskAccess(.voiceMemos)
        default: messages.storeShape(.voiceMemos)
        }
    }
}

// What decoding each audio file found, kept against the file's path, size, modification time and inode,
// so an unchanged file is decoded once, and the files that could not be read until when they are tried again.
final class VoiceMemosDecodes: Sendable {
    private let known = Mutex<[String: VoiceMemosTranscripts.Decoded]>([:])
    private let failed = Mutex<[String: Date]>([:])

    func fail(_ key: String, until retry: Date) {
        failed.withLock { $0[key] = retry }
    }

    func failing(at moment: Date) -> Set<String> {
        failed.withLock { failed in
            failed = failed.filter { $0.value > moment }
            return Set(failed.keys)
        }
    }

    func value(for key: String) -> VoiceMemosTranscripts.Decoded? {
        known.withLock { $0[key] }
    }

    func store(_ value: VoiceMemosTranscripts.Decoded, for key: String) {
        known.withLock { $0[key] = value }
    }

    func keep(_ keys: Set<String>) {
        known.withLock { known in known = known.filter { keys.contains($0.key) } }
        failed.withLock { failed in failed = failed.filter { keys.contains($0.key) } }
    }
}
