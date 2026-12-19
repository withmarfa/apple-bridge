import Darwin
import Foundation

/// The largest Music library the bridge has read since the owner last accepted its size.
///
/// A read or a write that finds far fewer songs, as when Music is signed out of iCloud Music Library, is refused with
/// `music_library_shrank`. Only ``forget(in:)`` lowers it.
public struct MusicBaseline: Sendable, Codable, Equatable {
    package var songs: Int
    // Songs in the library that iCloud holds.
    package var cloud: Int

    package static let minimumDrop = 500
    package static let cloudStatuses: Set<String> = ["matched", "purchased", "subscription", "uploaded"]

    package init(songs: Int, cloud: Int) {
        self.songs = songs
        self.cloud = cloud
    }

    package func shrank(to now: MusicBaseline) -> Bool {
        Self.fell(songs, now.songs) || Self.fell(cloud, now.cloud)
    }

    package func shrank(toSongs now: Int) -> Bool {
        Self.fell(songs, now)
    }

    package func raised(to now: MusicBaseline) -> MusicBaseline {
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
