import AppleBridgeControl
import Foundation

// One song's love, dislike and rating as Music's scripting holds them now.
struct MusicSongState: Sendable, Equatable {
    var favorite: Bool
    var disliked: Bool
    // Music's rating when the person set it; `nil` when it's 0 or computed from the album's.
    var rating: Int?

    var etag: String { MusicSong.etag(favorite: favorite, disliked: disliked, rating: rating) }

    func json(id: String) -> JSONValue {
        [
            "disliked": .bool(disliked), "etag": .string(etag), "favorite": .bool(favorite), "id": .string(id),
            "rating": rating.map { .integer(Int64($0)) } ?? .null,
        ]
    }

    static func parse(_ text: String) -> MusicSongState?? {
        guard let fields = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)))?.object,
            let found = fields["found"]?.bool
        else { return nil }
        guard found else { return .some(nil) }
        guard let favorite = fields["favorited"]?.bool, let disliked = fields["disliked"]?.bool,
            case .integer(let rating)? = fields["rating"], let kind = fields["ratingKind"]?.string
        else { return nil }
        return MusicSongState(
            favorite: favorite, disliked: disliked, rating: kind == "user" && rating > 0 ? Int(rating) : nil)
    }
}

// One call is one write, run to its answer on the calling thread; the write queue runs them one at a time.
struct MusicWriteEngine: Sendable {
    let reader: MusicReader
    let limit: any WriteLimit
    let journal: any CreateJournal
    let changes: any MusicChangeJournal
    let deleted: any MusicDeletedStore
    let baseline: MusicBaselineFile
    var approval = WriteApproval { true }
    var outsideLimit = RefusalCount()
    var dropped = MusicDroppedChanges()
    var now: @Sendable () -> Date = { Date() }
    var pause: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    // Tells the library its revision may have moved.
    var changed: @Sendable () -> Void = {}

    static let maximumEvents = 2500
    static let maximumName = 255
    static let maximumDescription = 4096
    static let ratings: Set<Int> = [0, 20, 40, 60, 80, 100]
    // Music can undo a change silently a moment after it shows (Music 1.7), so every write is read back twice.
    static let readBackAfter: TimeInterval = 3

    var messages: AvailabilityMessages { reader.messages }
    var access: MusicAccess { reader.access }

    struct Stop: Error {
        let answer: WriteAnswer

        init(_ answer: WriteAnswer) {
            self.answer = answer
        }

        static func refused(_ code: Refusal, _ message: String) -> Stop {
            Stop(.refused(code, message))
        }

        static func unavailable(_ unavailable: Unavailable) -> Stop {
            Stop(.unavailable(unavailable))
        }
    }

    func perform(_ command: MusicWriteCommand) -> WriteAnswer {
        approval.write { answer(command) } ?? .unavailable(messages.notApproved(.music))
    }

    private func answer(_ command: MusicWriteCommand) -> WriteAnswer {
        defer { changed() }
        do throws(Stop) {
            try finishPending()
            switch command {
            case .create(let request, let name, let description, let folder, let songs):
                return try create(request: request, name: name, description: description, folder: folder, songs: songs)
            case .change(let pending, let etag):
                return try change(pending, etag: etag)
            case .delete(_, let id, let etag):
                return try delete(id, etag: etag)
            case .restore(let request, let id):
                return try restore(id, request: request)
            case .changeSong(_, let id, let etag, let favorite, let disliked, let rating):
                return try changeSong(id, etag: etag, favorite: favorite, disliked: disliked, rating: rating)
            }
        } catch {
            return error.answer
        }
    }

    // MARK: A change the bridge started and didn't finish

    // `true` when no change is left unfinished.
    @discardableResult
    func recover() -> Bool {
        approval.write {
            defer { changed() }
            do throws(Stop) {
                try finishPending()
                return true
            } catch {
                return false
            }
        } ?? false
    }

    // Keeps the change on any failure but a refusal, a deleted playlist or folder, an edit made in Music meanwhile or
    // the last of `finishAttempts`.
    private func finishPending() throws(Stop) {
        guard let journaled = try pendingChange() else { return }
        Log.music.notice("Finishing a playlist change the bridge started earlier")
        try ready()
        let id = journaled.change.playlist
        do throws(Stop) {
            let catalog = try catalog()
            guard let state = try playlist(id, after: false) else { return drop(journaled, .deleted) }
            _ = try writable(id, state, in: catalog, made: journaled.made)
            if case .some(.some(let folder)) = journaled.change.folder, folder != state.parent {
                try folderExists(folder, in: catalog)
            }
            guard Self.isOnItsWay(state, journaled) else { return drop(journaled, .changedInMusic) }
            _ = try apply(journaled, to: state)
            endChange()
        } catch  where error.answer.status == 422 {
            drop(journaled, .refused)
        } catch  where error.answer.status == 503 {
            throw error
        } catch {
            // `apply` may have journaled progress since `journaled` was read.
            var failed = (try? pendingChange()) ?? journaled
            let failedAt = now()
            if failed.lastCountedFailure.map({ failedAt.timeIntervalSince($0) >= Self.attemptSpacing }) ?? true {
                failed.attempts += 1
                failed.lastCountedFailure = failedAt
            }
            guard failed.attempts < Self.finishAttempts else { return drop(failed, .failed) }
            Log.music.error("A playlist change the bridge started earlier didn't finish; it stays to try again")
            do {
                try changes.begin(failed)
            } catch {
                Log.music.error("The bridge couldn't count a failed try at a Music change")
            }
            throw .unavailable(messages.musicWriting())
        }
    }

    static let finishAttempts = 3
    // Reads and writes both finish a change, so a slow Music would spend every try within minutes.
    static let attemptSpacing: TimeInterval = 600

    private func pendingChange() throws(Stop) -> MusicJournaledChange? {
        do {
            return try changes.pending()
        } catch {
            throw .unavailable(
                messages.writeFailed("The bridge can't read its record of Music changes (music-journal.json)."))
        }
    }

    private func drop(_ journaled: MusicJournaledChange, _ reason: AppStatus.DroppedChange.Reason) {
        Log.music.notice("Dropped a playlist change the bridge started earlier: \(reason.rawValue, privacy: .public)")
        dropped.add(
            AppStatus.DroppedChange(
                request: journaled.change.request, playlist: journaled.change.playlist, reason: reason,
                dropped: now().ISO8601Format()))
        endChange()
    }

    // Whether `state` is where the change started or a state its own steps pass through, so finishing it overwrites
    // no edit made in Music meanwhile.
    static func isOnItsWay(_ state: MusicPlaylistState, _ journaled: MusicJournaledChange) -> Bool {
        let (change, start) = (journaled.change, journaled.start)
        let folder: String? = if case .some(.some(let folder)) = change.folder { folder } else { start.parent }
        guard state.name == start.name || state.name == change.name,
            state.description == start.description || state.description == change.description,
            state.parent == start.parent || state.parent == folder
        else { return false }
        var entries = start.entries
        if state.entries == entries { return true }
        for song in change.remove where entries.contains(song) {
            entries.removeAll { $0 == song }
            if state.entries == entries { return true }
        }
        let adding = change.add.filter { !entries.contains($0) }
        if state.entries.starts(with: entries), isSubsequence(state.entries.dropFirst(entries.count), of: adding) {
            return true
        }
        guard let order = change.order else { return false }
        var moving = journaled.moving ?? entries + adding
        if state.entries == moving { return true }
        for move in moves(from: moving, to: order) {
            moving.append(moving.remove(at: move.position - 1))
            if state.entries == moving { return true }
        }
        return false
    }

    private func endChange() {
        do {
            try changes.finish()
        } catch {
            Log.music.error("The bridge couldn't clear its record of a finished Music change")
        }
    }

    // MARK: Playlists

    private func create(
        request: String, name: String, description: String, folder: String?, songs: [String]
    ) throws(Stop) -> WriteAnswer {
        if let answer = try earlier(
            request, wanted: Expected(name: name, description: description, folder: folder, entries: songs))
        {
            return answer
        }
        try ready()
        let catalog = try catalog()
        try check(name: name)
        try check(description: description)
        if let folder { try folderExists(folder, in: catalog) }
        try librarySongs(songs, in: catalog)
        try fits(songs.count + 3)
        let (id, notAdded) = try make(
            request: request, name: name, description: description, folder: folder, songs: songs)
        let expected = Expected(
            name: name, description: description, folder: folder,
            entries: songs.filter { !notAdded.contains($0) })
        Log.music.info("Created a playlist")
        return try readBack(
            id, expected: expected, catalog: catalog, made: true, fields: ["made": "new", "notAdded": ids(notAdded)])
    }

    private func change(_ change: MusicPendingChange, etag: String) throws(Stop) -> WriteAnswer {
        try ready()
        let catalog = try catalog()
        guard let state = try playlist(change.playlist, after: false) else {
            throw Stop(.notFound("Music has no such playlist. It may have been deleted."))
        }
        let served = try writable(change.playlist, state, in: catalog)
        guard served.etag == etag else {
            throw Stop(
                .conflict("The playlist changed since it was read. Nothing was written.", "playlist", served.json))
        }
        if let name = change.name { try check(name: name) }
        if let description = change.description { try check(description: description) }
        switch change.folder {
        case .some(.some(let folder)): try folderExists(folder, in: catalog)
        // Music 1.7 on macOS 27 answers `move` to its source without moving the playlist.
        case .some(.none) where served.folder != nil:
            throw .refused(
                .cannotLeaveFolder,
                "Music can move a playlist into a folder but not out to the top of the library. Move it in Music.")
        default: break
        }
        let removing = Set(change.remove)
        guard removing.isDisjoint(with: change.add) else {
            throw .refused(.invalidRequest, "A song can't be both added and removed in one change.")
        }
        try librarySongs(change.add, in: catalog)
        let kept = state.entries.filter { !removing.contains($0) }
        let present = Set(kept)
        let result = kept + change.add.filter { !present.contains($0) }
        if let order = change.order {
            guard present.count == kept.count else {
                throw .refused(
                    .duplicateSongs,
                    "The playlist holds a song more than once, so the bridge doesn't reorder it: a move could take "
                        + "away a copy. Add and remove songs instead, or remove the extra copies in Music.")
            }
            guard order.count == result.count, Set(order) == Set(result) else {
                throw .refused(
                    .orderMismatch,
                    "order must hold exactly the playlist's songs after the removals and additions, each once.")
            }
        }
        let events =
            [change.name != nil, change.description != nil, change.folder != nil].filter(\.self).count
            + (state.entries.count - kept.count) + (result.count - kept.count)
            + (change.order.map { Self.moves(from: result, to: $0).count } ?? 0)
        try fits(events)
        let expected = Expected(
            name: change.name ?? state.name, description: change.description ?? state.description,
            folder: change.folder ?? served.folder, entries: change.order ?? result)
        guard !expected.holds(state, folders: folders(catalog)) else {
            return .ok(["applied": true, "id": .string(change.playlist), "notAdded": [], "playlist": served.json])
        }
        let journaled = MusicJournaledChange(change: change, start: state)
        try journal(journaled)
        let notAdded = try apply(journaled, to: state)
        endChange()
        Log.music.info("Changed a playlist")
        return try readBack(
            change.playlist,
            expected: Expected(
                name: expected.name, description: expected.description, folder: expected.folder,
                entries: expected.entries.filter { !notAdded.contains($0) }),
            catalog: catalog, fields: ["notAdded": ids(notAdded)])
    }

    private static func isSubsequence(_ part: ArraySlice<String>, of whole: [String]) -> Bool {
        var rest = whole[...]
        for song in part {
            guard let index = rest.firstIndex(of: song) else { return false }
            rest = rest[(index + 1)...]
        }
        return true
    }

    private func journal(_ journaled: MusicJournaledChange) throws(Stop) {
        do {
            try changes.begin(journaled)
        } catch {
            throw .unavailable(
                messages.writeFailed("The bridge can't keep its record of Music changes (music-journal.json)."))
        }
    }

    // Answers the songs Music didn't add. Safe to run again: each step moves Music toward the same playlist.
    private func apply(_ journaled: MusicJournaledChange, to state: MusicPlaylistState) throws(Stop) -> [String] {
        let change = journaled.change
        let id = change.playlist
        if let name = change.name, name != state.name { _ = try run(MusicScripts.rename, [id, name]) }
        if let description = change.description, description != state.description {
            _ = try run(MusicScripts.describe, [id, description])
        }
        if case .some(.some(let folder)) = change.folder, folder != state.parent {
            _ = try run(MusicScripts.moveToFolder, [id, folder])
        }
        let removing = change.remove.filter(state.entries.contains)
        if !removing.isEmpty { _ = try run(MusicScripts.removeEntries, [id] + removing) }
        let present = Set(state.entries).subtracting(removing)
        let adding = change.add.filter { !present.contains($0) }
        var notAdded: [String] = []
        if !adding.isEmpty {
            notAdded = try run(MusicScripts.addSongs, [id] + adding).split(whereSeparator: \.isNewline).map(
                String.init)
        }
        guard let order = change.order else { return notAdded }
        guard let now = try playlist(id, after: true) else { throw Stop(.musicOutcomeUnknown) }
        guard now.entries.count == order.count, Set(now.entries) == Set(order) else {
            Log.music.notice("Left a playlist's order alone: it no longer holds exactly the songs to order")
            return notAdded
        }
        let moves = Self.moves(from: now.entries, to: order)
        guard !moves.isEmpty else { return notAdded }
        var progress = journaled
        progress.moving = now.entries
        try journal(progress)
        guard try run(MusicScripts.moveToEnd, [id] + moves.flatMap { [String($0.position), $0.song] }) != "changed"
        else {
            Log.music.error("Stopped reordering a playlist: it changed in Music while the bridge moved its songs")
            throw Stop(.musicOutcomeUnknown)
        }
        return notAdded
    }

    // The 1-based positions to move to the end, one after another, with the song each move takes, to turn
    // `entries` into `order`, two lists of the same distinct songs. The longest start of `order` already in order
    // among `entries` stays.
    static func moves(from entries: [String], to order: [String]) -> [(position: Int, song: String)] {
        var staying = 0
        for song in entries where staying < order.count && song == order[staying] { staying += 1 }
        var list = entries
        var moves: [(position: Int, song: String)] = []
        for song in order[staying...] {
            guard let index = list.firstIndex(of: song) else { continue }
            moves.append((index + 1, song))
            list.remove(at: index)
            list.append(song)
        }
        return moves
    }

    private func delete(_ id: String, etag: String) throws(Stop) -> WriteAnswer {
        try ready()
        guard let state = try playlist(id, after: false) else {
            if (try? deleted.copy(of: id)) != nil { return .ok(["applied": true, "deleted": true]) }
            throw Stop(.notFound("Music has no such playlist. It may have been deleted."))
        }
        let catalog = try catalog()
        let served = try writable(id, state, in: catalog)
        guard served.etag == etag else {
            throw Stop(
                .conflict("The playlist changed since it was read. Nothing was written.", "playlist", served.json))
        }
        do {
            try deleted.keep(
                MusicDeletedPlaylist(
                    id: id, name: state.name, description: state.description, folder: served.folder,
                    entries: state.entries, deleted: now()))
        } catch {
            throw .unavailable(
                messages.writeFailed("The bridge can't keep a copy of the playlist (music-deleted.json)."))
        }
        _ = try run(MusicScripts.delete, [id])
        let gone = try playlist(id, after: true) == nil
        pause(Self.readBackAfter)
        let stillGone = try playlist(id, after: true) == nil
        Log.music.info("Deleted a playlist")
        return .ok(["applied": .bool(gone && stillGone), "deleted": .bool(stillGone)])
    }

    private func restore(_ id: String, request: String) throws(Stop) -> WriteAnswer {
        let copy: MusicDeletedPlaylist?
        do {
            copy = try deleted.copy(of: id)
        } catch {
            throw .unavailable(messages.writeFailed("The bridge can't read its copies of deleted playlists."))
        }
        guard let copy else {
            if let answer = try earlier(request, wanted: nil) { return answer }
            throw Stop(.notFound("The bridge keeps no copy of this playlist. It keeps one for 30 days after a delete."))
        }
        if let answer = try earlier(
            request,
            wanted: Expected(name: copy.name, description: copy.description, folder: copy.folder, entries: copy.entries)
        ) {
            return answer
        }
        if let restored = copy.restoredAs {
            throw Stop(.notFound("The bridge already restored this playlist, as \(restored)."))
        }
        try inLimit(id)
        try ready()
        let catalog = try catalog()
        let folder = copy.folder.flatMap { folders(catalog).contains($0) ? $0 : nil }
        let songs = copy.entries.filter { catalog.library.contains($0) }
        try fits(songs.count + 3)
        let (made, notAdded) = try make(
            request: request, name: copy.name, description: copy.description, folder: folder, songs: songs,
            then: { made in
                var restored = copy
                restored.restoredAs = made
                do {
                    try deleted.keep(restored)
                } catch {
                    Log.music.error("The bridge couldn't mark the copy of a restored playlist")
                }
            })
        let missing = copy.entries.filter { !catalog.library.contains($0) } + notAdded
        let expected = Expected(
            name: copy.name, description: copy.description, folder: folder,
            entries: songs.filter { !notAdded.contains($0) })
        Log.music.info("Restored a playlist")
        return try readBack(
            made, expected: expected, catalog: catalog, made: true, fields: ["made": "new", "notAdded": ids(missing)])
    }

    // The answer to a create or restore whose request the bridge already made a playlist for, from the playlist as
    // Music holds it now compared with what the request asked for.
    private func earlier(_ request: String, wanted: Expected?) throws(Stop) -> WriteAnswer? {
        let recorded: JournalEntry?
        do {
            recorded = try journal.entry(for: request, kind: .playlist)
        } catch {
            throw .unavailable(messages.writeFailed("The bridge can't read its record of creates (journal.json)."))
        }
        guard let recorded else { return nil }
        if !recorded.id.isEmpty {
            try ready()
            guard let state = try playlist(recorded.id, after: false) else {
                return .ok(["id": .string(recorded.id), "made": "deleted", "playlist": .null])
            }
            let catalog = try catalog()
            let present = Set(state.entries)
            let folders = folders(catalog)
            let expected = wanted.map {
                Expected(
                    name: $0.name, description: $0.description,
                    folder: $0.folder.flatMap { folders.contains($0) ? $0 : nil },
                    entries: $0.entries.filter(present.contains))
            }
            return .ok([
                "applied": .bool(expected?.holds(state, folders: folders) == true), "id": .string(recorded.id),
                "made": "earlier", "notAdded": ids(wanted?.entries.filter { !present.contains($0) } ?? []),
                "playlist": served(recorded.id, state, in: catalog).json,
            ])
        }
        if recorded.mayStillShow(at: now()) { throw Stop(.musicOutcomeUnknown) }
        return nil
    }

    // Makes the playlist, then journals the rest as a change, so a later write finishes what a timeout cut short.
    private func make(
        request: String, name: String, description: String, folder: String?, songs: [String],
        then made: (String) -> Void = { _ in }
    ) throws(Stop) -> (id: String, notAdded: [String]) {
        do {
            try journal.record(request, kind: .playlist, identifier: "", at: now())
        } catch {
            throw .unavailable(messages.writeFailed("The bridge can't keep its record of creates (journal.json)."))
        }
        let id: String
        switch access.runScript(MusicScripts.make, [name], MusicScripts.writeTimeout) {
        case .finished(let text) where MusicIdentifier.isValid(text):
            id = text
        case .failed(let number?) where number != AppleEvents.timedOut:
            throw .unavailable(messages.writeFailed("Music didn't make the playlist."))
        default:
            try? journal.recordSaved(request, kind: .playlist, identifier: "", at: now())
            Log.music.error("Making a playlist didn't answer in time")
            throw Stop(.musicOutcomeUnknown)
        }
        do {
            try journal.recordSaved(request, kind: .playlist, identifier: id, at: now())
        } catch {
            Log.music.error("The bridge couldn't record a playlist it made")
        }
        do {
            try limit.add(id)
        } catch {
            Log.music.error("The bridge couldn't add a playlist it made to the owner's limit")
        }
        do throws(Stop) {
            made(id)
            let rest = MusicJournaledChange(
                change: MusicPendingChange(
                    request: request, playlist: id, description: description.isEmpty ? nil : description,
                    folder: folder.map { .some($0) }, add: songs),
                start: MusicPlaylistState(
                    className: "userPlaylist", smart: false, name: name, description: "", parent: nil, entries: []),
                made: true)
            try journal(rest)
            let notAdded = try apply(rest, to: rest.start)
            endChange()
            return (id, notAdded)
        } catch {
            throw Stop(error.answer.status == 504 ? .musicOutcomeUnknown(id: id) : error.answer)
        }
    }

    // MARK: Songs

    private func changeSong(
        _ id: String, etag: String, favorite: Bool?, disliked: Bool?, rating: Int?
    ) throws(Stop) -> WriteAnswer {
        if favorite == true, disliked == true {
            throw .refused(.invalidRequest, "A song can't be both loved and disliked.")
        }
        if let rating, !Self.ratings.contains(rating) {
            throw .refused(.invalidRating, "rating must be 0, 20, 40, 60, 80 or 100.")
        }
        try ready()
        guard let before = try song(id, after: false) else {
            let catalog = try catalog()
            if catalog.items.contains(where: { $0.id == id && $0.kind != nil }) {
                throw .refused(
                    .songNotInLibrary,
                    "The song isn't in the library, so Music keeps no love, dislike or rating for it. Add it to the "
                        + "library in Music first.")
            }
            throw Stop(.notFound("Music has no such song."))
        }
        guard before.etag == etag else {
            throw Stop(
                .conflict("The song changed since it was read. Nothing was written.", "song", before.json(id: id)))
        }
        let wanted = Wanted(favorite: favorite, disliked: disliked, rating: rating)
        guard !wanted.holds(before) else { return .ok(["applied": true, "song": before.json(id: id)]) }
        var pairs: [(String, String)] = []
        if let favorite { pairs.append(("favorited", String(favorite))) }
        if let disliked { pairs.append(("disliked", String(disliked))) }
        if let rating { pairs.append(("rating", String(rating))) }
        _ = try run(MusicScripts.changeSong, [id] + pairs.flatMap { [$0.0, $0.1] })
        let first = try song(id, after: true)
        pause(Self.readBackAfter)
        guard let after = try song(id, after: true) else { throw Stop(.musicOutcomeUnknown) }
        Log.music.info("Changed a song")
        return .ok([
            "applied": .bool(first.map(wanted.holds) == true && wanted.holds(after)), "song": after.json(id: id),
        ])
    }

    private struct Wanted {
        let favorite: Bool?
        let disliked: Bool?
        let rating: Int?

        func holds(_ song: MusicSongState) -> Bool {
            favorite.map { $0 == song.favorite } != false && disliked.map { $0 == song.disliked } != false
                && rating.map { ($0 == 0 ? nil : $0) == song.rating } != false
        }
    }

    // MARK: Checks

    private func ready() throws(Stop) {
        do throws(Unavailable) {
            try reader.ready()
        } catch {
            throw .unavailable(error)
        }
    }

    // Refuses a library that shrank as a library read does, so no write takes its songs for the person's.
    private func catalog() throws(Stop) -> MusicCatalog {
        guard let catalog = access.catalog(false) else { throw .unavailable(messages.musicLoading()) }
        let songs = MusicBaseline.songs(in: catalog)
        do throws(Unavailable) {
            if let largest = try baseline.load(messages), largest.shrank(toSongs: songs) {
                Log.music.error("Refused a write: Music holds \(songs) of the \(largest.songs) songs it held")
                throw messages.musicLibraryShrank()
            }
        } catch {
            throw .unavailable(error)
        }
        return catalog
    }

    private func folders(_ catalog: MusicCatalog) -> Set<String> {
        Set(catalog.playlists.filter { $0.kind == .folder }.map(\.id))
    }

    // The playlist as the library serves it, checked against `globalID` in this read rather than the snapshot. One
    // this read doesn't list is unknown, unless this write made it.
    private func served(
        _ id: String, _ state: MusicPlaylistState, in catalog: MusicCatalog, made: Bool = false
    ) -> MusicPlaylist {
        let items = Dictionary(catalog.items.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let known = catalog.playlists.first { $0.id == id }
        let published: MusicCatalog.Playlist.Published =
            known?.published ?? (made && access.readsPublished() ? .no : .unknown)
        return MusicLibrary.make(
            MusicCatalog.Playlist(
                id: id, name: state.name, kind: known?.kind ?? .regular, parent: state.parent, entries: state.entries,
                published: published),
            columns: MusicColumns.Playlist(
                className: state.className, smart: state.smart, description: state.description),
            folders: folders(catalog), foreign: state.entries.contains { (items[$0] ?? nil) == nil },
            served: nil)
    }

    private func writable(
        _ id: String, _ state: MusicPlaylistState, in catalog: MusicCatalog, made: Bool = false
    ) throws(Stop) -> MusicPlaylist {
        let kind = catalog.playlists.first { $0.id == id }?.kind
        guard kind != .apple, kind != .folder else {
            throw .refused(.readOnlyPlaylist, "Music keeps this playlist itself, so the bridge doesn't change it.")
        }
        let served = served(id, state, in: catalog, made: made)
        switch served.readOnly {
        case nil where kind != nil || made: break
        case "smart":
            throw .refused(.readOnlyPlaylist, "This is a Smart Playlist: Music chooses its songs by its rules.")
        case "apple_music":
            throw .refused(.readOnlyPlaylist, "This playlist comes from Apple Music, which keeps it up to date.")
        case "published":
            throw .refused(
                .readOnlyPlaylist,
                "This playlist is published to Apple Music, shared or collaborative, so a change could reach other "
                    + "people. Change it in Music.")
        default:
            throw .refused(
                .readOnlyPlaylist,
                "The bridge can't tell whether a change to this playlist would reach other people, so it doesn't "
                    + "change it.")
        }
        try inLimit(id)
        return served
    }

    private func inLimit(_ playlist: String) throws(Stop) {
        let allowed: Set<String>?
        do {
            allowed = try limit.lists()
        } catch {
            throw .unavailable(messages.writeFailed(WriteEngine.limitUnreadable))
        }
        if let allowed, !allowed.contains(playlist) {
            let count = outsideLimit.add()
            Log.music.notice("Refused a write outside the owner's limit (\(count) since the bridge started)")
            throw .refused(
                .outsideLimit,
                "The playlist is outside the playlists this plugin may write. Change the limit with apple-bridge limit."
            )
        }
    }

    private func check(name: String) throws(Stop) {
        guard !name.isEmpty, name.count <= Self.maximumName, !name.contains(where: \.isNewline) else {
            throw .refused(.invalidName, "A playlist's name must be one line of 1 to \(Self.maximumName) characters.")
        }
    }

    private func check(description: String) throws(Stop) {
        guard description.count <= Self.maximumDescription else {
            throw .refused(
                .invalidDescription, "A playlist's description may be at most \(Self.maximumDescription) characters.")
        }
    }

    private func folderExists(_ folder: String, in catalog: MusicCatalog) throws(Stop) {
        guard folders(catalog).contains(folder) else {
            throw .refused(.folderNotFound, "Music has no folder with the persistent ID \(folder).")
        }
    }

    private func librarySongs(_ songs: [String], in catalog: MusicCatalog) throws(Stop) {
        let missing = songs.filter { !catalog.library.contains($0) }
        guard let first = missing.first else { return }
        let served = Set(catalog.items.filter { $0.kind != nil }.map(\.id))
        if missing.allSatisfy(served.contains) {
            throw .refused(
                .songNotInLibrary,
                "\(first) isn't in the library. The bridge adds only songs in the library; add it in Music first.")
        }
        let unknown = missing.first { !served.contains($0) } ?? first
        throw .refused(.songNotFound, "Music has no song with the persistent ID \(unknown).")
    }

    private func fits(_ events: Int) throws(Stop) {
        guard events <= Self.maximumEvents else {
            throw .refused(
                .tooManyChanges,
                "The change needs \(events) steps in Music, more than the \(Self.maximumEvents) that fit the write "
                    + "deadline. Send it in smaller changes.")
        }
    }

    // MARK: Music

    private func run(_ script: MusicScript, _ arguments: [String]) throws(Stop) -> String {
        guard case .finished(let text) = access.runScript(script, arguments, MusicScripts.writeTimeout) else {
            Log.music.error("A script for Music failed or timed out")
            throw Stop(.musicOutcomeUnknown)
        }
        return text
    }

    // `after`: a read after a write, whose failure leaves the outcome unknown.
    private func playlist(_ id: String, after: Bool) throws(Stop) -> MusicPlaylistState? {
        try fetch(MusicScripts.playlist, id, after: after, MusicPlaylistState.parse)
    }

    private func song(_ id: String, after: Bool) throws(Stop) -> MusicSongState? {
        try fetch(MusicScripts.song, id, after: after, MusicSongState.parse)
    }

    private func fetch<Value>(
        _ script: MusicScript, _ id: String, after: Bool, _ parse: (String) -> Value??
    ) throws(Stop) -> Value? {
        let text: String
        do throws(Unavailable) {
            text = try reader.read(script, [id])
        } catch {
            throw Stop(after ? .musicOutcomeUnknown : .unavailable(error))
        }
        guard let value = parse(text) else {
            throw Stop(after ? .musicOutcomeUnknown : .unavailable(messages.musicBusy()))
        }
        return value
    }

    private struct Expected {
        let name: String
        let description: String
        let folder: String?
        let entries: [String]

        func holds(_ state: MusicPlaylistState, folders: Set<String>) -> Bool {
            state.name == name && state.description == description
                && state.parent.flatMap { folders.contains($0) ? $0 : nil } == folder && state.entries == entries
        }
    }

    // Reads the playlist at once and again a moment later, and answers it as Music holds it then.
    private func readBack(
        _ id: String, expected: Expected, catalog: MusicCatalog, made: Bool = false, fields: [String: JSONValue]
    ) throws(Stop) -> WriteAnswer {
        let folders = folders(catalog)
        let first = try playlist(id, after: true)
        pause(Self.readBackAfter)
        guard let after = try playlist(id, after: true) else { throw Stop(.musicOutcomeUnknown) }
        var answer = fields
        answer["applied"] = .bool(
            first.map { expected.holds($0, folders: folders) } == true && expected.holds(after, folders: folders))
        answer["id"] = .string(id)
        answer["playlist"] = served(id, after, in: catalog, made: made).json
        return .ok(answer)
    }

    private func ids(_ songs: [String]) -> JSONValue {
        .array(songs.map { .string($0) })
    }
}
