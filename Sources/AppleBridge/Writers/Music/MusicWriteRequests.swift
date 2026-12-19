import AppleBridgeControl
import Foundation

enum MusicWriteCommand: Sendable, Equatable {
    case create(request: String, name: String, description: String, folder: String?, songs: [String])
    case change(MusicPendingChange, etag: String)
    case delete(request: String, id: String, etag: String)
    case restore(request: String, id: String)
    case changeSong(request: String, id: String, etag: String, favorite: Bool?, disliked: Bool?, rating: Int?)

    var request: String {
        switch self {
        case .create(let request, _, _, _, _), .delete(let request, _, _), .restore(let request, _),
            .changeSong(let request, _, _, _, _, _):
            request
        case .change(let change, _): change.request
        }
    }

    // A name for logs, never with content.
    var kind: String {
        switch self {
        case .create: "create playlist"
        case .change: "change playlist"
        case .delete: "delete playlist"
        case .restore: "restore playlist"
        case .changeSong: "change song"
        }
    }
}

enum MusicRoute: Sendable, Equatable {
    case library
    case revision
    case artwork(String)
    case create
    case change(String)
    case delete(String)
    case restore(String)
    case changeSong(String)

    static let prefix = "/v1/music/"

    static func matching(path: String) -> MusicRoute? {
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(
            String.init)
        switch parts.count {
        case 1 where parts[0] == "library": return .library
        case 1 where parts[0] == "revision": return .revision
        case 1 where parts[0] == "playlists": return .create
        case 2 where parts[0] == "artwork" && MusicIdentifier.isValid(parts[1]): return .artwork(parts[1])
        case 3 where MusicIdentifier.isValid(parts[1]):
            switch (parts[0], parts[2]) {
            case ("playlists", "change"): return .change(parts[1])
            case ("playlists", "delete"): return .delete(parts[1])
            case ("playlists", "restore"): return .restore(parts[1])
            case ("songs", "change"): return .changeSong(parts[1])
            default: return nil
            }
        default: return nil
        }
    }

    var method: String {
        switch self {
        case .library, .revision, .artwork: "GET"
        default: "POST"
        }
    }

    func command(from body: Data) throws(InvalidRequest) -> MusicWriteCommand? {
        guard method == "POST" else { return nil }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: body), let object = value.object else {
            throw InvalidRequest("The request body must be a JSON object.")
        }
        var fields = RequestFields(object)
        let request = try fields.requestID()
        let command: MusicWriteCommand
        switch self {
        case .library, .revision, .artwork:
            return nil
        case .create:
            guard let name = try fields.optionalString("name") else {
                throw InvalidRequest("A new playlist needs a name.")
            }
            command = .create(
                request: request, name: name, description: try fields.optionalString("description") ?? "",
                folder: try Self.identifier(try fields.optionalString("folder"), "folder"),
                songs: try Self.songs(&fields, "songs"))
        case .change(let id):
            let etag = try fields.etag()
            let folder: String??
            switch try fields.clearableString("folder") {
            case .keep: folder = nil
            case .clear: folder = .some(nil)
            case .set(let text): folder = .some(try Self.identifier(text, "folder"))
            }
            let order = try fields.strings("order")
            command = .change(
                MusicPendingChange(
                    request: request, playlist: id, name: try fields.optionalString("name"),
                    description: try fields.optionalString("description"), folder: folder,
                    remove: try Self.songs(&fields, "remove"), add: try Self.songs(&fields, "add"),
                    order: try order.map { order throws(InvalidRequest) in try Self.identifiers(order, "order") }),
                etag: etag)
        case .delete(let id):
            command = .delete(request: request, id: id, etag: try fields.etag())
        case .restore(let id):
            command = .restore(request: request, id: id)
        case .changeSong(let id):
            command = .changeSong(
                request: request, id: id, etag: try fields.etag(), favorite: try fields.bool("favorite"),
                disliked: try fields.bool("disliked"), rating: try fields.integer("rating"))
        }
        try fields.finish(inside: nil)
        return command
    }

    private static func identifier(_ text: String?, _ name: String) throws(InvalidRequest) -> String? {
        guard let text else { return nil }
        guard MusicIdentifier.isValid(text) else {
            throw InvalidRequest("\(name) must be a persistent ID, as the library serves it.")
        }
        return text
    }

    private static func songs(_ fields: inout RequestFields, _ name: String) throws(InvalidRequest) -> [String] {
        try identifiers(try fields.strings(name) ?? [], name)
    }

    private static func identifiers(_ list: [String], _ name: String) throws(InvalidRequest) -> [String] {
        guard list.allSatisfy(MusicIdentifier.isValid) else {
            throw InvalidRequest("\(name) must hold persistent IDs, as the library serves them.")
        }
        guard Set(list).count == list.count else { throw InvalidRequest("\(name) names a song more than once.") }
        return list
    }
}
