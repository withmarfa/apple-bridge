import Foundation
import Synchronization

// A playlist change the bridge admitted, kept until Music holds all of it.
struct MusicPendingChange: Sendable, Codable, Equatable {
    let request: String
    let playlist: String
    var name: String?
    var description: String?
    // `nil`: the folder stays. `.some(nil)`: the top of the library.
    var folder: String??
    var remove: [String] = []
    var add: [String] = []
    var order: [String]?

    private enum CodingKeys: String, CodingKey {
        case request, playlist, name, description, movesFolder, folder, remove, add, order
    }

    init(
        request: String, playlist: String, name: String? = nil, description: String? = nil, folder: String?? = nil,
        remove: [String] = [], add: [String] = [], order: [String]? = nil
    ) {
        self.request = request
        self.playlist = playlist
        self.name = name
        self.description = description
        self.folder = folder
        self.remove = remove
        self.add = add
        self.order = order
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        request = try container.decode(String.self, forKey: .request)
        playlist = try container.decode(String.self, forKey: .playlist)
        name = try container.decode(String?.self, forKey: .name)
        description = try container.decode(String?.self, forKey: .description)
        let folder = try container.decode(String?.self, forKey: .folder)
        self.folder = try container.decode(Bool.self, forKey: .movesFolder) ? .some(folder) : nil
        remove = try container.decode([String].self, forKey: .remove)
        add = try container.decode([String].self, forKey: .add)
        order = try container.decode([String]?.self, forKey: .order)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(request, forKey: .request)
        try container.encode(playlist, forKey: .playlist)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(folder != nil, forKey: .movesFolder)
        try container.encode(folder ?? nil, forKey: .folder)
        try container.encode(remove, forKey: .remove)
        try container.encode(add, forKey: .add)
        try container.encode(order, forKey: .order)
    }
}

// An admitted change with the playlist as it was before the bridge wrote any of it.
struct MusicJournaledChange: Sendable, Codable, Equatable {
    let change: MusicPendingChange
    let start: MusicPlaylistState
    // The bridge made the playlist in this write, so iTunesLibrary may not list it yet.
    var made = false
    // The entries the last run of moves started from.
    var moving: [String]?
    // The tries at finishing it that failed, at most one per `MusicWriteEngine.attemptSpacing`.
    var attempts = 0
    var lastCountedFailure: Date?
}

protocol MusicChangeJournal: Sendable {
    func pending() throws -> MusicJournaledChange?
    func begin(_ change: MusicJournaledChange) throws
    func finish() throws
}

struct MusicChangeFile: MusicChangeJournal {
    let home: BridgeHome

    func pending() throws -> MusicJournaledChange? {
        guard let data = try readPrivateFile(home.musicJournalFile) else { return nil }
        guard let change = try? JSONDecoder().decode(MusicJournaledChange.self, from: data) else {
            throw BridgeFileError.invalid(home.musicJournalFile.path, "not the JSON the bridge writes")
        }
        return change
    }

    func begin(_ change: MusicJournaledChange) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try home.withLock { try home.writeAtomically(encoder.encode(change), to: home.musicJournalFile) }
    }

    func finish() throws {
        try home.withLock {
            guard unlink(home.musicJournalFile.path) == 0 || errno == ENOENT else {
                throw BridgeFileError.system("unlink", home.musicJournalFile.path, errno)
            }
        }
    }
}

final class MemoryChangeJournal: MusicChangeJournal {
    private let change = Mutex<MusicJournaledChange?>(nil)

    func pending() throws -> MusicJournaledChange? { change.withLock { $0 } }
    func begin(_ change: MusicJournaledChange) throws { self.change.withLock { $0 = change } }
    func finish() throws { change.withLock { $0 = nil } }
}

// What a deleted playlist held, so a restore can make it again.
struct MusicDeletedPlaylist: Sendable, Codable, Equatable {
    let id: String
    let name: String
    let description: String
    let folder: String?
    let entries: [String]
    let deleted: Date
    // The playlist a restore made from this copy.
    var restoredAs: String?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(folder, forKey: .folder)
        try container.encode(entries, forKey: .entries)
        try container.encode(deleted, forKey: .deleted)
        try container.encode(restoredAs, forKey: .restoredAs)
    }
}

protocol MusicDeletedStore: Sendable {
    func copy(of playlist: String) throws -> MusicDeletedPlaylist?
    func keep(_ copy: MusicDeletedPlaylist) throws
    func remove(_ playlist: String) throws
}

struct MusicDeletedFile: MusicDeletedStore {
    static let kept: TimeInterval = 30 * 24 * 60 * 60

    let home: BridgeHome
    var now: @Sendable () -> Date = { Date() }

    func copy(of playlist: String) throws -> MusicDeletedPlaylist? {
        try load().last { $0.id == playlist }
    }

    func keep(_ copy: MusicDeletedPlaylist) throws {
        try change {
            $0.removeAll { $0.id == copy.id }
            $0.append(copy)
        }
    }

    func remove(_ playlist: String) throws {
        try change { $0.removeAll { $0.id == playlist } }
    }

    private func change(_ body: (inout [MusicDeletedPlaylist]) -> Void) throws {
        try home.withLock {
            let cutoff = now().addingTimeInterval(-Self.kept)
            var copies = try load().filter { $0.deleted > cutoff }
            body(&copies)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try home.writeAtomically(encoder.encode(FileContents(playlists: copies)), to: home.musicDeletedFile)
        }
    }

    private func load() throws -> [MusicDeletedPlaylist] {
        guard let data = try readPrivateFile(home.musicDeletedFile, maximumSize: 32 << 20) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let contents = try? decoder.decode(FileContents.self, from: data) else {
            throw BridgeFileError.invalid(home.musicDeletedFile.path, "not the JSON the bridge writes")
        }
        let cutoff = now().addingTimeInterval(-Self.kept)
        return contents.playlists.filter { $0.deleted > cutoff }
    }

    private struct FileContents: Codable {
        let playlists: [MusicDeletedPlaylist]
    }
}

final class MemoryDeletedStore: MusicDeletedStore {
    private let copies = Mutex<[String: MusicDeletedPlaylist]>([:])

    func copy(of playlist: String) throws -> MusicDeletedPlaylist? { copies.withLock { $0[playlist] } }
    func keep(_ copy: MusicDeletedPlaylist) throws { copies.withLock { $0[copy.id] = copy } }
    func remove(_ playlist: String) throws { copies.withLock { _ = $0.removeValue(forKey: playlist) } }
}

// The unfinished changes the bridge dropped since it started, newest last.
final class MusicDroppedChanges: Sendable {
    static let kept = 20

    private let changes = Mutex<[AppStatus.DroppedChange]>([])

    var value: [AppStatus.DroppedChange] { changes.withLock { $0 } }

    func add(_ change: AppStatus.DroppedChange) {
        changes.withLock { $0 = Array(($0 + [change]).suffix(Self.kept)) }
    }
}

/// The largest Music library the bridge has read since the owner last accepted its size.
///
/// A read or a write that finds far fewer songs, as when Music is signed out of iCloud Music Library, is refused with
/// `music_library_shrank`. Only `apple-bridge accept music` lowers it.
public struct MusicBaseline: Sendable, Codable, Equatable {
    var songs: Int
    // Songs in the library that iCloud holds.
    var cloud: Int

    static let minimumDrop = 500
    static let cloudStatuses: Set<String> = ["matched", "purchased", "subscription", "uploaded"]

    init(songs: Int, cloud: Int) {
        self.songs = songs
        self.cloud = cloud
    }

    init(_ library: MusicLibrary) {
        let held = library.songs.filter(\.inLibrary)
        self.init(songs: held.count, cloud: held.count { $0.cloudStatus.map(Self.cloudStatuses.contains) == true })
    }

    // The songs a library read of `catalog` would count; the catalog alone can't tell which iCloud holds.
    static func songs(in catalog: MusicCatalog) -> Int {
        let songs = Set(catalog.items.lazy.filter { $0.kind != nil }.map(\.id))
        return catalog.library.count(where: songs.contains)
    }

    func shrank(to now: MusicBaseline) -> Bool {
        Self.fell(songs, now.songs) || Self.fell(cloud, now.cloud)
    }

    func shrank(toSongs now: Int) -> Bool {
        Self.fell(songs, now)
    }

    func raised(to now: MusicBaseline) -> MusicBaseline {
        MusicBaseline(songs: max(songs, now.songs), cloud: max(cloud, now.cloud))
    }

    private static func fell(_ before: Int, _ after: Int) -> Bool {
        after * 2 < before && before - after >= minimumDrop
    }

    /// Takes the library as the next read finds it as its size, after songs were removed on purpose.
    public static func forget(in home: BridgeHome) throws {
        try home.withLock {
            guard unlink(home.musicBaselineFile.path) == 0 || errno == ENOENT else {
                throw BridgeFileError.system("unlink", home.musicBaselineFile.path, errno)
            }
        }
    }
}

struct MusicBaselineFile: Sendable {
    let home: BridgeHome

    func load() throws -> MusicBaseline? {
        guard let data = try readPrivateFile(home.musicBaselineFile) else { return nil }
        guard let baseline = try? JSONDecoder().decode(MusicBaseline.self, from: data) else {
            throw BridgeFileError.invalid(home.musicBaselineFile.path, "not the JSON the bridge writes")
        }
        return baseline
    }

    func load(_ messages: AvailabilityMessages) throws(Unavailable) -> MusicBaseline? {
        do {
            return try load()
        } catch {
            throw messages.writeFailed(
                "The bridge can't read music-baseline.json. Run apple-bridge accept music to start it again.")
        }
    }

    func save(_ baseline: MusicBaseline) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try home.withLock { try home.writeAtomically(encoder.encode(baseline), to: home.musicBaselineFile) }
    }
}
