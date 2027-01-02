import AppleBridgeControl
import Foundation

// Runs every Notes write through the engine's checks in two folders the test makes, and deletes its notes and
// folders after. Its own write limit holds only those folders, so no write of the test can reach any other folder.
struct NotesSelfTest {
    static let folderPrefix = "Apple Bridge self-test"
    static let notesStart: Duration = .seconds(20)

    let engine: NotesWriteEngine
    private let limit: OwnListsLimit
    private let mark = String(UUID().uuidString.prefix(6))
    private var checks: [SelfTestReport.Check] = []
    private var folders: [NotesScan.Folder] = []
    private var made: Set<String> = []
    private var store: String?

    init(engine base: NotesWriteEngine) {
        let limit = OwnListsLimit()
        self.limit = limit
        engine = NotesWriteEngine(
            reader: base.reader, system: base.system, limit: limit, journal: MemoryJournal(), record: base.record,
            approval: base.approval, readBack: base.readBack, now: base.now, pause: base.pause)
    }

    mutating func run(request: String) -> SelfTestReport {
        Log.writes.info("Notes self-test started")
        defer { Log.writes.info("Notes self-test finished") }
        if prepare() {
            runSteps()
        }
        cleanUp()
        return SelfTestReport(
            request: request, passed: !checks.isEmpty && checks.allSatisfy(\.passed), checks: checks,
            system: AvailabilityMessages.systemVersion, finishedAt: Date())
    }

    // MARK: Setup

    private mutating func prepare() -> Bool {
        let system = engine.system
        if !system.notesIsRunning() {
            system.launchNotes()
            let started = wait(for: Self.notesStart) { system.notesIsRunning() }
            record("Open Notes in the background", started, "")
            guard started else { return false }
        }
        let warmUp = engine.notesWarmUp()
        if warmUp > 0 { engine.pause(warmUp) }
        let installed = system.installedShortcuts()
        guard installed?.contains(BridgePermission.notesShortcutName) == true else {
            record(
                "The shortcut \(BridgePermission.notesShortcutName) is in Shortcuts", false,
                installed == nil
                    ? "Shortcuts didn't answer"
                    : "Add it in the app that runs the bridge, or run apple-bridge allow notes-shortcut")
            return false
        }
        let automation = system.automation(true)
        guard automation == .granted else {
            record("The bridge may control Notes", false, automation.rawValue)
            return false
        }
        guard let state = engine.snapshot(),
            let account = state.scan.accounts.first(where: { $0.active && $0.kind == .icloud })
                ?? state.scan.accounts.first(where: \.active),
            let accountKey = state.scan.accountKeys[account.id]
        else {
            record("Read the Notes accounts", false, "")
            return false
        }
        do throws(NotesWriteEngine.Stop) {
            store = try engine.storeIdentifier()
        } catch {
            record("Read the Notes store", false, describe(error.answer))
            return false
        }
        guard let store else { return false }
        let accountObject = NotesScripts.objectID(store: store, entity: "ICAccount", key: accountKey)
        for _ in 0..<2 {
            let name = "\(Self.folderPrefix) \(UUID().uuidString.prefix(8))"
            let outcome = system.runScript(NotesScripts.makeFolder, [accountObject, name], NotesScripts.timeout)
            var found: NotesScan.Folder?
            _ = wait(for: .seconds(10)) {
                found =
                    engine.snapshot()?.scan.allFolders.first {
                        $0.served && $0.folder.name == name && $0.folder.account == account.id
                    }?.folder
                return found != nil
            }
            guard let found else {
                record("Make a folder", false, "\(outcome)")
                return false
            }
            folders.append(found)
            try? limit.add(found.id)
        }
        record("Make two folders", true, "")
        return true
    }

    // MARK: Steps

    private mutating func runSteps() {
        let first = folders[0].id
        let second = folders[1].id

        let markdownTitle = "Self-test note \(mark)"
        let create = NotesWriteCommand.create(
            request: "selftest-create", folder: first, title: markdownTitle,
            text: "Made by apple-bridge test notes.\n\nA **bold** word and a [link](https://example.com).",
            format: .markdown)
        let created = engine.perform(create)
        guard var note = note(in: created) else {
            record("Create a note from Markdown", false, describe(created))
            return
        }
        made.insert(note.id)
        record(
            "Create a note from Markdown",
            created.body.object?["made"]?.string == "new" && note.title == markdownTitle && note.folder == first
                && words(note).contains("bold"), describe(created))
        let again = engine.perform(create)
        record(
            "The same create again makes nothing",
            again.body.object?["made"]?.string == "already" && self.note(in: again)?.id == note.id, describe(again))
        let staleEtag = note.etag
        waitUntilShortcutFinds(note.id)

        let textTitle = "Self-test text \(mark)"
        let plain = engine.perform(
            .create(
                request: "selftest-text", folder: first, title: textTitle, text: "Plain text, *not* Markdown.",
                format: .text))
        let plainNote = self.note(in: plain)
        if let plainNote { made.insert(plainNote.id) }
        record(
            "Create a note from plain text",
            plainNote?.title == textTitle && plainNote.map { Self.text($0).contains(#"\*not\*"#) } == true,
            describe(plain))

        let duplicate = engine.perform(
            .create(request: "selftest-duplicate", folder: first, title: markdownTitle, text: "", format: .markdown))
        record(
            "A second note with the same title is refused", code(duplicate) == "title_not_unique", describe(duplicate))

        let steps: [(String, (NotesNote) -> NotesWriteCommand, (NotesNote) -> Bool)] = [
            (
                "Append text",
                {
                    .append(request: "selftest-append", id: $0.id, etag: $0.etag, text: "Appended line.", format: .text)
                },
                { Self.text($0).hasSuffix("Appended line.") }
            ),
            (
                "Append Markdown",
                {
                    .append(
                        request: "selftest-append-md", id: $0.id, etag: $0.etag, text: "## Appended heading",
                        format: .markdown)
                },
                { Self.text($0).contains("\n## Appended heading") }
            ),
            (
                "Prepend text",
                {
                    .prepend(
                        request: "selftest-prepend", id: $0.id, etag: $0.etag, text: "Prepended line.", format: .text)
                },
                { Self.firstLine($0) == "Prepended line." }
            ),
            (
                "Prepend Markdown",
                {
                    .prepend(
                        request: "selftest-prepend-md", id: $0.id, etag: $0.etag, text: "An *emphasized* start",
                        format: .markdown)
                },
                { Self.firstLine($0) == "An *emphasized* start" }
            ),
            (
                "Add a checklist item",
                { .addChecklistItem(request: "selftest-item", id: $0.id, etag: $0.etag, item: "Self-test item") },
                { Self.text($0).contains("Self-test item") }
            ),
            ("Pin", { .pin(request: "selftest-pin", id: $0.id, etag: $0.etag, pinned: true) }, { $0.pinned }),
            ("Unpin", { .pin(request: "selftest-unpin", id: $0.id, etag: $0.etag, pinned: false) }, { !$0.pinned }),
            (
                "Add a tag",
                { .tag(request: "selftest-tag", id: $0.id, etag: $0.etag, name: "selftest", adds: true) },
                { $0.tags.contains { $0.lowercased() == "selftest" } }
            ),
            (
                "Remove a tag",
                { .tag(request: "selftest-untag", id: $0.id, etag: $0.etag, name: "selftest", adds: false) },
                { !$0.tags.contains { $0.lowercased() == "selftest" } }
            ),
        ]
        for (name, command, holds) in steps {
            let answer = engine.perform(command(note))
            guard let changed = self.note(in: answer) else {
                record(name, false, describe(answer))
                continue
            }
            note = changed
            record(name, answer.body.object?["changed"] == .bool(true) && holds(changed), describe(answer))
        }
        let unpinned = engine.perform(
            .pin(request: "selftest-unpin-again", id: note.id, etag: note.etag, pinned: false))
        record("Unpin a note that isn't pinned changes nothing", unpinned.body.object?["changed"] == .bool(false), "")

        let stale = engine.perform(
            .append(request: "selftest-stale", id: note.id, etag: staleEtag, text: "Never written.", format: .text))
        record("A stale etag is refused", stale.status == 409, describe(stale))
        if let outside = engine.snapshot()?.scan.folders.first(where: { folder in
            !folders.contains { $0.id == folder.id }
        }) {
            let refused = engine.perform(
                .create(request: "selftest-outside", folder: outside.id, title: "Never made", text: "", format: .text))
            record("A folder outside the limit is refused", code(refused) == "outside_limit", describe(refused))
        }

        guard let plainNote, let current = engine.served(plainNote.id)?.note else { return }
        let moved = engine.perform(.move(request: "selftest-move", id: current.id, etag: current.etag, folder: second))
        let movedNote = self.note(in: moved)
        record("Move a note to another folder", movedNote?.folder == second, describe(moved))
        guard let movedNote else { return }
        let deleted = engine.perform(.delete(request: "selftest-delete", id: movedNote.id, etag: movedNote.etag))
        let inTrash = engine.snapshot()?.deleted(movedNote.id) != nil
        record("Delete a note to Recently Deleted", deleted.status == 200 && inTrash, describe(deleted))
        let restored = engine.perform(.restore(request: "selftest-restore", id: movedNote.id, folder: first))
        record(
            "Restore a deleted note",
            restored.body.object?["restored"]?.string == "now" && self.note(in: restored)?.folder == first,
            describe(restored))
    }

    // MARK: Clean-up

    private mutating func cleanUp() {
        guard !folders.isEmpty else { return }
        var left = 0
        for id in made.sorted() {
            guard let note = engine.served(id)?.note else { continue }
            let answer = engine.perform(.delete(request: "selftest-cleanup-\(id)", id: id, etag: note.etag))
            if answer.status != 200 { left += 1 }
        }
        let system = engine.system
        let state = engine.snapshot()
        let saved = made.sorted().lazy.compactMap { state?.deleted($0) }.first
        for folder in folders {
            guard let store, let saved, let trash = state?.recentlyDeleted(of: folder.account) else {
                left += 1
                continue
            }
            let arguments = [
                NotesScripts.objectID(store: store, entity: "ICFolder", key: folder.key), folder.name,
                NotesScripts.objectID(store: store, entity: "ICNote", key: saved.key),
                NotesScripts.objectID(store: store, entity: "ICFolder", key: trash.folder.key),
            ]
            _ = system.runScript(NotesScripts.deleteFolder, arguments, NotesScripts.timeout)
            let gone = wait(for: .seconds(10)) {
                engine.snapshot()?.folder(folder.id) == nil
            }
            if !gone { left += 1 }
        }
        record("Delete the test's notes and folders", left == 0, left == 0 ? "" : "\(left) left")
    }

    // MARK: Helpers

    // Shortcuts can't find a note Notes made a moment ago, and the engine refuses a shortcut write to one.
    private func waitUntilShortcutFinds(_ id: String) {
        guard let created = engine.snapshot()?.live(id)?.created else { return }
        let wait = NotesWriteEngine.shortcutFindsNewNotes - (engine.now().timeIntervalSinceReferenceDate - created)
        if wait > 0 { engine.pause(wait) }
    }

    private func wait(for limit: Duration, until done: () -> Bool) -> Bool {
        let end = ContinuousClock.now + limit
        while !done() {
            guard ContinuousClock.now < end else { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return true
    }

    private func note(in answer: WriteAnswer) -> NotesNote? {
        guard let value = answer.body.object?["note"], value != .null, let data = try? JSONEncoder().encode(value)
        else { return nil }
        return try? JSONDecoder().decode(NotesNote.self, from: data)
    }

    private func words(_ note: NotesNote) -> [String] {
        NotesReadBack.words(in: Self.text(note), markdown: false)
    }

    private static func text(_ note: NotesNote) -> String {
        note.body ?? ""
    }

    private static func firstLine(_ note: NotesNote) -> String? {
        text(note).split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) }.map(String.init)
    }

    private func code(_ answer: WriteAnswer) -> String? {
        answer.body.object?["code"]?.string
    }

    private func describe(_ answer: WriteAnswer) -> String {
        let body = answer.body.object
        let parts = [body?["error"]?.string, body?["code"]?.string, body?["reason"]?.string].compactMap(\.self)
        return "\(answer.status)\(parts.isEmpty ? "" : " " + parts.joined(separator: " "))"
    }

    private mutating func record(_ name: String, _ passed: Bool, _ detail: String) {
        checks.append(SelfTestReport.Check(name: name, passed: passed, detail: detail))
    }
}
