import AppleBridgeControl
import Foundation

// What Music's scripting adds to iTunesLibrary: love, dislike, the person's own rating and how each library song is
// held, and each playlist's class and description.
struct MusicColumns: Sendable, Equatable {
    struct Song: Sendable, Equatable {
        var favorite = false
        var disliked = false
        // Music's rating, 0 to 100, when the person set it rather than Music computing it from the album's.
        var rating: Int?
        var cloudStatus = "unknown"
    }

    struct Playlist: Sendable, Equatable {
        var className: String
        var smart = false
        var description = ""
    }

    var songs: [String: Song]
    var playlists: [String: Playlist]

    static func parse(_ text: String) -> MusicColumns? {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
            let tracks = value.object?["tracks"]?.object, let lists = value.object?["playlists"]?.object,
            let users = value.object?["users"]?.object,
            let ids = strings(tracks["id"]), let favorited = bools(tracks["favorited"]),
            let disliked = bools(tracks["disliked"]), let ratings = integers(tracks["rating"]),
            let kinds = strings(tracks["ratingKind"]), let statuses = strings(tracks["cloudStatus"]),
            [favorited.count, disliked.count, ratings.count, kinds.count, statuses.count].allSatisfy({
                $0 == ids.count
            }),
            let listIDs = strings(lists["id"]), let classes = strings(lists["class"]),
            let descriptions = lists["description"]?.array, classes.count == listIDs.count,
            descriptions.count == listIDs.count,
            let userIDs = strings(users["id"]), let smart = bools(users["smart"]), smart.count == userIDs.count
        else { return nil }
        var songs: [String: Song] = [:]
        for index in ids.indices {
            songs[ids[index]] = Song(
                favorite: favorited[index], disliked: disliked[index],
                rating: kinds[index] == "user" && ratings[index] > 0 ? ratings[index] : nil,
                cloudStatus: statuses[index].replacingOccurrences(of: " ", with: "_"))
        }
        let smartIDs = Set(zip(userIDs, smart).filter(\.1).map(\.0))
        var playlists: [String: Playlist] = [:]
        for index in listIDs.indices {
            playlists[listIDs[index]] = Playlist(
                className: classes[index], smart: smartIDs.contains(listIDs[index]),
                description: descriptions[index].string ?? "")
        }
        return MusicColumns(songs: songs, playlists: playlists)
    }

    static func strings(_ value: JSONValue?) -> [String]? {
        value?.array.flatMap { values in
            let strings = values.compactMap(\.string)
            return strings.count == values.count ? strings : nil
        }
    }

    private static func bools(_ value: JSONValue?) -> [Bool]? {
        value?.array.flatMap { values in
            let bools = values.compactMap(\.bool)
            return bools.count == values.count ? bools : nil
        }
    }

    private static func integers(_ value: JSONValue?) -> [Int]? {
        value?.array.flatMap { values in
            let numbers = values.compactMap { value -> Int? in
                if case .integer(let number) = value { return Int(number) }
                return nil
            }
            return numbers.count == values.count ? numbers : nil
        }
    }
}

// One playlist as Music's scripting holds it now, for a write.
struct MusicPlaylistState: Sendable, Equatable, Codable {
    var className: String
    var smart: Bool
    var name: String
    var description: String
    var parent: String?
    var entries: [String]

    static func parse(_ text: String) -> MusicPlaylistState?? {
        guard let fields = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))?.object,
            let found = fields["found"]?.bool
        else { return nil }
        guard found else { return .some(nil) }
        guard let className = fields["class"]?.string, let smart = fields["smart"]?.bool,
            let name = fields["name"]?.string, let description = fields["description"]?.string,
            let entries = MusicColumns.strings(fields["entries"])
        else { return nil }
        return MusicPlaylistState(
            className: className, smart: smart, name: name, description: description,
            parent: fields["parent"]?.string, entries: entries)
    }
}

struct MusicFolder: Sendable, Equatable, Codable {
    let id: String
    let name: String
    let parent: String?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(parent, forKey: .parent)
    }
}

struct MusicPlaylist: Sendable, Equatable, Codable {
    let id: String
    let name: String
    let description: String
    let kind: String
    let published: Bool?
    let folder: String?
    let entries: [String]
    // Every item Music holds in the playlist, those the library doesn't serve included.
    let songCount: Int
    let readOnly: String?
    let etag: String

    var json: JSONValue { JSONValue(encoding: self) }

    // Music changes a Smart Playlist's songs as they play, when its rules or its order go by plays.
    var withoutSmartEntries: MusicPlaylist {
        guard kind == "smart" else { return self }
        return MusicPlaylist(
            id: id, name: name, description: description, kind: kind, published: published, folder: folder,
            entries: [], songCount: 0, readOnly: readOnly, etag: "")
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(description, forKey: .description)
        try container.encode(entries, forKey: .entries)
        try container.encode(etag, forKey: .etag)
        try container.encode(folder, forKey: .folder)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(name, forKey: .name)
        try container.encode(published, forKey: .published)
        try container.encode(readOnly, forKey: .readOnly)
        try container.encode(songCount, forKey: .songCount)
    }

    // Everything a change can alter, so a change applies only to the Music playlist the caller read.
    static func etag(name: String, description: String, folder: String?, entries: [String]) -> String {
        Canonical.hash([
            "description": description, "entries": entries, "folder": Canonical.orNull(folder), "name": name,
        ])
    }
}

struct MusicAlbum: Sendable, Equatable, Codable {
    let id: String
    let title: String?
    let artist: String?
    let year: Int?
    let trackCount: Int?
    let discCount: Int?
    let compilation: Bool
    let artwork: NotesFiles.Description?
    // The song whose artwork `artwork` describes; not served.
    let artworkSong: String?

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(artist, forKey: .artist)
        try container.encode(artwork, forKey: .artwork)
        try container.encode(compilation, forKey: .compilation)
        try container.encode(discCount, forKey: .discCount)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(trackCount, forKey: .trackCount)
        try container.encode(year, forKey: .year)
    }
}

struct MusicSong: Sendable, Equatable, Codable {
    let id: String
    let title: String
    let artist: String?
    let albumArtist: String?
    let album: String
    let albumTitle: String?
    let composer: String?
    let genre: String?
    let duration: Double
    let trackNumber: Int?
    let discNumber: Int?
    let year: Int?
    let released: String?
    let added: String?
    var lastPlayed: String?
    var playCount: Int
    var skipCount: Int
    var lastSkipped: String?
    let inLibrary: Bool
    let mediaKind: String
    let favorite: Bool?
    let disliked: Bool?
    let rating: Int?
    let cloudStatus: String?
    let etag: String

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(added, forKey: .added)
        try container.encode(album, forKey: .album)
        try container.encode(albumArtist, forKey: .albumArtist)
        try container.encode(albumTitle, forKey: .albumTitle)
        try container.encode(artist, forKey: .artist)
        try container.encode(cloudStatus, forKey: .cloudStatus)
        try container.encode(composer, forKey: .composer)
        try container.encode(discNumber, forKey: .discNumber)
        try container.encode(disliked, forKey: .disliked)
        try container.encode(duration, forKey: .duration)
        try container.encode(etag, forKey: .etag)
        try container.encode(favorite, forKey: .favorite)
        try container.encode(genre, forKey: .genre)
        try container.encode(id, forKey: .id)
        try container.encode(inLibrary, forKey: .inLibrary)
        try container.encode(lastPlayed, forKey: .lastPlayed)
        try container.encode(lastSkipped, forKey: .lastSkipped)
        try container.encode(mediaKind, forKey: .mediaKind)
        try container.encode(playCount, forKey: .playCount)
        try container.encode(rating, forKey: .rating)
        try container.encode(released, forKey: .released)
        try container.encode(skipCount, forKey: .skipCount)
        try container.encode(title, forKey: .title)
        try container.encode(trackNumber, forKey: .trackNumber)
        try container.encode(year, forKey: .year)
    }

    var withoutPlays: MusicSong {
        var song = self
        song.lastPlayed = nil
        song.playCount = 0
        song.skipCount = 0
        song.lastSkipped = nil
        return song
    }

    static func etag(favorite: Bool?, disliked: Bool?, rating: Int?) -> String {
        Canonical.hash([
            "disliked": Canonical.orNull(disliked), "favorite": Canonical.orNull(favorite),
            "rating": Canonical.orNull(rating),
        ])
    }
}

struct MusicLibrary: Sendable, Equatable {
    let account: String
    let folders: [MusicFolder]
    let playlists: [MusicPlaylist]
    let albums: [MusicAlbum]
    let songs: [MusicSong]

    // Scripting and iTunesLibrary may count a library still loading differently for a moment.
    static let countSlack = 5

    static func albumPosition(disc: Int, track: Int) -> Int {
        max(disc, 1) * 1000 + track
    }

    static func build(
        catalog: MusicCatalog, columns: MusicColumns, account: String, messages: AvailabilityMessages,
        artwork: (MusicCatalog.Item) -> NotesFiles.Description?
    ) throws(Unavailable) -> MusicLibrary {
        guard abs(columns.songs.count - catalog.library.count) <= countSlack else {
            throw messages.musicLoading()
        }
        let items = Dictionary(catalog.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let folderIDs = Set(catalog.playlists.filter { $0.kind == .folder }.map(\.id))
        let folders = catalog.playlists.filter { $0.kind == .folder }.map {
            MusicFolder(id: $0.id, name: $0.name, parent: $0.parent.flatMap { folderIDs.contains($0) ? $0 : nil })
        }
        let kept = catalog.playlists.filter { $0.kind == .regular || $0.kind == .smart }
        var served = Set(catalog.library.filter { items[$0]?.kind != nil })
        for playlist in kept where columns.playlists[playlist.id]?.className != appleMusicClass {
            served.formUnion(playlist.entries.filter { items[$0]?.kind != nil })
        }
        let playlists = kept.map { playlist in
            make(
                playlist, columns: columns.playlists[playlist.id], folders: folderIDs,
                foreign: playlist.entries.contains { items[$0]?.kind == nil }, served: served)
        }
        let songs = served.sorted().compactMap { id in
            items[id].map { song($0, inLibrary: catalog.library.contains(id), columns: columns.songs[id]) }
        }
        return MusicLibrary(
            account: MusicAccess.accountKey(account), folders: folders.sorted { $0.id < $1.id },
            playlists: playlists.sorted { $0.id < $1.id },
            albums: albums(of: served.compactMap { items[$0] }, artwork: artwork),
            songs: songs)
    }

    static let appleMusicClass = "subscriptionPlaylist"

    // `served` limits the entries to songs the library serves; `nil` keeps them all.
    static func make(
        _ playlist: MusicCatalog.Playlist, columns: MusicColumns.Playlist?, folders: Set<String>, foreign: Bool,
        served: Set<String>?
    ) -> MusicPlaylist {
        let smart = playlist.kind == .smart || columns?.smart == true
        let kind = columns?.className == appleMusicClass ? "apple_music" : smart ? "smart" : "playlist"
        let published: Bool? =
            switch playlist.published {
            case .yes: true
            case .no: false
            case .unknown: nil
            }
        let readOnly: String? =
            if kind == "smart" { "smart" } else if kind == "apple_music" { "apple_music" } else if published == true {
                "published"
            } else if published == nil || columns?.className != "userPlaylist" || foreign { "unknown" } else { nil }
        let folder = playlist.parent.flatMap { folders.contains($0) ? $0 : nil }
        let description = columns?.description ?? ""
        return MusicPlaylist(
            id: playlist.id, name: playlist.name, description: description, kind: kind, published: published,
            folder: folder,
            entries: served.map { served in playlist.entries.filter { served.contains($0) } }
                ?? playlist.entries, songCount: playlist.entries.count, readOnly: readOnly,
            etag: MusicPlaylist.etag(
                name: playlist.name, description: description, folder: folder, entries: playlist.entries))
    }

    private static func song(_ item: MusicCatalog.Item, inLibrary: Bool, columns: MusicColumns.Song?) -> MusicSong {
        let held = inLibrary ? columns : nil
        let favorite = inLibrary ? held?.favorite ?? false : nil
        let disliked = inLibrary ? held?.disliked ?? false : nil
        return MusicSong(
            id: item.id, title: item.title, artist: item.artist, albumArtist: item.albumArtist, album: item.album,
            albumTitle: item.albumTitle, composer: item.composer, genre: item.genre,
            duration: Double(item.milliseconds) / 1000, trackNumber: positive(item.trackNumber),
            discNumber: positive(item.discNumber), year: positive(item.year), released: instant(item.released),
            added: instant(item.added), lastPlayed: instant(item.lastPlayed), playCount: item.playCount,
            skipCount: item.skipCount, lastSkipped: instant(item.lastSkipped), inLibrary: inLibrary,
            mediaKind: item.kind?.rawValue ?? "song", favorite: favorite, disliked: disliked, rating: held?.rating,
            cloudStatus: inLibrary ? held?.cloudStatus ?? "unknown" : nil,
            etag: MusicSong.etag(favorite: favorite, disliked: disliked, rating: held?.rating))
    }

    private static func albums(
        of songs: [MusicCatalog.Item], artwork: (MusicCatalog.Item) -> NotesFiles.Description?
    ) -> [MusicAlbum] {
        Dictionary(grouping: songs, by: \.album).map { id, songs in
            let ordered = songs.sorted {
                (albumPosition(disc: $0.discNumber, track: $0.trackNumber), $0.id)
                    < (albumPosition(disc: $1.discNumber, track: $1.trackNumber), $1.id)
            }
            let first = ordered[0]
            var picture: (String, NotesFiles.Description)?
            for song in ordered where song.hasArtwork {
                if let description = artwork(song) {
                    picture = (song.id, description)
                    break
                }
            }
            return MusicAlbum(
                id: id, title: first.albumTitle, artist: first.albumArtist,
                year: songs.map(\.year).filter { $0 > 0 }.min(), trackCount: positive(first.albumTrackCount),
                discCount: positive(first.albumDiscCount), compilation: first.compilation,
                artwork: picture?.1, artworkSong: picture?.0)
        }.sorted { $0.id < $1.id }
    }

    private static func positive(_ number: Int) -> Int? {
        number > 0 ? number : nil
    }

    private static func instant(_ date: Date?) -> String? {
        date.map { ReminderDecoding.instant($0.timeIntervalSince1970) }
    }
}
