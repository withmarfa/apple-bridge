import AppleBridgeControl
import Foundation
import Synchronization

protocol NotesShortcutRecord: Sendable {
    func hasRun(_ name: String) -> Bool
    func recordRun(_ name: String)
}

struct NotesShortcutFile: NotesShortcutRecord {
    let home: BridgeHome

    func hasRun(_ name: String) -> Bool {
        (try? load())?.contains(name) == true
    }

    func recordRun(_ name: String) {
        do {
            try home.withLock {
                var ran = (try? load()) ?? []
                guard ran.insert(name).inserted else { return }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try home.writeAtomically(encoder.encode(FileContents(ran: ran.sorted())), to: home.notesShortcutFile)
            }
        } catch {
            Log.writes.error("The bridge couldn't record that the Notes shortcut ran")
        }
    }

    private func load() throws -> Set<String> {
        guard let data = try readPrivateFile(home.notesShortcutFile) else { return [] }
        return Set(try JSONDecoder().decode(FileContents.self, from: data).ran)
    }

    private struct FileContents: Codable {
        let ran: [String]
    }
}

// Notes saves some notes again soon after a write, at times seconds later, with nothing a reader sees changed
// (macOS 27.0.1). That changes the etag the write answered, so the bridge also takes the etag it last answered for a
// note while the note it serves is the same apart from its etag and its modified date.
final class NotesAnswers: Sendable {
    private struct Answered {
        let etag: String
        let content: JSONValue
    }

    private static let kept = 512
    private let answered = Mutex<[String: Answered]>([:])

    func remember(_ note: NotesNote) {
        let entry = Answered(etag: note.etag, content: Self.content(note))
        answered.withLock { answered in
            if answered.count >= Self.kept, answered[note.id] == nil, let any = answered.keys.first {
                answered[any] = nil
            }
            answered[note.id] = entry
        }
    }

    func forget() {
        answered.withLock { $0.removeAll() }
    }

    func isCurrent(_ etag: String, for note: NotesNote) -> Bool {
        if note.etag == etag { return true }
        guard let entry = answered.withLock({ $0[note.id] }), entry.etag == etag else { return false }
        return entry.content == Self.content(note)
    }

    private static func content(_ note: NotesNote) -> JSONValue {
        guard case .object(var fields) = JSONValue(encoding: note) else { return .null }
        fields["etag"] = nil
        fields["modified"] = nil
        return .object(fields)
    }
}

final class MemoryShortcutRecord: NotesShortcutRecord {
    private let ran = Mutex<Set<String>>([])

    func hasRun(_ name: String) -> Bool { ran.withLock { $0.contains(name) } }
    func recordRun(_ name: String) { ran.withLock { _ = $0.insert(name) } }
}

// One call is one write, run to its answer on the calling thread; the write queue runs them one at a time.
struct NotesWriteEngine: Sendable {
    let reader: NotesReader
    let system: NotesWriting
    let limit: any WriteLimit
    let journal: any CreateJournal
    let record: any NotesShortcutRecord
    var approval = WriteApproval { true }
    var readBack = ReadBack()
    var outsideLimit = RefusalCount()
    var now: @Sendable () -> Date = { Date() }
    var pause: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var answers = NotesAnswers()

    var messages: AvailabilityMessages { reader.messages }

    static let maximumText = 16 * 1024
    static let maximumTitle = 200
    static let maximumItem = 1000
    static let maximumTag = 64
    // Find Notes in the shortcut matches every note whose title holds the title, and the shortcut reads each one's
    // name and folder, so a title many notes hold can outlast the write deadline.
    static let maximumCandidates = 50
    // A note Notes made for a create whose first try's answer was lost: made at most this long before that try's
    // shortcut started.
    static let createSlack: TimeInterval = 30
    // Shortcuts' Find Notes missed a note 2.2 seconds after Notes first saved it (macOS 27.0.1).
    static let shortcutFindsNewNotes: TimeInterval = 5
    // Shortcuts' Find Notes found nothing for its first searches after Notes opened: 11 seconds after, in one run
    // (macOS 27.0.1).
    static let shortcutFindsNotesAfterLaunch: TimeInterval = 30

    // How long a write waits for its change to show in the database, counting the reads themselves.
    struct ReadBack: Sendable {
        var limit: Duration = .seconds(6)
        var interval: Duration = .milliseconds(250)
    }

    struct Stop: Error {
        let answer: WriteAnswer
        var retry = false

        init(_ answer: WriteAnswer, retry: Bool = false) {
            self.answer = answer
            self.retry = retry
        }

        static func refused(_ code: Refusal, _ message: String) -> Stop {
            Stop(.refused(code, message))
        }
    }

    func perform(_ command: NotesWriteCommand) -> WriteAnswer {
        approval.write { answer(command) } ?? .unavailable(messages.notApproved(.notes))
    }

    private func answer(_ command: NotesWriteCommand) -> WriteAnswer {
        do throws(Stop) {
            switch command {
            case .create(let request, let folder, let title, let text, let format):
                return try create(request: request, folder: folder, title: title, text: text, format: format)
            case .append(_, let id, let etag, let text, let format):
                return try add(text, to: id, etag: etag, format: format, atStart: false)
            case .prepend(_, let id, let etag, let text, let format):
                return try add(text, to: id, etag: etag, format: format, atStart: true)
            case .addChecklistItem(_, let id, let etag, let item):
                return try addChecklistItem(item, to: id, etag: etag)
            case .pin(_, let id, let etag, let pinned):
                return try pin(id, etag: etag, pinned: pinned)
            case .tag(_, let id, let etag, let name, let adds):
                return try tag(id, etag: etag, name: name, adds: adds)
            case .move(_, let id, let etag, let folder):
                return try move(id, etag: etag, to: folder)
            case .delete(_, let id, let etag):
                return try delete(id, etag: etag)
            case .restore(_, let id, let folder):
                return try restore(id, to: folder)
            }
        } catch {
            return error.answer
        }
    }

    // MARK: Create

    private func create(
        request: String, folder folderID: String, title: String, text: String, format: NotesTextFormat
    ) throws(Stop) -> WriteAnswer {
        if let recorded = try journaled(request) {
            let state = try current()
            if !recorded.id.isEmpty {
                if let note = state.live(recorded.id) {
                    return try made(note, in: state, "already", saved: false)
                }
                if state.deleted(recorded.id) != nil {
                    return .ok(["id": .string(recorded.id), "made": "deleted", "note": .null])
                }
            } else if let saved = recorded.saved {
                let found = Self.created(
                    title: title, in: folderID, by: state, since: saved.addingTimeInterval(-Self.createSlack),
                    except: [])
                if found.count > 1 { throw Stop(.notesOutcomeUnknown) }
                if let note = found.first {
                    recordSaved(request, note.id)
                    return try made(note, in: state, "already", saved: false)
                }
            }
            if recorded.mayStillShow(at: now()) {
                throw Stop(recorded.id.isEmpty ? .notesOutcomeUnknown : .notesOutcomeUnknown(id: recorded.id))
            }
        }

        let checked = try current()
        _ = try writableFolder(folderID, in: checked, account: nil)
        if let problem = Self.titleProblem(title, format: format) { throw .refused(.invalidTitle, problem) }
        if let problem = Self.textProblem(text, empty: true) { throw .refused(.invalidText, problem) }
        _ = try createTarget(folderID, title: title, in: checked)
        try shortcutReady()
        // Asking Shortcuts takes time, so the checks run again on the state the shortcut meets.
        let state = try current()
        let name = try createTarget(folderID, title: title, in: state)

        let body =
            switch format {
            case .markdown: "# \(title)" + (text.isEmpty ? "" : "\n\n" + text)
            case .text: title + (text.isEmpty ? "" : "\n" + text)
            }
        let before = Set(state.scan.notes.map(\.id) + state.scan.deleted.map(\.id))
        do {
            try journal.record(request, kind: .note, identifier: "", at: now())
        } catch {
            throw Stop(
                .unavailable(messages.writeFailed("The bridge can't keep its record of creates (journal.json).")))
        }
        let operation: NotesShortcut.Operation = format == .markdown ? .createMarkdown : .createText
        try runShortcut(NotesShortcut.input(operation, folder: name, text: body)) { recordSaved(request, "") }
        recordSaved(request, "")

        let found = try settled { () throws(Stop) -> (notes: [NotesScan.Note], served: NotesServedNote?) in
            let state = try current(saved: true)
            let notes = Self.created(title: title, in: folderID, by: state, since: nil, except: before)
            guard notes.count == 1, let note = notes.first else { return (notes, nil) }
            return (notes, try serve(note, in: state, saved: true))
        } until: {
            !$0.notes.isEmpty
        }
        guard found.notes.count == 1, let served = found.served else {
            Log.writes.error("A created note didn't show in Notes in time, or showed more than once")
            throw Stop(.notesOutcomeUnknown)
        }
        recordSaved(request, served.note.id)
        record.recordRun(BridgePermission.notesShortcutName)
        Log.writes.info("Created a note")
        return .ok(["id": .string(served.note.id), "made": "new", "note": answer(served)])
    }

    // The name of the folder a create through the shortcut may name.
    private func createTarget(_ folderID: String, title: String, in state: State) throws(Stop) -> String {
        let name = try writableFolder(folderID, in: state, account: nil).folder.name
        let others = state.named.filter {
            $0.folder.id != folderID && Self.fold($0.folder.name).contains(Self.fold(name))
        }
        guard others.isEmpty else {
            throw .refused(
                .folderNameNotUnique,
                "Another folder's name holds the name \"\(name)\", so Notes can't tell which folder is meant. "
                    + "Rename one of them in Notes.")
        }
        guard Self.titleIsUnique(title, folderName: name, in: state, except: nil) else {
            throw .refused(
                .titleNotUnique,
                "A note in a folder named \"\(name)\" already has this title. The bridge writes only to a note "
                    + "whose title is unique in folders of its name.")
        }
        return name
    }

    private func made(_ note: NotesScan.Note, in state: State, _ made: String, saved: Bool) throws(Stop) -> WriteAnswer
    {
        let served = try serve(note, in: state, saved: saved)
        return .ok(["id": .string(note.id), "made": .string(made), "note": answer(served)])
    }

    static func created(
        title: String, in folder: String, by state: State, since: Date?, except before: Set<String>
    ) -> [NotesScan.Note] {
        state.scan.notes.filter { note in
            !before.contains(note.id) && note.folder == folder && fold(note.title) == fold(title)
                && (since.map { since in (note.created ?? 0) >= since.timeIntervalSinceReferenceDate } ?? true)
        }
    }

    // MARK: Changes through the shortcut

    private func add(
        _ text: String, to id: String, etag: String, format: NotesTextFormat, atStart: Bool
    ) throws(Stop) -> WriteAnswer {
        let state = try current()
        let (_, before) = try target(id, etag: etag, in: state)
        if let problem = Self.textProblem(text, empty: false) { throw .refused(.invalidText, problem) }
        guard let body = before.body else { throw .refused(.unreadableNote, Self.unreadable) }
        let operation: NotesShortcut.Operation =
            switch (atStart, format) {
            case (false, .text): .append
            case (false, .markdown): .appendMarkdown
            case (true, .text): .prepend
            case (true, .markdown): .prependMarkdown
            }
        // A Markdown line added straight after the note's last line can lose its style (macOS 27.0.1).
        let sent = format == .markdown && !atStart ? "\n" + text : text
        let after = try throughShortcut(id, etag: etag, in: state, operation, text: sent) { after in
            guard let added = after.body else { return false }
            return atStart
                ? NotesReadBack.prepended(text, markdown: format == .markdown, before: body, after: added)
                : NotesReadBack.appended(text, markdown: format == .markdown, before: body, after: added)
        }
        Log.writes.info("\(atStart ? "Prepended to" : "Appended to", privacy: .public) a note")
        return changed(after)
    }

    private func addChecklistItem(_ item: String, to id: String, etag: String) throws(Stop) -> WriteAnswer {
        let state = try current()
        let (_, before) = try target(id, etag: etag, in: state)
        if let problem = Self.itemProblem(item) { throw .refused(.invalidItem, problem) }
        guard let body = before.body else { throw .refused(.unreadableNote, Self.unreadable) }
        let count = NotesReadBack.openItems(item, in: body)
        let after = try throughShortcut(id, etag: etag, in: state, .addChecklistItem, text: item) { after in
            after.body.map { NotesReadBack.openItems(item, in: $0) > count } ?? false
        }
        Log.writes.info("Added a checklist item to a note")
        return changed(after)
    }

    private func pin(_ id: String, etag: String, pinned: Bool) throws(Stop) -> WriteAnswer {
        let state = try current()
        let (_, before) = try target(id, etag: etag, in: state)
        if before.note.pinned == pinned { return unchanged(before) }
        let after = try throughShortcut(id, etag: etag, in: state, pinned ? .pin : .unpin) {
            $0.note.pinned == pinned
        }
        Log.writes.info("\(pinned ? "Pinned" : "Unpinned", privacy: .public) a note")
        return changed(after)
    }

    private func tag(_ id: String, etag: String, name: String, adds: Bool) throws(Stop) -> WriteAnswer {
        let state = try current()
        let (_, before) = try target(id, etag: etag, in: state)
        if let problem = Self.tagProblem(name) { throw .refused(.invalidTag, problem) }
        guard let body = before.body else { throw .refused(.unreadableNote, Self.unreadable) }
        let key = Self.fold(name)
        let holds = { (served: NotesServedNote) in served.note.tags.contains { Self.fold($0) == key } }
        if holds(before) == adds { return unchanged(before) }
        // Remove Tags removed the whole paragraph that held the tag (macOS 27.0.1).
        let shared = body.paragraphs.contains { paragraph in
            paragraph.tags.contains { Self.fold($0) == key }
                && (paragraph.holdsMore || paragraph.tags.contains { Self.fold($0) != key })
        }
        if !adds, shared {
            throw .refused(
                .tagNotAlone,
                "The tag shares a line with other text or tags in the note. Notes removes the whole line that holds "
                    + "a tag, so the bridge removes a tag only from a line that holds nothing else.")
        }
        let after = try throughShortcut(id, etag: etag, in: state, adds ? .addTag : .removeTag, tag: name) {
            holds($0) == adds
        }
        Log.writes.info("\(adds ? "Added a tag to" : "Removed a tag from", privacy: .public) a note")
        return changed(after)
    }

    private func throughShortcut(
        _ id: String, etag: String, in state: State, _ operation: NotesShortcut.Operation, text: String = "",
        tag: String = "", until shown: (NotesServedNote) -> Bool
    ) throws(Stop) -> NotesServedNote {
        let (checked, _) = try shortcutTarget(id, etag: etag, in: state)
        // A note made on a device whose clock runs ahead has a creation date after now.
        if let created = checked.created,
            abs(now().timeIntervalSinceReferenceDate - created) < Self.shortcutFindsNewNotes
        {
            throw Stop(.unavailable(messages.noteSettling()))
        }
        try shortcutReady()
        // Asking Shortcuts takes time, so the checks run again on the state the shortcut meets.
        let (note, folder) = try shortcutTarget(id, etag: etag, in: try current())
        try runShortcut(NotesShortcut.input(operation, title: note.title, folder: folder, text: text, tag: tag))
        let after = try settled { () throws(Stop) -> NotesServedNote? in
            let state = try current(saved: true)
            guard let found = state.live(id) else { return nil }
            return try serve(found, in: state, saved: true)
        } until: {
            $0.map(shown) ?? false
        }
        guard let after, shown(after) else {
            Log.writes.error("A write through the Notes shortcut didn't show in Notes in time")
            throw Stop(.notesOutcomeUnknown)
        }
        record.recordRun(BridgePermission.notesShortcutName)
        return after
    }

    // The note the shortcut may change, and its folder's name.
    private func shortcutTarget(_ id: String, etag: String, in state: State) throws(Stop) -> (NotesScan.Note, String) {
        let (note, _) = try target(id, etag: etag, in: state)
        guard let folder = state.folder(note.folder) else {
            throw .refused(.folderNotFound, "The note's folder isn't one the bridge writes to.")
        }
        let name = folder.folder.name
        guard Self.titleIsUnique(note.title, folderName: name, in: state, except: note.id) else {
            throw .refused(
                .titleNotUnique,
                "Another note in a folder named \"\(name)\" has the same title. The bridge writes only to a note "
                    + "whose title is unique in folders of its name.")
        }
        guard Self.candidates(for: note.title, in: state) <= Self.maximumCandidates else {
            throw .refused(
                .titleTooCommon,
                "More than \(Self.maximumCandidates) notes have a title that holds this note's title, too many for "
                    + "the shortcut to search in time. Give the note a more distinct title in Notes.")
        }
        return (note, name)
    }

    // `ifUnknown` runs when the shortcut may have run, before the bridge answers.
    private func runShortcut(_ input: String, ifUnknown: () -> Void = {}) throws(Stop) {
        switch system.runShortcut(BridgePermission.notesShortcutName, input) {
        case .started:
            return
        case .refused:
            throw Stop(.unavailable(messages.writeFailed("macOS didn't start the shortcut.")))
        case .unknown:
            Log.writes.error("Opening the Notes shortcut didn't finish in time")
            ifUnknown()
            throw Stop(.notesOutcomeUnknown)
        }
    }

    // MARK: Changes through AppleScript

    private func move(_ id: String, etag: String, to folderID: String) throws(Stop) -> WriteAnswer {
        let state = try current()
        let (note, before) = try target(id, etag: etag, in: state)
        let folder = try writableFolder(folderID, in: state, account: note.account)
        if note.folder == folderID { return unchanged(before) }
        guard let from = state.folder(note.folder) else {
            throw .refused(.folderNotFound, "The note's folder isn't one the bridge writes to.")
        }
        try automationReady()
        let store = try storeIdentifier()
        try runScript(
            NotesScripts.move,
            [
                NotesScripts.objectID(store: store, entity: "ICNote", key: note.key), note.title,
                NotesScripts.objectID(store: store, entity: "ICFolder", key: from.folder.key),
                NotesScripts.objectID(store: store, entity: "ICFolder", key: folder.folder.key),
            ], note: id)
        let after = try settled { () throws(Stop) -> NotesServedNote? in
            let state = try current(saved: true)
            guard let found = state.live(id), found.folder == folderID else { return nil }
            return try serve(found, in: state, saved: true)
        } until: {
            $0 != nil
        }
        guard let after else {
            Log.writes.error("A moved note didn't show in its new folder in time")
            throw Stop(.notesOutcomeUnknown)
        }
        Log.writes.info("Moved a note")
        return changed(after)
    }

    private func delete(_ id: String, etag: String) throws(Stop) -> WriteAnswer {
        let state = try current()
        if state.live(id) == nil, state.deleted(id) != nil { return .ok(["deleted": true]) }
        let (note, _) = try target(id, etag: etag, in: state)
        guard let from = state.folder(note.folder), let trash = state.recentlyDeleted(of: note.account) else {
            throw .refused(.folderNotFound, "Notes has no Recently Deleted folder for the note's account.")
        }
        try automationReady()
        let store = try storeIdentifier()
        try runScript(
            NotesScripts.delete,
            [
                NotesScripts.objectID(store: store, entity: "ICNote", key: note.key), note.title,
                NotesScripts.objectID(store: store, entity: "ICFolder", key: from.folder.key),
                NotesScripts.objectID(store: store, entity: "ICFolder", key: trash.folder.key),
            ], note: id)
        let gone = try settled { () throws(Stop) -> Bool in
            let state = try current(saved: true)
            return state.live(id) == nil && state.deleted(id) != nil
        } until: {
            $0
        }
        guard gone else {
            Log.writes.error("A deleted note didn't show in Recently Deleted in time")
            throw Stop(.notesOutcomeUnknown)
        }
        Log.writes.info("Deleted a note")
        return .ok(["deleted": true])
    }

    private func restore(_ id: String, to folderID: String) throws(Stop) -> WriteAnswer {
        let state = try current()
        if let live = state.live(id) {
            let served = try serve(live, in: state, saved: false)
            return .ok(["note": answer(served), "restored": "already"])
        }
        guard let note = state.deleted(id), let from = state.anyFolder(note.folder) else {
            throw Stop(.notFound("Notes no longer holds this deleted note."))
        }
        guard !note.shared else { throw .refused(.sharedNote, Self.sharedNote) }
        guard !note.locked else { throw .refused(.lockedNote, Self.lockedNote) }
        let folder = try writableFolder(folderID, in: state, account: note.account)
        try automationReady()
        let store = try storeIdentifier()
        try runScript(
            NotesScripts.restore,
            [
                NotesScripts.objectID(store: store, entity: "ICNote", key: note.key), note.title,
                NotesScripts.objectID(store: store, entity: "ICFolder", key: from.folder.key),
                NotesScripts.objectID(store: store, entity: "ICFolder", key: folder.folder.key),
            ], note: id)
        let after = try settled { () throws(Stop) -> NotesServedNote? in
            let state = try current(saved: true)
            guard let found = state.live(id), found.folder == folderID else { return nil }
            return try serve(found, in: state, saved: true)
        } until: {
            $0 != nil
        }
        guard let after else {
            Log.writes.error("A restored note didn't show in its folder in time")
            throw Stop(.notesOutcomeUnknown)
        }
        Log.writes.info("Restored a note")
        return .ok(["note": answer(after), "restored": "now"])
    }

    // Only the scripts' own refusals and macOS's refusal of the Apple event prove nothing was written; any other
    // failure is read back like a script that finished.
    private func runScript(_ source: String, _ arguments: [String], note id: String) throws(Stop) {
        switch system.runScript(source, arguments, NotesScripts.timeout) {
        case .finished:
            return
        case .failed(let number?) where NotesScripts.Refusal(rawValue: number) != nil:
            switch NotesScripts.Refusal(rawValue: number) {
            case .sharedNote?: throw .refused(.sharedNote, Self.sharedNote)
            case .locked?: throw .refused(.lockedNote, Self.lockedNote)
            case .sharedFolder?: throw .refused(.sharedFolder, Self.sharedFolder)
            case .missing?:
                throw Stop(.unavailable(messages.writeFailed("Notes couldn't find the note or the folder.")))
            default:
                let state = try current()
                let current = try state.live(id).map { note throws(Stop) in try serve(note, in: state, saved: false) }
                throw Stop(
                    .conflict(
                        "The note changed in Notes while the bridge was checking it. Nothing was written.",
                        note: current?.note))
            }
        case .failed(NotesScripts.notPermitted?):
            throw Stop(.unavailable(messages.notesAutomation(.denied)))
        case .failed, .timedOut:
            Log.writes.error("A script for Notes failed or timed out; reading back")
        }
    }

    // MARK: Checks

    // A note the plugin may change, with the etag sent.
    private func target(_ id: String, etag: String, in state: State) throws(Stop) -> (NotesScan.Note, NotesServedNote) {
        guard let note = state.live(id) else {
            if state.deleted(id) != nil {
                throw Stop(.notFound("The note is in Recently Deleted. Restore it before changing it."))
            }
            throw Stop(.notFound("Notes has no such note. It may have been deleted."))
        }
        guard !note.shared else { throw .refused(.sharedNote, Self.sharedNote) }
        guard !note.locked else { throw .refused(.lockedNote, Self.lockedNote) }
        try inLimit(note.folder, name: state.folder(note.folder)?.folder.name)
        let served = try serve(note, in: state, saved: false)
        guard answers.isCurrent(etag, for: served.note) else {
            throw Stop(.conflict("The note changed since it was read. Nothing was written.", note: served.note))
        }
        return (note, served)
    }

    private func writableFolder(_ id: String, in state: State, account: String?) throws(Stop) -> NotesScan.FolderRow {
        guard let folder = state.folder(id) else {
            throw .refused(
                .folderNotFound,
                "Notes has no folder with the identifier \(id) that holds notes, outside Recently Deleted.")
        }
        guard !folder.folder.shared else { throw .refused(.sharedFolder, Self.sharedFolder) }
        if let account, folder.folder.account != account {
            throw .refused(
                .otherAccount,
                "The folder is in another account. Notes copies a note between accounts, so the bridge doesn't "
                    + "move one there.")
        }
        try inLimit(id, name: folder.folder.name)
        return folder
    }

    private func inLimit(_ folder: String, name: String?) throws(Stop) {
        let allowed: Set<String>?
        do {
            allowed = try limit.lists()
        } catch {
            throw Stop(.unavailable(messages.writeFailed(WriteEngine.limitUnreadable)))
        }
        if let allowed, !allowed.contains(folder) {
            let count = outsideLimit.add()
            Log.writes.notice("Refused a write outside the owner's limit (\(count) since the bridge started)")
            let named = name.map { "The folder \"\($0)\"" } ?? "The folder"
            throw .refused(
                .outsideLimit,
                "\(named) is outside the folders this plugin may write. Change the limit with apple-bridge limit.")
        }
    }

    private func shortcutReady() throws(Stop) {
        guard let installed = system.installedShortcuts() else {
            throw Stop(.unavailable(messages.writeFailed("The bridge couldn't ask Shortcuts for its shortcuts.")))
        }
        guard installed.contains(BridgePermission.notesShortcutName) else {
            throw Stop(.unavailable(messages.shortcutMissing(BridgePermission.notesShortcutName)))
        }
        try notesRunning()
        guard notesWarmUp() == 0 else { throw Stop(.unavailable(messages.notesWarmingUp())) }
    }

    // The seconds left until Shortcuts' Find Notes can be trusted, counted from when Notes started.
    func notesWarmUp() -> TimeInterval {
        guard let started = system.notesStartedAt() else { return 0 }
        return max(0, Self.shortcutFindsNotesAfterLaunch - now().timeIntervalSince(started))
    }

    private func automationReady() throws(Stop) {
        try notesRunning()
        let state = system.automation(false)
        guard state == .granted else { throw Stop(.unavailable(messages.notesAutomation(state))) }
    }

    // Shortcuts' Find Notes finds nothing while Notes is closed (macOS 27.0.1).
    private func notesRunning() throws(Stop) {
        guard system.notesIsRunning() else {
            system.launchNotes()
            throw Stop(.unavailable(messages.notesStarting()))
        }
    }

    // MARK: Reading

    struct State {
        let scan: NotesScan

        func live(_ id: String) -> NotesScan.Note? { scan.notes.first { $0.id == id } }
        func deleted(_ id: String) -> NotesScan.Note? { scan.deleted.first { $0.id == id } }
        // A folder the library serves.
        func folder(_ id: String) -> NotesScan.FolderRow? { scan.allFolders.first { $0.folder.id == id && $0.served } }
        func anyFolder(_ id: String) -> NotesScan.FolderRow? {
            scan.allFolders.first { $0.folder.id == id && $0.live }
        }
        // Every folder Shortcuts may match by name. A write never targets a note in Recently Deleted.
        var named: [NotesScan.FolderRow] { scan.allFolders.filter { $0.live && !$0.recentlyDeleted } }
        // Every note Shortcuts' Find Notes may match, served or not.
        var findable: [NotesScan.Note] { scan.notes + scan.deleted + scan.unserved }
        func recentlyDeleted(of account: String?) -> NotesScan.FolderRow? {
            scan.allFolders.first { $0.live && $0.recentlyDeleted && $0.folder.account == account }
        }
    }

    func snapshot() -> State? {
        try? current()
    }

    func served(_ id: String) -> NotesServedNote? {
        guard let state = snapshot(), let note = state.live(id) else { return nil }
        return try? serve(note, in: state, saved: false)
    }

    private func current(saved: Bool = false) throws(Stop) -> State {
        let reader = reader
        return State(scan: try read(saved: saved) { () async throws(Unavailable) in try await reader.scan() })
    }

    private func serve(_ note: NotesScan.Note, in state: State, saved: Bool) throws(Stop) -> NotesServedNote {
        let reader = reader
        let scan = state.scan
        return try read(saved: saved) { () async throws(Unavailable) in try await reader.served(note, in: scan) }
    }

    func storeIdentifier() throws(Stop) -> String {
        let reader = reader
        guard let id = try read(saved: false, { () async throws(Unavailable) in try await reader.storeIdentifier() })
        else { throw Stop(.unavailable(messages.storeShape(.notes))) }
        return id
    }

    // The reader is async and a write runs on the write queue's thread, which may block.
    private func read<Value: Sendable>(
        saved: Bool, _ body: @escaping @Sendable () async throws(Unavailable) -> Value
    ) throws(Stop) -> Value {
        let result = Mutex<Result<Value, Unavailable>?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task {
            let value: Result<Value, Unavailable>
            do throws(Unavailable) {
                value = .success(try await body())
            } catch {
                value = .failure(error)
            }
            result.withLock { $0 = value }
            done.signal()
        }
        done.wait()
        switch result.withLock({ $0 }) {
        case .success(let value)?:
            return value
        case .failure(let error)?:
            guard saved else { throw Stop(.unavailable(error)) }
            Log.writes.error("A read after a write failed: \(error.reason.rawValue, privacy: .public)")
            throw Stop(.notesOutcomeUnknown, retry: error.retry)
        case nil:
            throw Stop(.notesOutcomeUnknown)
        }
    }

    // A read that may succeed if made again counts as one where the change doesn't show yet.
    private func settled<Value>(_ read: () throws(Stop) -> Value, until done: (Value) -> Bool) throws(Stop) -> Value {
        let end = ContinuousClock.now + readBack.limit
        var last: Value?
        while true {
            do throws(Stop) {
                let value = try read()
                if done(value) { return value }
                last = value
            } catch {
                guard error.retry else { throw error }
            }
            guard ContinuousClock.now < end else { break }
            pause(readBack.interval / .seconds(1))
        }
        guard let last else { throw Stop(.notesOutcomeUnknown) }
        return last
    }

    private func journaled(_ request: String) throws(Stop) -> JournalEntry? {
        do {
            return try journal.entry(for: request, kind: .note)
        } catch {
            throw Stop(
                .unavailable(messages.writeFailed("The bridge can't read its record of creates (journal.json).")))
        }
    }

    private func recordSaved(_ request: String, _ id: String) {
        do {
            try journal.recordSaved(request, kind: .note, identifier: id, at: now())
        } catch {
            Log.writes.error("The bridge couldn't record a create of a note")
        }
    }

    private func changed(_ note: NotesServedNote) -> WriteAnswer {
        .ok(["changed": true, "note": answer(note)])
    }

    private func unchanged(_ note: NotesServedNote) -> WriteAnswer {
        .ok(["changed": false, "note": answer(note)])
    }

    private func answer(_ served: NotesServedNote) -> JSONValue {
        answers.remember(served.note)
        return JSONValue(encoding: served.note)
    }

    // MARK: Values

    // How Notes and Shortcuts may compare names: without case, diacritics or width.
    static func fold(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    // Shortcuts finds the note by its title and its folder's name, and the guard in the shortcut refuses unless it
    // finds exactly one.
    static func titleIsUnique(_ title: String, folderName: String, in state: State, except id: String?) -> Bool {
        let folders = Set(
            state.scan.allFolders.filter { !$0.recentlyDeleted && fold($0.folder.name) == fold(folderName) }
                .map(\.folder.id))
        return !state.findable.contains {
            $0.id != id && folders.contains($0.folder) && fold($0.title) == fold(title)
        }
    }

    // Every note whose title holds `title`, as Find Notes in the shortcut may match it.
    static func candidates(for title: String, in state: State) -> Int {
        let key = fold(title)
        return state.findable.count { fold($0.title).contains(key) }
    }

    static func titleProblem(_ title: String, format: NotesTextFormat) -> String? {
        guard (1...maximumTitle).contains(title.count) else {
            return "A title is 1 to \(maximumTitle) characters."
        }
        guard title == title.trimmingCharacters(in: .whitespacesAndNewlines), oneLine(title) else {
            return "A title is one line, with no space at either end."
        }
        if format == .markdown, title.contains(where: { "\\*_`[]<>#~|&".contains($0) }) {
            return "A Markdown title can't hold any of \\ * _ ` [ ] < > # ~ | &. Send the note as text to use them."
        }
        return nil
    }

    static func textProblem(_ text: String, empty: Bool) -> String? {
        if !empty, text.allSatisfy(\.isWhitespace) { return "The text is empty." }
        guard text.utf8.count <= maximumText else { return "The text is over \(maximumText) bytes of UTF-8." }
        guard !text.unicodeScalars.contains(where: { $0.value == 0 || $0 == "\u{FFFC}" }) else {
            return "The text holds a character Notes keeps for attachments."
        }
        return nil
    }

    static func itemProblem(_ item: String) -> String? {
        guard (1...maximumItem).contains(item.count), item == item.trimmingCharacters(in: .whitespacesAndNewlines),
            oneLine(item)
        else {
            return "A checklist item is one line of 1 to \(maximumItem) characters, with no space at either end."
        }
        return nil
    }

    static func tagProblem(_ name: String) -> String? {
        guard (1...maximumTag).contains(name.count),
            name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
            name.contains(where: \.isLetter)
        else {
            return "A tag is 1 to \(maximumTag) letters, digits, hyphens and underscores, with at least one letter "
                + "and without the #."
        }
        return nil
    }

    private static func oneLine(_ text: String) -> Bool {
        !text.contains(where: \.isNewline)
            && !text.unicodeScalars.contains { $0.properties.generalCategory == .control || $0 == "\u{FFFC}" }
    }

    private static let sharedNote = "The note is shared, and the bridge never writes to a shared note."
    private static let sharedFolder = "The folder is shared, and the bridge never writes to a shared folder."
    private static let lockedNote = "The note is locked, and the bridge never writes to a locked note."
    private static let unreadable =
        "The bridge can't read this note's text, so it can't check the change. Change it in Notes."
}

// How a change through the shortcut shows in the note's paragraphs. Notes renders Markdown its own way, so the
// bridge looks for the request's words, in order, where the change should be.
enum NotesReadBack {
    static func appended(_ text: String, markdown: Bool, before: NotesBody, after: NotesBody) -> Bool {
        let old = before.lines
        let new = after.lines
        guard new.count > old.count, Array(new.prefix(old.count)) == old else { return false }
        return holds(words(in: text, markdown: markdown), in: Array(new.dropFirst(old.count)))
    }

    static func prepended(_ text: String, markdown: Bool, before: NotesBody, after: NotesBody) -> Bool {
        let old = before.lines
        let new = after.lines
        guard let title = old.first else { return false }
        let rest = Array(old.dropFirst())
        guard new.count > old.count, new.first == title, Array(new.suffix(rest.count)) == rest else { return false }
        return holds(words(in: text, markdown: markdown), in: Array(new.dropFirst().dropLast(rest.count)))
    }

    static func openItems(_ item: String, in body: NotesBody) -> Int {
        let key = NotesWriteEngine.fold(item)
        return body.paragraphs.filter { $0.checklist && !$0.checked && NotesWriteEngine.fold($0.text) == key }.count
    }

    private static func holds(_ wanted: [String], in lines: [String]) -> Bool {
        var found = words(in: lines.joined(separator: "\n"), markdown: false)[...]
        for word in wanted {
            guard let index = found.firstIndex(of: word) else { return false }
            found = found[found.index(after: index)...]
        }
        return true
    }

    // The words of the text, without what Notes turns into style: link destinations, list and checklist markers,
    // and tables, which become attachments.
    static func words(in text: String, markdown: Bool) -> [String] {
        var lines: [String] = []
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var line = String(line)
            if markdown {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("|") { continue }
                line = line.replacing(#/!\[[^\]]*\]\([^)]*\)/#, with: "")
                line = line.replacing(#/\]\([^)]*\)/#, with: "]")
                line = line.replacing(#/^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?/#, with: "")
            }
            lines.append(line)
        }
        var words: [String] = []
        var word = ""
        for character in lines.joined(separator: "\n") {
            if character.isLetter || character.isNumber {
                word.append(character)
            } else if !word.isEmpty {
                words.append(NotesWriteEngine.fold(word))
                word = ""
            }
        }
        if !word.isEmpty { words.append(NotesWriteEngine.fold(word)) }
        return words
    }
}
