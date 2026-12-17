import Foundation

// Every value reaches a script as an argument, never inside its source. Reads are JavaScript, so they answer JSON;
// writes are AppleScript, the language the moves below were proved in (Music 1.7).
enum MusicScripts {
    static let readTimeout: Duration = .seconds(30)
    // Inside the Music write deadline, with room for the reads around a write.
    static let writeTimeout: Duration = .seconds(50)

    // A column of an empty playlist or library fails with -1728 instead of answering an empty list (Music 1.7).
    private static let column = """
        function column(read) {
          try { return read(); } catch (error) { if (error.errorNumber === -1728) { return []; } throw error; }
        }
        """

    // One Apple event per column: reading track by track is far too slow for a large library.
    static let columns = MusicScript(
        source: column + """

            function run(argv) {
              const music = Application('com.apple.Music');
              const tracks = music.libraryPlaylists[0].tracks;
              const playlists = music.playlists;
              const users = music.userPlaylists;
              return JSON.stringify({
                tracks: {
                  id: column(() => tracks.persistentID()), favorited: column(() => tracks.favorited()),
                  disliked: column(() => tracks.disliked()), rating: column(() => tracks.rating()),
                  ratingKind: column(() => tracks.ratingKind()), cloudStatus: column(() => tracks.cloudStatus())
                },
                playlists: {
                  id: column(() => playlists.persistentID()), class: column(() => playlists.class()),
                  description: column(() => playlists.description())
                },
                users: { id: column(() => users.persistentID()), smart: column(() => users.smart()) }
              });
            }
            """, javaScript: true)

    static let playlist = MusicScript(
        source: column + """

            function run(argv) {
              const music = Application('com.apple.Music');
              const found = music.playlists.whose({ persistentID: argv[0] });
              if (found.length === 0) { return JSON.stringify({ found: false }); }
              const playlist = found[0];
              let parent = null;
              try { parent = playlist.parent().persistentID(); } catch (error) {
                if (error.errorNumber !== -1728) { throw error; }
              }
              const kind = playlist.class();
              return JSON.stringify({
                found: true, class: kind, smart: kind === 'userPlaylist' ? playlist.smart() : false,
                name: playlist.name(), description: playlist.description() || '', parent: parent,
                entries: column(() => playlist.tracks.persistentID())
              });
            }
            """, javaScript: true)

    static let song = MusicScript(
        source: """
            function run(argv) {
              const music = Application('com.apple.Music');
              const found = music.libraryPlaylists[0].tracks.whose({ persistentID: argv[0] });
              if (found.length === 0) { return JSON.stringify({ found: false }); }
              const track = found[0];
              return JSON.stringify({
                found: true, favorited: track.favorited(), disliked: track.disliked(), rating: track.rating(),
                ratingKind: track.ratingKind()
              });
            }
            """, javaScript: true)

    static let make = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    return persistent ID of (make new user playlist with properties {name:item 1 of argv})
                end tell
            end run
            """)

    // For the self-test only: the bridge changes no folder.
    static let makeFolder = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    return persistent ID of (make new folder playlist with properties {name:item 1 of argv})
                end tell
            end run
            """)

    static let deleteFolder = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    delete (first folder playlist whose persistent ID is item 1 of argv)
                end tell
            end run
            """)

    static let rename = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set name of (first user playlist whose persistent ID is item 1 of argv) to item 2 of argv
                end tell
            end run
            """)

    static let describe = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set description of (first user playlist whose persistent ID is item 1 of argv) to item 2 of argv
                end tell
            end run
            """)

    static let moveToFolder = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set thePlaylist to first user playlist whose persistent ID is item 1 of argv
                    move thePlaylist to (first folder playlist whose persistent ID is item 2 of argv)
                end tell
            end run
            """)

    // Removes every copy of each song, by persistent ID, so an entry another app moved meanwhile stays.
    static let removeEntries = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set thePlaylist to first user playlist whose persistent ID is item 1 of argv
                    repeat with theIndex from 2 to count of argv
                        delete (every track of thePlaylist whose persistent ID is item theIndex of argv)
                    end repeat
                end tell
            end run
            """)

    // Music appends a duplicated track whatever location it's given (Music 1.7). Answers the songs it didn't find.
    static let addSongs = MusicScript(
        source: """
            on run argv
                set missing to {}
                tell application id "com.apple.Music"
                    set thePlaylist to first user playlist whose persistent ID is item 1 of argv
                    repeat with position from 2 to count of argv
                        set theSong to item position of argv
                        set found to (every track of library playlist 1 whose persistent ID is theSong)
                        if found is {} then
                            set end of missing to theSong
                        else
                            duplicate (item 1 of found) to thePlaylist
                        end if
                    end repeat
                end tell
                set AppleScript's text item delimiters to linefeed
                return missing as text
            end run
            """)

    // Moving an entry to the end is the one move Music takes inside a playlist (Music 1.7). Each move names the
    // song it expects at that position and stops with "changed" when another is there.
    static let moveToEnd = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set thePlaylist to first user playlist whose persistent ID is item 1 of argv
                    repeat with theIndex from 2 to count of argv by 2
                        set theTrack to track ((item theIndex of argv) as integer) of thePlaylist
                        if persistent ID of theTrack is not item (theIndex + 1) of argv then return "changed"
                        move theTrack to end of thePlaylist
                    end repeat
                end tell
                return ""
            end run
            """)

    static let playlistsNamed = MusicScript(
        source: column + """

            function run(argv) {
              const found = Application('com.apple.Music').userPlaylists.whose({ name: { _beginsWith: argv[0] } });
              return column(() => found.persistentID()).join('\\n');
            }
            """, javaScript: true)

    static let delete = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    delete (first user playlist whose persistent ID is item 1 of argv)
                end tell
            end run
            """)

    // Pairs of a property and its value follow the song, in the order to set them.
    static let changeSong = MusicScript(
        source: """
            on run argv
                tell application id "com.apple.Music"
                    set theSong to first track of library playlist 1 whose persistent ID is item 1 of argv
                    repeat with position from 2 to (count of argv) - 1 by 2
                        set theValue to item (position + 1) of argv
                        if item position of argv is "favorited" then
                            set favorited of theSong to (theValue is "true")
                        else if item position of argv is "disliked" then
                            set disliked of theSong to (theValue is "true")
                        else if item position of argv is "rating" then
                            set rating of theSong to (theValue as integer)
                        end if
                    end repeat
                end tell
            end run
            """)
}
