import Foundation

/// The shortcut through which the bridge writes to Notes, built by `scripts/build-notes-shortcut.py`.
public enum NotesShortcut {
    /// Its name in Shortcuts.
    ///
    /// A changed shortcut gets a new name, so the bridge never runs an older one.
    public static let name = "Apple Bridge Notes 1"

    enum Operation: String {
        case createMarkdown = "create-markdown"
        case createText = "create-text"
        case append
        case appendMarkdown = "append-markdown"
        case prepend
        case prependMarkdown = "prepend-markdown"
        case addChecklistItem = "checklist-add"
        case pin
        case unpin
        case addTag = "tag-add"
        case removeTag = "tag-remove"
    }

    // The text the shortcut reads as a dictionary. It changes a note only when exactly one note is named `title` in
    // a folder named `folder`.
    static func input(
        _ operation: Operation, title: String = "", folder: String = "", text: String = "", tag: String = ""
    ) -> String {
        let fields: [String: JSONValue] = [
            "folder": .string(folder), "op": .string(operation.rawValue), "tag": .string(tag),
            "text": .string(text), "title": .string(title),
        ]
        return String(decoding: Answer.encode(JSONValue.object(fields)), as: UTF8.self)
    }

    /// The actions in the shortcut file at `url` that Shortcuts on this Mac doesn't offer to a shortcut, by
    /// identifier, read from Shortcuts' own list of actions.
    ///
    /// Returns `nil` when the file or the list can't be read. Shortcuts refuses to add a shortcut that holds such an
    /// action, so the bridge offers the shortcut only when this is empty.
    public static func actionsNotOffered(inShortcutAt url: URL, toolKit: URL = toolKitFolder) -> [String]? {
        guard let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let actions = plist["WFWorkflowActions"] as? [[String: Any]]
        else { return nil }
        let identifiers = Set(actions.compactMap { $0["WFWorkflowActionIdentifier"] as? String })
        guard !identifiers.isEmpty, let visibility = toolVisibility(identifiers, in: toolKit) else { return nil }
        return identifiers.filter { identifier in
            guard let flags = visibility[identifier] else { return !controlFlow.contains(identifier) }
            return flags & 4 == 0
        }.sorted()
    }

    /// Where Shortcuts keeps its list of actions.
    public static var toolKitFolder: URL {
        realHomeDirectory().appending(path: "Library/Shortcuts/ToolKit", directoryHint: .isDirectory)
    }

    // Control flow has no row in Shortcuts' list of actions, and every shortcut may use it.
    static let controlFlow: Set<String> = ["is.workflow.actions.conditional", "is.workflow.actions.repeat.each"]

    private static func toolVisibility(_ identifiers: Set<String>, in folder: URL) -> [String: Int64]? {
        guard
            let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
            let name = names.filter({ $0.hasPrefix("Tools-") && $0.hasSuffix(".sqlite") }).sorted().last
        else { return nil }
        let path = folder.appending(path: name, directoryHint: .notDirectory).path
        guard let database = try? ReadOnlyDatabase(path: path, busyTimeout: .seconds(2)) else { return nil }
        var found: [String: Int64] = [:]
        do {
            try database.read { database in
                for identifier in identifiers {
                    let rows = try database.rows("SELECT visibilityFlags FROM Tools WHERE id = ?", [.text(identifier)])
                    if let flags = rows.first?[0].integer { found[identifier] = flags }
                }
            }
        } catch {
            return nil
        }
        return found
    }
}
