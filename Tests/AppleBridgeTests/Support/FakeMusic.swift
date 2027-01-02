import AppleBridgeControl
import Foundation

@testable import AppleBridge

// Stands in for iTunesLibrary, Music and its scripting: each script changes the model as Music would, and each call
// is recorded. Calls come from the threads that run the engine and the reads, so every access takes the lock.
final class FakeMusic: @unchecked Sendable {
    struct Song {
        var item: MusicCatalog.Item
        var inLibrary = true
        var favorite = false
        var disliked = false
        var rating = 0
        var ratingKind = "computed"
        var cloudStatus = "matched"
    }

    struct Playlist {
        let id: String
        var name: String
        // Music's scripting class: userPlaylist, folderPlaylist, subscriptionPlaylist or libraryPlaylist.
        var className = "userPlaylist"
        var smart = false
        var description = ""
        var parent: String?
        var entries: [String] = []
        var published: MusicCatalog.Playlist.Published = .no
        // Music keeps it itself, as Recently Played.
        var special = false
    }

    private let lock = NSLock()
    private(set) var songs: [String: Song] = [:]
    private(set) var playlists: [Playlist] = []
    private var counter = 0

    var running = true
    var automation: AutomationAccess = .granted
    var account: String? = "1234567890"
    var catalogReadable = true
    var readsPublished = true
    var artwork: [String: Data] = [:]
    // Answers every script with this instead of running it.
    var scriptOutcome: ScriptOutcome?
    // Runs the next script of this kind, then answers this outcome, once, as a write that lands while its answer
    // is lost.
    var failAfterApplying: (script: MusicScript, outcome: ScriptOutcome)?
    // Fails the next script of this kind with this outcome, once.
    var failNext: (script: MusicScript, outcome: ScriptOutcome)?
    // Runs after each write script, as Music undoing a change a moment later.
    var afterWrite: () -> Void = {}
    // Runs before each write script, as an edit in Music landing between two of the bridge's steps.
    var beforeWrite: (MusicScript) -> Void = { _ in }
    // Playlists iTunesLibrary doesn't list yet.
    var unlisted: Set<String> = []
    // Whether iTunesLibrary lists a playlist as soon as Music makes it.
    var listsNew = true

    private(set) var calls: [(script: MusicScript, arguments: [String])] = []
    private(set) var launches = 0
    private(set) var catalogReads = 0
    private(set) var artworkLoads = 0
    private(set) var observers: [@Sendable () -> Void] = []
    private(set) var stoppedObservers = 0
    private(set) var accountReads = 0
    // The songs whose artwork the last read kept.
    private(set) var keptArtwork: Set<String> = []
    // Runs before each artwork loads, outside the lock.
    var beforeArtwork: @Sendable () -> Void = {}

    static let writes: [MusicScript] = [
        MusicScripts.make, MusicScripts.makeFolder, MusicScripts.deleteFolder, MusicScripts.rename,
        MusicScripts.describe, MusicScripts.moveToFolder, MusicScripts.removeEntries, MusicScripts.addSongs,
        MusicScripts.moveToEnd, MusicScripts.delete, MusicScripts.changeSong,
    ]

    init() {
        playlists.append(Playlist(id: Self.id(0xF000), name: "Library", className: "libraryPlaylist", special: true))
    }

    static func id(_ number: Int) -> String {
        String(format: "%016llX", UInt64(number))
    }

    var access: MusicAccess {
        MusicAccess(
            catalog: { [self] _ in locked { catalog() } },
            artwork: { [self] song in
                locked { beforeArtwork }()
                return locked {
                    artworkLoads += 1
                    return artwork[song]
                }
            },
            keepArtwork: { [self] songs in locked { keptArtwork = songs } },
            readsPublished: { [self] in locked { readsPublished } },
            script: { [self] script, arguments, _, _ in locked { run(script, arguments) } },
            isRunning: { [self] in locked { running } },
            launch: { [self] in locked { launches += 1 } },
            automation: { [self] _ in locked { automation } },
            account: { [self] in
                locked {
                    accountReads += 1
                    return account
                }
            },
            observe: { [self] changed in
                locked { observers.append(changed) }
                return { [self] in locked { stoppedObservers += 1 } }
            })
    }

    func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func change(_ body: (FakeMusic) -> Void) {
        locked { body(self) }
    }

    // MARK: Building the library

    @discardableResult
    func song(
        _ number: Int, album: Int = 1, track: Int = 0, inLibrary: Bool = true, kind: MusicCatalog.Item.Kind? = .song,
        artwork hasArtwork: Bool = false
    ) -> String {
        let id = Self.id(number)
        locked {
            songs[id] = Song(
                item: MusicCatalog.Item(
                    id: id, kind: kind, title: "Song \(number)", artist: "Artist", album: Self.id(0xA0000 + album),
                    albumTitle: "Album \(album)", milliseconds: 180_000, trackNumber: track, discNumber: 1,
                    year: 2020, playCount: 3, hasArtwork: hasArtwork),
                inLibrary: inLibrary)
        }
        return id
    }

    @discardableResult
    func playlist(
        _ number: Int, entries: [String] = [], className: String = "userPlaylist", smart: Bool = false,
        parent: String? = nil, published: MusicCatalog.Playlist.Published = .no, special: Bool = false
    ) -> String {
        let id = Self.id(0xB000 + number)
        locked {
            playlists.append(
                Playlist(
                    id: id, name: "Playlist \(number)", className: className, smart: smart, parent: parent,
                    entries: entries, published: published, special: special))
        }
        return id
    }

    @discardableResult
    func folder(_ number: Int) -> String {
        let id = Self.id(0xC000 + number)
        locked { playlists.append(Playlist(id: id, name: "Folder \(number)", className: "folderPlaylist")) }
        return id
    }

    func entries(_ id: String) -> [String]? {
        locked { playlists.first { $0.id == id }?.entries }
    }

    func playlistNamed(_ id: String) -> Playlist? {
        locked { playlists.first { $0.id == id } }
    }

    var writeCalls: [(script: MusicScript, arguments: [String])] {
        locked { calls.filter { Self.writes.contains($0.script) } }
    }

    func clearCalls() {
        locked { calls = [] }
    }

    func announce() {
        for observer in locked({ observers }) { observer() }
    }

    // MARK: Changes made in Music, for `change`, which holds the lock

    func playlistIndex(_ id: String) -> Int? {
        playlists.firstIndex { $0.id == id }
    }

    func setName(_ index: Int, _ name: String) {
        playlists[index].name = name
    }

    func setParent(_ index: Int, _ parent: String?) {
        playlists[index].parent = parent
    }

    func removePlaylist(_ index: Int) {
        playlists.remove(at: index)
    }

    func setEntries(_ index: Int, _ entries: [String]) {
        playlists[index].entries = entries
    }

    func setCloudStatus(_ song: String, _ status: String) {
        songs[song]?.cloudStatus = status
    }

    func setPlayed(_ song: String, count: Int, at date: Date) {
        songs[song]?.item.playCount = count
        songs[song]?.item.lastPlayed = date
        songs[song]?.item.skipCount = count
        songs[song]?.item.lastSkipped = date
    }

    func removeFromLibrary(_ song: String) {
        songs[song]?.inLibrary = false
    }

    func setSong(_ song: String, disliked: Bool? = nil, rating: Int? = nil) {
        if let disliked { songs[song]?.disliked = disliked }
        if let rating {
            songs[song]?.rating = rating
            songs[song]?.ratingKind = "user"
        }
    }

    // Music reports the artwork available even when iTunesLibrary then loads none, so `data` may be nil.
    func setArtwork(_ song: String, _ data: Data?, modified: Date) {
        artwork[song] = data
        songs[song]?.item.hasArtwork = true
        songs[song]?.item.modified = modified
    }

    // MARK: iTunesLibrary

    private func catalog() -> MusicCatalog? {
        catalogReads += 1
        guard catalogReadable else { return nil }
        let library = Set(songs.values.filter(\.inLibrary).map(\.item.id))
        return MusicCatalog(
            items: songs.values.map(\.item).sorted { $0.id < $1.id }, library: library,
            playlists: playlists.filter { !unlisted.contains($0.id) }.map { playlist in
                let kind: MusicCatalog.Playlist.Kind =
                    if playlist.special || playlist.className == "libraryPlaylist" {
                        .apple
                    } else if playlist
                        .className == "folderPlaylist"
                    { .folder } else if playlist.smart { .smart } else { .regular }
                return MusicCatalog.Playlist(
                    id: playlist.id, name: playlist.name, kind: kind, parent: playlist.parent,
                    entries: playlist.className == "libraryPlaylist" ? library.sorted() : playlist.entries,
                    published: readsPublished ? playlist.published : .unknown)
            })
    }

    // MARK: Scripting

    private func run(_ script: MusicScript, _ arguments: [String]) -> ScriptOutcome {
        calls.append((script, arguments))
        if let scriptOutcome { return scriptOutcome }
        if let failure = failNext, failure.script == script {
            failNext = nil
            return failure.outcome
        }
        guard running else { return .failed(-600) }
        guard automation == .granted else { return .failed(AppleEvents.notPermitted) }
        if Self.writes.contains(script) { beforeWrite(script) }
        let answer = perform(script, arguments)
        if Self.writes.contains(script) { afterWrite() }
        if let failure = failAfterApplying, failure.script == script {
            failAfterApplying = nil
            return failure.outcome
        }
        return answer
    }

    private func perform(_ script: MusicScript, _ arguments: [String]) -> ScriptOutcome {
        switch script {
        case MusicScripts.columns:
            return .finished(columns())
        case MusicScripts.playlist:
            guard let playlist = playlists.first(where: { $0.id == arguments[0] }) else {
                return .finished(#"{"found":false}"#)
            }
            return .finished(
                json([
                    "found": true, "class": .string(playlist.className),
                    "smart": .bool(playlist.className == "userPlaylist" && playlist.smart),
                    "name": .string(playlist.name), "description": .string(playlist.description),
                    "parent": playlist.parent.map(JSONValue.string) ?? .null,
                    "entries": .array(entriesOf(playlist).map(JSONValue.string)),
                ]))
        case MusicScripts.song:
            guard let song = songs[arguments[0]], song.inLibrary else { return .finished(#"{"found":false}"#) }
            return .finished(
                json([
                    "found": true, "favorited": .bool(song.favorite), "disliked": .bool(song.disliked),
                    "rating": .integer(Int64(song.rating)), "ratingKind": .string(song.ratingKind),
                ]))
        case MusicScripts.make, MusicScripts.makeFolder:
            counter += 1
            let id = Self.id(0xD000 + counter)
            if !listsNew { unlisted.insert(id) }
            playlists.append(
                Playlist(
                    id: id, name: arguments[0],
                    className: script == MusicScripts.make ? "userPlaylist" : "folderPlaylist"))
            return .finished(id)
        case MusicScripts.playlistsNamed:
            return .finished(playlists.filter { $0.name.hasPrefix(arguments[0]) }.map(\.id).joined(separator: "\n"))
        case MusicScripts.deleteFolder, MusicScripts.delete:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            playlists.remove(at: index)
            return .finished("")
        case MusicScripts.rename:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            playlists[index].name = arguments[1]
            return .finished("")
        case MusicScripts.describe:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            playlists[index].description = arguments[1]
            return .finished("")
        case MusicScripts.moveToFolder:
            guard let index = playlistIndex(arguments[0]),
                playlists.contains(where: { $0.id == arguments[1] && $0.className == "folderPlaylist" })
            else { return .failed(AppleEvents.noSuchObject) }
            playlists[index].parent = arguments[1]
            return .finished("")
        case MusicScripts.removeEntries:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            for song in arguments.dropFirst() { playlists[index].entries.removeAll { $0 == song } }
            return .finished("")
        case MusicScripts.addSongs:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            var missing: [String] = []
            for song in arguments.dropFirst() {
                if songs[song]?.inLibrary == true {
                    playlists[index].entries.append(song)
                } else {
                    missing.append(song)
                }
            }
            return .finished(missing.joined(separator: "\n"))
        case MusicScripts.moveToEnd:
            guard let index = playlistIndex(arguments[0]) else { return .failed(AppleEvents.noSuchObject) }
            for pair in stride(from: 1, to: arguments.count - 1, by: 2) {
                guard let number = Int(arguments[pair]), playlists[index].entries.indices.contains(number - 1) else {
                    return .failed(AppleEvents.noSuchObject)
                }
                guard playlists[index].entries[number - 1] == arguments[pair + 1] else { return .finished("changed") }
                playlists[index].entries.append(playlists[index].entries.remove(at: number - 1))
            }
            return .finished("")
        case MusicScripts.changeSong:
            guard songs[arguments[0]]?.inLibrary == true else { return .failed(AppleEvents.noSuchObject) }
            let id = arguments[0]
            for pair in stride(from: 1, to: arguments.count - 1, by: 2) {
                let value = arguments[pair + 1]
                switch arguments[pair] {
                case "favorited":
                    songs[id]?.favorite = value == "true"
                    if value == "true" { songs[id]?.disliked = false }
                case "disliked":
                    songs[id]?.disliked = value == "true"
                    if value == "true" { songs[id]?.favorite = false }
                case "rating":
                    songs[id]?.rating = Int(value) ?? 0
                    songs[id]?.ratingKind = "user"
                default: return .failed(-1)
                }
            }
            return .finished("")
        default:
            return .failed(-1)
        }
    }

    private func entriesOf(_ playlist: Playlist) -> [String] {
        playlist.className == "libraryPlaylist"
            ? songs.values.filter(\.inLibrary).map(\.item.id).sorted() : playlist.entries
    }

    private func columns() -> String {
        let library = songs.values.filter(\.inLibrary).sorted { $0.item.id < $1.item.id }
        let users = playlists.filter { $0.className == "userPlaylist" || $0.className == "folderPlaylist" }
        func strings(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }
        return json([
            "tracks": [
                "id": strings(library.map(\.item.id)), "favorited": .array(library.map { .bool($0.favorite) }),
                "disliked": .array(library.map { .bool($0.disliked) }),
                "rating": .array(library.map { .integer(Int64($0.rating)) }),
                "ratingKind": strings(library.map(\.ratingKind)), "cloudStatus": strings(library.map(\.cloudStatus)),
            ],
            "playlists": [
                "id": strings(playlists.map(\.id)), "class": strings(playlists.map(\.className)),
                "description": strings(playlists.map(\.description)),
            ],
            "users": ["id": strings(users.map(\.id)), "smart": .array(users.map { .bool($0.smart) })],
        ])
    }

    private func json(_ value: JSONValue) -> String {
        String(decoding: (try? Answer.encoder().encode(value)) ?? Data(), as: UTF8.self)
    }
}
