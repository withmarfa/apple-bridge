import AppleBridgeControl
import Foundation

// Runs every Music write through the engine's checks on a playlist and a folder the test makes, and deletes them
// after. Its own write limit holds only the playlists it made, so no write of the test can reach another playlist.
// The one song change is set back after.
struct MusicSelfTest {
    static let namePrefix = "Apple Bridge self-test"
    static let musicStart: Duration = .seconds(20)

    let engine: MusicWriteEngine
    private let mark = String(UUID().uuidString.prefix(6))
    private var checks: [SelfTestReport.Check] = []
    private var made: [String] = []
    private var folder: String?

    init(engine base: MusicWriteEngine) {
        engine = MusicWriteEngine(
            reader: base.reader, limit: OwnListsLimit(), journal: MemoryJournal(), changes: MemoryChangeJournal(),
            deleted: MemoryDeletedStore(), baseline: base.baseline, approval: base.approval, now: base.now,
            pause: base.pause,
            changed: base.changed)
    }

    mutating func run(request: String) -> SelfTestReport {
        Log.music.info("Music self-test started")
        defer { Log.music.info("Music self-test finished") }
        if let songs = prepare() {
            runSteps(songs)
            changeSong(songs[0])
        }
        cleanUp()
        return SelfTestReport(
            request: request, passed: !checks.isEmpty && checks.allSatisfy(\.passed), checks: checks,
            system: AvailabilityMessages.systemVersion, finishedAt: Date())
    }

    private var access: MusicAccess { engine.access }

    // Three songs of the library to work with.
    private mutating func prepare() -> [String]? {
        if !access.isRunning() {
            access.launch()
            let started = wait(for: Self.musicStart) { access.isRunning() }
            record("Open Music in the background", started, "")
            guard started else { return nil }
        }
        let automation = access.control(ask: true)
        guard automation == .granted else {
            record("The bridge may control Music", false, automation.rawValue)
            return nil
        }
        guard let catalog = access.catalog(false) else {
            record("Read the library", false, "")
            return nil
        }
        let songs = catalog.items.filter { $0.kind == .song && catalog.library.contains($0.id) }.map(\.id).sorted()
        guard songs.count >= 3 else {
            record("The library holds three songs", false, "\(songs.count)")
            return nil
        }
        guard
            case .finished(let id) = access.runScript(
                MusicScripts.makeFolder, [name("folder")], MusicScripts.writeTimeout),
            MusicIdentifier.isValid(id)
        else {
            record("Make a folder", false, "")
            return nil
        }
        folder = id
        record("Make a folder", true, "")
        return Array(songs.prefix(3))
    }

    private mutating func runSteps(_ songs: [String]) {
        let (a, b, c) = (songs[0], songs[1], songs[2])
        let create = MusicWriteCommand.create(
            request: "selftest-create", name: name("playlist"), description: "", folder: nil, songs: [a, b])
        let created = engine.perform(create)
        guard var playlist = playlist(in: created), let id = playlist["id"]?.string else {
            record("Create a playlist", false, describe(created))
            return
        }
        made.append(id)
        record(
            "Create a playlist with two songs",
            created.body.object?["made"]?.string == "new" && entries(playlist) == [a, b] && applied(created),
            describe(created))
        let again = engine.perform(create)
        record(
            "The same create again makes nothing",
            again.body.object?["made"]?.string == "earlier" && self.playlist(in: again)?["id"]?.string == id,
            describe(again))
        let staleEtag = etag(playlist)
        let renamed = name("renamed")

        let steps: [(String, (String) -> MusicPendingChange, [String], String?)] = [
            ("Add a song", { _ in .init(request: "selftest-add", playlist: id, add: [c]) }, [a, b, c], nil),
            ("Reorder", { _ in .init(request: "selftest-order", playlist: id, order: [c, a, b]) }, [c, a, b], nil),
            (
                "Rename and describe",
                { _ in
                    .init(
                        request: "selftest-rename", playlist: id, name: renamed,
                        description: "Made by apple-bridge test music.")
                }, [c, a, b], nil
            ),
            (
                "Move into a folder",
                { folder in .init(request: "selftest-folder", playlist: id, folder: .some(folder)) },
                [c, a, b], folder
            ),
            ("Remove a song", { _ in .init(request: "selftest-remove", playlist: id, remove: [a]) }, [c, b], folder),
        ]
        for (step, change, wanted, inFolder) in steps {
            let answer = engine.perform(.change(change(folder ?? ""), etag: etag(playlist)))
            guard let changed = self.playlist(in: answer) else {
                record(step, false, describe(answer))
                continue
            }
            playlist = changed
            record(
                step, applied(answer) && entries(changed) == wanted && changed["folder"]?.string == inFolder,
                describe(answer))
        }

        let top = engine.perform(
            .change(.init(request: "selftest-top", playlist: id, folder: .some(nil)), etag: etag(playlist)))
        record("A move out of the folder is refused", code(top) == "cannot_leave_folder", describe(top))
        let stale = engine.perform(.change(.init(request: "selftest-stale", playlist: id, add: [a]), etag: staleEtag))
        record("A stale etag is refused", stale.status == 409, describe(stale))
        let mismatch = engine.perform(
            .change(.init(request: "selftest-mismatch", playlist: id, order: [b]), etag: etag(playlist)))
        record("An order that leaves out a song is refused", code(mismatch) == "order_mismatch", describe(mismatch))
        if let other = otherPlaylist() {
            let refused = engine.perform(
                .change(.init(request: "selftest-outside", playlist: other, add: [a]), etag: "x"))
            record(
                "A playlist outside the limit is refused",
                code(refused) == "outside_limit" || code(refused) == "read_only_playlist", describe(refused))
        }

        let deleted = engine.perform(.delete(request: "selftest-delete", id: id, etag: etag(playlist)))
        record("Delete the playlist", deleted.body.object?["deleted"] == true && applied(deleted), describe(deleted))
        let restored = engine.perform(.restore(request: "selftest-restore", id: id))
        guard let back = self.playlist(in: restored), let newID = back["id"]?.string else {
            record("Restore the playlist", false, describe(restored))
            return
        }
        made.append(newID)
        record(
            "Restore the playlist from the bridge's copy",
            newID != id && entries(back) == [c, b] && applied(restored), describe(restored))
        let deletedAgain = engine.perform(.delete(request: "selftest-delete-restored", id: newID, etag: etag(back)))
        record("Delete the restored playlist", deletedAgain.body.object?["deleted"] == true, describe(deletedAgain))
    }

    // Changes one song's rating and sets it back.
    private mutating func changeSong(_ id: String) {
        guard case .finished(let text) = access.runScript(MusicScripts.song, [id], MusicScripts.readTimeout),
            case .some(.some(let before)) = MusicSongState.parse(text)
        else {
            record("Read a song", false, "")
            return
        }
        let rating = before.rating == 60 ? 80 : 60
        let changed = engine.perform(
            .changeSong(
                request: "selftest-song", id: id, etag: before.etag, favorite: nil, disliked: nil, rating: rating))
        let after = changed.body.object?["song"]
        record(
            "Rate a song", applied(changed) && after?.object?["rating"] == .integer(Int64(rating)), describe(changed))
        let back = engine.perform(
            .changeSong(
                request: "selftest-song-back", id: id, etag: after?.object?["etag"]?.string ?? "", favorite: nil,
                disliked: nil, rating: before.rating ?? 0))
        record(
            "Set the song's rating back",
            back.status == 200
                && back.body.object?["song"]?.object?["rating"]
                    == (before.rating.map { .integer(Int64($0)) } ?? .null),
            describe(back))
    }

    // Deletes only what this run made, found in Music by the run's own name prefix, so a playlist whose create
    // lost its answer goes too.
    private mutating func cleanUp() {
        let ours = name("")
        var left = 0
        if let found = playlists(named: ours) {
            for id in found where id != folder {
                if access.runScript(MusicScripts.delete, [id], MusicScripts.writeTimeout) != .finished("") { left += 1 }
            }
        } else {
            left += 1
        }
        if let folder {
            let fresh = access.catalog(false)
            let holds = fresh?.playlists.contains { $0.parent == folder } ?? true
            let named = fresh?.playlists.first { $0.id == folder }?.name.hasPrefix(ours) == true
            if holds || !named
                || access.runScript(MusicScripts.deleteFolder, [folder], MusicScripts.writeTimeout) != .finished("")
            {
                left += 1
            }
        }
        record("Delete the test's playlists and folder", left == 0, left == 0 ? "" : "\(left) left")
    }

    private func playlists(named prefix: String) -> [String]? {
        guard
            case .finished(let text) = access.runScript(MusicScripts.playlistsNamed, [prefix], MusicScripts.readTimeout)
        else { return nil }
        let ids = text.split(whereSeparator: \.isNewline).map(String.init)
        return ids.allSatisfy(MusicIdentifier.isValid) ? ids : nil
    }

    // MARK: Helpers

    private func name(_ part: String) -> String {
        "\(Self.namePrefix) \(mark) \(part)"
    }

    private func otherPlaylist() -> String? {
        access.catalog(false)?.playlists.first { $0.kind == .regular && !made.contains($0.id) }?.id
    }

    private func wait(for limit: Duration, until done: () -> Bool) -> Bool {
        let end = ContinuousClock.now + limit
        while !done() {
            guard ContinuousClock.now < end else { return false }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return true
    }

    private func playlist(in answer: WriteAnswer) -> [String: JSONValue]? {
        answer.body.object?["playlist"]?.object
    }

    private func entries(_ playlist: [String: JSONValue]) -> [String] {
        MusicColumns.strings(playlist["entries"]) ?? []
    }

    private func etag(_ playlist: [String: JSONValue]) -> String {
        playlist["etag"]?.string ?? ""
    }

    private func applied(_ answer: WriteAnswer) -> Bool {
        answer.status == 200 && answer.body.object?["applied"] == true
    }

    private func code(_ answer: WriteAnswer) -> String? {
        answer.body.object?["code"]?.string
    }

    private func describe(_ answer: WriteAnswer) -> String {
        let body = answer.body.object
        let parts = [body?["error"]?.string, body?["code"]?.string, body?["reason"]?.string].compactMap(\.self)
        return "\(answer.status)\(parts.isEmpty ? "" : " " + parts.joined(separator: " "))"
    }

    private mutating func record(_ name: String, _ passed: Bool, _ detail: String) {
        checks.append(SelfTestReport.Check(name: name, passed: passed, detail: detail))
    }
}
