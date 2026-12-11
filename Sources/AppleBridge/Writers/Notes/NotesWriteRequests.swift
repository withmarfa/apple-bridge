import Foundation

enum NotesTextFormat: String, Sendable, Equatable {
    case markdown
    case text
}

enum NotesWriteCommand: Sendable, Equatable {
    case create(request: String, folder: String, title: String, text: String, format: NotesTextFormat)
    case append(request: String, id: String, etag: String, text: String, format: NotesTextFormat)
    case prepend(request: String, id: String, etag: String, text: String, format: NotesTextFormat)
    case addChecklistItem(request: String, id: String, etag: String, item: String)
    case pin(request: String, id: String, etag: String, pinned: Bool)
    case tag(request: String, id: String, etag: String, name: String, adds: Bool)
    case move(request: String, id: String, etag: String, folder: String)
    case delete(request: String, id: String, etag: String)
    case restore(request: String, id: String, folder: String)

    var request: String {
        switch self {
        case .create(let request, _, _, _, _), .append(let request, _, _, _, _), .prepend(let request, _, _, _, _),
            .addChecklistItem(let request, _, _, _), .pin(let request, _, _, _), .tag(let request, _, _, _, _),
            .move(let request, _, _, _), .delete(let request, _, _), .restore(let request, _, _):
            request
        }
    }

    // A name for logs, never with content.
    var kind: String {
        switch self {
        case .create: "create note"
        case .append: "append to note"
        case .prepend: "prepend to note"
        case .addChecklistItem: "add checklist item"
        case .pin: "pin note"
        case .tag: "tag note"
        case .move: "move note"
        case .delete: "delete note"
        case .restore: "restore note"
        }
    }
}

enum NotesWriteRoute: Sendable, Equatable {
    case create
    case append(String)
    case prepend(String)
    case addChecklistItem(String)
    case pin(String)
    case tags(String)
    case move(String)
    case delete(String)
    case restore(String)

    static let method = "POST"
    static let prefix = "/v1/notes/notes"

    static func matching(path: String) -> NotesWriteRoute? {
        if path == prefix { return .create }
        guard path.hasPrefix(prefix + "/") else { return nil }
        let parts = path.dropFirst(prefix.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(
            String.init)
        guard parts.count == 2, NotesIdentifier.isValid(parts[0]) else { return nil }
        let id = parts[0]
        switch parts[1] {
        case "append": return .append(id)
        case "prepend": return .prepend(id)
        case "checklist": return .addChecklistItem(id)
        case "pin": return .pin(id)
        case "tags": return .tags(id)
        case "move": return .move(id)
        case "delete": return .delete(id)
        case "restore": return .restore(id)
        default: return nil
        }
    }

    func command(from body: Data) throws(InvalidRequest) -> NotesWriteCommand {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: body), let object = value.object else {
            throw InvalidRequest("The request body must be a JSON object.")
        }
        var fields = RequestFields(object)
        let request = try fields.requestID()
        let command: NotesWriteCommand
        switch self {
        case .create:
            let folder = try Self.identifier(try fields.optionalString("folder"), "folder")
            guard let title = try fields.optionalString("title") else {
                throw InvalidRequest("A new note needs a title.")
            }
            command = .create(
                request: request, folder: folder, title: title, text: try fields.optionalString("text") ?? "",
                format: try Self.format(&fields))
        case .append(let id), .prepend(let id):
            let etag = try fields.etag()
            guard let text = try fields.optionalString("text") else {
                throw InvalidRequest("This route needs the text to add, in text.")
            }
            let format = try Self.format(&fields)
            if case .append = self {
                command = .append(request: request, id: id, etag: etag, text: text, format: format)
            } else {
                command = .prepend(request: request, id: id, etag: etag, text: text, format: format)
            }
        case .addChecklistItem(let id):
            let etag = try fields.etag()
            guard let item = try fields.optionalString("item") else {
                throw InvalidRequest("This route needs the checklist item's text, in item.")
            }
            command = .addChecklistItem(request: request, id: id, etag: etag, item: item)
        case .pin(let id):
            let etag = try fields.etag()
            guard let pinned = try fields.bool("pinned") else {
                throw InvalidRequest("This route needs pinned, true or false.")
            }
            command = .pin(request: request, id: id, etag: etag, pinned: pinned)
        case .tags(let id):
            let etag = try fields.etag()
            let add = try fields.optionalString("add")
            let remove = try fields.optionalString("remove")
            switch (add, remove) {
            case (let name?, nil): command = .tag(request: request, id: id, etag: etag, name: name, adds: true)
            case (nil, let name?): command = .tag(request: request, id: id, etag: etag, name: name, adds: false)
            default: throw InvalidRequest("This route takes one tag, in add or in remove.")
            }
        case .move(let id):
            let etag = try fields.etag()
            let folder = try Self.identifier(try fields.optionalString("folder"), "folder")
            command = .move(request: request, id: id, etag: etag, folder: folder)
        case .delete(let id):
            command = .delete(request: request, id: id, etag: try fields.etag())
        case .restore(let id):
            let folder = try Self.identifier(try fields.optionalString("folder"), "folder")
            command = .restore(request: request, id: id, folder: folder)
        }
        try fields.finish(inside: nil)
        return command
    }

    private static func identifier(_ text: String?, _ name: String) throws(InvalidRequest) -> String {
        guard let text, NotesIdentifier.isValid(text) else {
            throw InvalidRequest("\(name) must be the identifier of a folder, as the library serves it.")
        }
        return text
    }

    private static func format(_ fields: inout RequestFields) throws(InvalidRequest) -> NotesTextFormat {
        guard let name = try fields.optionalString("format"), let format = NotesTextFormat(rawValue: name) else {
            throw InvalidRequest("format must be markdown or text.")
        }
        return format
    }
}

enum NotesIdentifier {
    // The spelling of Notes' own identifiers, such as an uppercase UUID or DefaultFolder-CloudKit.
    static func isValid(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count)
            && text.utf8.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                    || byte == 0x2d
            }
    }
}
