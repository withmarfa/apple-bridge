import AppleBridgeControl
import Foundation
import TopoText

// What a write reads of one note: the note as the library serves it, and its paragraphs to read a write back.
struct NotesServedNote: Sendable {
    let note: NotesNote
    // `nil` when the note is locked or its text can't be decoded.
    let body: NotesBody?
}

struct NotesBody: Sendable, Equatable {
    struct Paragraph: Sendable, Equatable {
        // U+FFFC stands for each attachment, as in TopoText.
        let text: String
        let checklist: Bool
        let checked: Bool
        // The names of the tags the paragraph holds.
        let tags: [String]
        // Whether the paragraph holds anything besides its tags and white space.
        let holdsMore: Bool
    }

    let paragraphs: [Paragraph]
    let tags: [String]

    init(_ content: TopoText.Note.Content, tags: [String]) {
        paragraphs = content.paragraphs.map { paragraph in
            var names: [String] = []
            var more = false
            for run in paragraph.runs {
                if let attachment = run.attachment {
                    if attachment.kind == .hashtag,
                        let tag = attachment.displayText.flatMap(TopoText.Note.Tag.init)
                    {
                        names.append(tag.name)
                    } else {
                        more = true
                    }
                } else if !run.text.allSatisfy(\.isWhitespace) {
                    more = true
                }
            }
            return Paragraph(
                text: paragraph.text, checklist: paragraph.style.kind == .checklist,
                checked: paragraph.style.isChecked, tags: names, holdsMore: more)
        }
        self.tags = tags
    }

    // The paragraphs' text without the empty paragraphs at the end, which Notes adds and drops as it edits.
    var lines: [String] {
        var lines = paragraphs.map(\.text)
        while let last = lines.last, last.allSatisfy(\.isWhitespace) { lines.removeLast() }
        return lines
    }
}

extension NotesReader {
    /// The note as the library would serve it now, with the same etag.
    ///
    /// Throws `store_busy` while an attachment file of the note is still being hashed, as the library does.
    func served(_ note: NotesScan.Note, in scan: NotesScan) async throws(Unavailable) -> NotesServedNote {
        let index = try await fileIndex(of: scan)
        var content: TopoText.Note.Content?
        if !note.locked {
            do {
                content = try await store.withSnapshot { snapshot in try Self.content(of: note.id, in: snapshot) }
            } catch {
                throw unavailable(error)
            }
        }
        let rendered = content.map(NotesRendered.init)
        let listed = note.locked ? [] : NotesRendered.listed(index.notes[note.id]?.rows ?? [], in: rendered)
        var unreadable: Set<NotesUnreadable> = []
        if !note.locked && rendered == nil { unreadable.insert(.body) }
        var missing: [String] = []
        for id in listed {
            guard let url = index.urls[id] else {
                missing.append(id)
                continue
            }
            let observation = await Self.blocking { [hashes, willHash] in
                hashes.observe(url, start: .any, willHash: willHash)
            }
            switch observation.outcome {
            case .ready: break
            case .pending: throw messages.storeBusy(.notes)
            case .absent, .unsettled: missing.append(id)
            case .failed: unreadable.insert(.attachments)
            }
        }
        if !missing.isEmpty { unreadable.insert(.attachments) }
        let served = NotesNote(
            id: note.id, account: note.account, folder: note.folder, title: note.title, body: rendered?.body,
            created: note.created.map(ReminderDecoding.instant), modified: note.modified.map(ReminderDecoding.instant),
            pinned: note.pinned, locked: note.locked, shared: note.shared, tags: rendered?.tags ?? [],
            links: rendered?.links ?? [], unreadable: unreadable.sorted(),
            etag: missing.isEmpty ? note.etag : Canonical.hash(["etag": note.etag, "missing": missing.sorted()]))
        return NotesServedNote(
            note: served, body: content.map { NotesBody($0, tags: rendered?.tags ?? []) })
    }

    // The store's own identifier, which AppleScript's object specifiers carry.
    func storeIdentifier() async throws(Unavailable) -> String? {
        let path = folder.appending(path: Self.databaseName, directoryHint: .notDirectory).path
        let timeout = busyTimeout
        let messages = messages
        return try await Self.blocking { () throws(Unavailable) -> String? in
            do {
                let database = try ReadOnlyDatabase(path: path, busyTimeout: timeout)
                return try database.read { database in
                    let tables = try database.rows("SELECT name FROM sqlite_master WHERE type = 'table'")
                    guard tables.contains(where: { $0[0].text == "Z_METADATA" }) else { return nil }
                    return try database.rows("SELECT Z_UUID FROM Z_METADATA LIMIT 1").first?.first?.text
                }
            } catch let error as SQLiteError {
                switch error {
                case .busy, .missing: throw messages.storeBusy(.notes)
                case .denied: throw messages.fullDiskAccess(.notes)
                default: throw messages.storeShape(.notes)
                }
            } catch {
                throw messages.storeShape(.notes)
            }
        }
    }
}
