import Foundation
import Synchronization
import iTunesLibrary

// What the iTunesLibrary framework holds, as plain values: the songs, which of them are in the library, and every
// playlist with its entries in Music's order.
struct MusicCatalog: Sendable, Equatable {
    struct Item: Sendable, Equatable {
        enum Kind: String, Sendable {
            case song
            case musicVideo = "music_video"
        }

        var id: String
        var kind: Kind?
        var title = ""
        var artist: String?
        var albumArtist: String?
        var album = ""
        var albumTitle: String?
        var albumTrackCount = 0
        var albumDiscCount = 0
        var compilation = false
        var composer: String?
        var genre: String?
        var milliseconds = 0
        var trackNumber = 0
        var discNumber = 0
        var year = 0
        var released: Date?
        var added: Date?
        var lastPlayed: Date?
        var playCount = 0
        var skipCount = 0
        var lastSkipped: Date?
        var modified: Date?
        var hasArtwork = false
    }

    struct Playlist: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            case regular
            case smart
            case folder
            // The library, the Music playlist and every playlist Music keeps itself, such as Recently Played.
            case apple
        }

        enum Published: Sendable, Equatable {
            case yes
            case no
            // iTunesLibrary has no `globalID` on this macOS.
            case unknown
        }

        var id: String
        var name: String
        var kind: Kind
        var parent: String?
        var entries: [String]
        var published: Published
    }

    var items: [Item]
    var library: Set<String>
    var playlists: [Playlist]

    static func identifier(_ number: NSNumber) -> String {
        String(format: "%016llX", number.uint64Value)
    }

    static func isIdentifier(_ text: String) -> Bool {
        text.utf8.count == 16 && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) }
    }
}

// Reads iTunesLibrary, which Apple's library agent serves with Music closed, and keeps the last read for artwork.
final class SystemMusicCatalog: Sendable {
    static let shared = SystemMusicCatalog()
    // Private on ITLibPlaylist: a playlist published to Apple Music has one (macOS 27). Checked before every use.
    static let globalID = NSSelectorFromString("globalID")

    // ITLibrary isn't Sendable; every use of it is under this lock.
    private final class Held: @unchecked Sendable {
        var library: ITLibrary?
        var artwork: [String: ITLibMediaItem] = [:]
    }

    private let held = Mutex(Held())

    func read() -> MusicCatalog? {
        let library: ITLibrary
        do {
            library = try ITLibrary(apiVersion: "1.1", options: .lazyLoadData)
        } catch {
            Log.music.error("iTunesLibrary couldn't open the library")
            return nil
        }
        var items: [MusicCatalog.Item] = []
        var artwork: [String: ITLibMediaItem] = [:]
        for item in library.allMediaItems {
            let album = item.album
            let entry = MusicCatalog.Item(
                id: MusicCatalog.identifier(item.persistentID),
                kind: item.mediaKind == .kindSong ? .song : item.mediaKind == .kindMusicVideo ? .musicVideo : nil,
                title: item.title, artist: item.artist?.name, albumArtist: album.albumArtist,
                album: MusicCatalog.identifier(album.persistentID), albumTitle: album.title,
                albumTrackCount: album.trackCount, albumDiscCount: album.discCount, compilation: album.isCompilation,
                composer: item.composer.isEmpty ? nil : item.composer, genre: item.genre.isEmpty ? nil : item.genre,
                milliseconds: item.totalTime, trackNumber: item.trackNumber, discNumber: album.discNumber,
                year: item.year, released: item.releaseDate, added: item.addedDate, lastPlayed: item.lastPlayedDate,
                playCount: item.playCount, skipCount: item.skipCount, lastSkipped: item.skipDate,
                modified: item.modifiedDate, hasArtwork: item.hasArtworkAvailable)
            items.append(entry)
            if entry.hasArtwork, entry.kind != nil { artwork[entry.id] = item }
        }
        var playlists: [MusicCatalog.Playlist] = []
        var libraryIDs: Set<String> = []
        for playlist in library.allPlaylists {
            let entries = playlist.items.map { MusicCatalog.identifier($0.persistentID) }
            if playlist.isPrimary { libraryIDs.formUnion(entries) }
            let kind: MusicCatalog.Playlist.Kind =
                if playlist.isPrimary || playlist.distinguishedKind != .kindNone { .apple } else {
                    switch playlist.kind {
                    case .folder: .folder
                    case .regular: .regular
                    default: .smart
                    }
                }
            let published: MusicCatalog.Playlist.Published =
                playlist.responds(to: Self.globalID)
                ? ((playlist.value(forKey: "globalID") as? String).map { $0.isEmpty ? .no : .yes } ?? .no) : .unknown
            playlists.append(
                MusicCatalog.Playlist(
                    id: MusicCatalog.identifier(playlist.persistentID), name: playlist.name, kind: kind,
                    parent: playlist.parentID.map(MusicCatalog.identifier), entries: entries, published: published))
        }
        held.withLock {
            $0.library = library
            $0.artwork = artwork
        }
        return MusicCatalog(items: items, library: libraryIDs, playlists: playlists)
    }

    // Reads the library first when nothing was read yet.
    func artwork(song: String) -> Data? {
        if held.withLock({ $0.library == nil }) { _ = read() }
        return held.withLock { held in autoreleasepool { held.artwork[song]?.artwork?.imageData } }
    }
}
