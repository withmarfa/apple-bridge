import AppleBridgeControl
import Foundation
import Synchronization

@testable import AppleBridge

// Stands in for Shortcuts, AppleScript and Notes: each run changes the fixture's store as Notes would, and each call
// is recorded. Calls come from the one thread that runs the engine, so the lock only satisfies Sendable.
final class FakeNotes: @unchecked Sendable {
    struct Paragraph {
        var text: String
        var checklist = false
        var tags: [String] = []
    }

    struct Model {
        let key: Int64
        let id: String
        var folder: Int64
        var title: String
        var body: [Paragraph]
    }

    static let store = "STORE-UUID"

    let fixture: NotesFixture
    private let lock = NSLock()
    private(set) var models: [Int64: Model] = [:]
    private var folders: [String: Int64] = [:]

    var installed: Set<String>? = [BridgePermission.notesShortcutName]
    var running = true
    // When the running Notes started; `nil` is a Notes whose start time the bridge can't tell.
    var startedAt: Date?
    var automation: AutomationAccess = .granted
    var shortcutStart: ShortcutStart = .started
    // Shortcuts runs but changes nothing, as when Find Notes misses the note.
    var ignoresShortcuts = false
    var scriptOutcome: ScriptOutcome?
    // The script makes its change, then fails with this outcome.
    var scriptFailsAfterApplying: ScriptOutcome?
    // Runs while the engine asks Shortcuts for its shortcuts, as a change made in Notes meanwhile.
    var duringShortcutCheck: () -> Void = {}
    var afterShortcut: () -> Void = {}
    var createdAt: Double = 800_000_000

    private(set) var shortcutRuns: [[String: String]] = []
    private(set) var scripts: [(source: String, arguments: [String])] = []
    private(set) var pauses: [TimeInterval] = []
    private var clock = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private(set) var launches = 0

    init(fixture: NotesFixture) {
        self.fixture = fixture
    }

    var writing: NotesWriting {
        NotesWriting(
            runShortcut: { [self] name, input in locked { runShortcut(name, input) } },
            runScript: { [self] source, arguments, _ in locked { runScript(source, arguments) } },
            installedShortcuts: { [self] in
                duringShortcutCheck()
                return locked { installed }
            },
            notesIsRunning: { [self] in locked { running } },
            notesStartedAt: { [self] in locked { running ? startedAt : nil } },
            launchNotes: { [self] in locked { launches += 1 } },
            automation: { [self] _ in locked { automation } })
    }

    // The time the engine sees: it moves only when the engine pauses.
    var now: Date { locked { clock } }

    func pause(_ seconds: TimeInterval) {
        locked {
            guard seconds > 0 else { return }
            pauses.append(seconds)
            clock.addTimeInterval(seconds)
        }
    }

    @discardableResult
    func folder(_ id: String, name: String) throws -> Int64 {
        let key = try fixture.folder(id: id, name: name)
        folders[name] = key
        return key
    }

    @discardableResult
    func note(
        _ id: String, title: String, in folder: Int64, body: [Paragraph] = [Paragraph(text: "First line.")],
        created: Double = 700_000_000, pinned: Bool = false, locked: Bool = false
    ) throws -> Int64 {
        let model = Model(key: 0, id: id, folder: folder, title: title, body: body)
        let key = try fixture.note(
            id: id, title: title, in: folder, created: created, pinned: pinned, locked: locked,
            runs: Self.runs(model))
        for tag in Set(body.flatMap(\.tags)) {
            try fixture.inline(id: Self.tagID(model, tag), in: key, type: Run.hashtag, text: "#" + tag)
        }
        models[key] = Model(key: key, id: id, folder: folder, title: title, body: body)
        return key
    }

    static func runs(_ model: Model) -> [Run] {
        var runs = [Run(model.title + "\n", style: 0)]
        for paragraph in model.body {
            if paragraph.checklist {
                runs.append(Run(paragraph.text + "\n", style: 103, checked: false))
                continue
            }
            if !paragraph.text.isEmpty { runs.append(Run(paragraph.text + (paragraph.tags.isEmpty ? "" : " "))) }
            for (position, tag) in paragraph.tags.enumerated() {
                if position > 0 { runs.append(Run(" ")) }
                runs.append(.attachment(tagID(model, tag), Run.hashtag))
            }
            runs.append(Run("\n"))
        }
        if let last = runs.indices.last, runs[last].text.hasSuffix("\n") { runs[last].text.removeLast() }
        return runs
    }

    private static func tagID(_ model: Model, _ tag: String) -> String {
        "\(model.id)-TAG-\(tag.uppercased())"
    }

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Shortcuts

    // `.unknown` runs the shortcut, as when `open` timed out after Shortcuts started it.
    private func runShortcut(_ name: String, _ input: String) -> ShortcutStart {
        guard shortcutStart != .refused else { return .refused }
        guard name == BridgePermission.notesShortcutName,
            let object = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String]
        else { return shortcutStart }
        shortcutRuns.append(object)
        guard !ignoresShortcuts else { return shortcutStart }
        try? apply(object)
        afterShortcut()
        return shortcutStart
    }

    private func apply(_ fields: [String: String]) throws {
        let op = fields["op"] ?? ""
        let text = fields["text"] ?? ""
        if op == "create-markdown" || op == "create-text" {
            guard let folder = folders[fields["folder"] ?? ""] else { return }
            var lines = text.components(separatedBy: "\n")
            var title = lines.removeFirst()
            if op == "create-markdown" {
                title = String(title.dropFirst(2))
                if lines.first == "" { lines.removeFirst() }
            }
            try note(
                "CREATED-\(models.count)", title: title, in: folder, body: lines.map { Paragraph(text: $0) },
                created: createdAt)
            return
        }
        let matches = models.values.filter { model in
            model.folder != 3 && model.title == fields["title"]
                && folders.first(where: { $0.value == model.folder })?.key == fields["folder"]
        }
        guard matches.count == 1, var model = matches.first else { return }
        let lines = text.components(separatedBy: "\n").drop { $0.isEmpty }.map { Paragraph(text: $0) }
        switch op {
        case "append", "append-markdown": model.body += lines
        case "prepend", "prepend-markdown": model.body.insert(contentsOf: lines, at: 0)
        case "checklist-add": model.body.append(Paragraph(text: text, checklist: true))
        case "pin", "unpin": try fixture.pin(model.key, op == "pin")
        // Remove Tags removed the whole paragraph that held the tag (macOS 27.0.1).
        case "tag-remove":
            let tag = NotesWriteEngine.fold(fields["tag"] ?? "")
            model.body.removeAll { $0.tags.contains { NotesWriteEngine.fold($0) == tag } }
        default: return
        }
        models[model.key] = model
        try fixture.edit(model.key, modified: 800_000_100, runs: Self.runs(model))
    }

    // MARK: AppleScript

    private func runScript(_ source: String, _ arguments: [String]) -> ScriptOutcome {
        scripts.append((source, arguments))
        if let scriptOutcome { return scriptOutcome }
        if source == NotesScripts.makeFolder, arguments.count == 2 {
            let id = "MADE-FOLDER-\(folders.count)"
            guard let key = try? folder(id, name: arguments[1]) else { return .failed(nil) }
            return .finished(Self.object("ICFolder", key))
        }
        if source == NotesScripts.deleteFolder, arguments.count == 4, let folder = Self.key(arguments[0]) {
            guard !models.values.contains(where: { $0.folder == folder }) else {
                return .failed(NotesScripts.Refusal.notEmpty.rawValue)
            }
            try? fixture.row(
                "UPDATE ZICCLOUDSYNCINGOBJECT SET ZMARKEDFORDELETION = 1 WHERE Z_PK = ?", [.integer(folder)])
            return .finished("deleted")
        }
        guard arguments.count == 4, let note = Self.key(arguments[0]), let to = Self.key(arguments[3]) else {
            return .failed(NotesScripts.noSuchObject)
        }
        try? fixture.move(note, to: to)
        models[note]?.folder = to
        if let scriptFailsAfterApplying { return scriptFailsAfterApplying }
        return .finished(source == NotesScripts.delete ? "deleted" : "moved")
    }

    static func object(_ entity: String, _ key: Int64) -> String {
        "x-coredata://\(store)/\(entity)/p\(key)"
    }

    private static func key(_ object: String) -> Int64? {
        guard let range = object.range(of: "/p", options: .backwards) else { return nil }
        return Int64(object[range.upperBound...])
    }
}
