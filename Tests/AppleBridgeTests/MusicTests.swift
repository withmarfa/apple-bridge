import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

private struct MusicPage: Decodable {
    let account: String
    let folders: [MusicFolder]
    let playlists: [MusicPlaylist]
    let albums: [MusicAlbum]
    let songs: [MusicSong]
    let next: String?
    let revision: String
}

private final class Clock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: TimeInterval(BridgeCoreTests.now)))

    var now: Date { time.withLock { $0 } }

    func advance(_ seconds: TimeInterval) {
        time.withLock { $0.addTimeInterval(seconds) }
    }
}

// A library of five songs, an album of three, two of the person's playlists (one in a folder, holding a song outside
// the library and an item that isn't music), a Smart Playlist and an Apple Music playlist.
private struct MusicBench {
    let temporary: TemporaryFolder
    let home: BridgeHome
    let music = FakeMusic()
    let clock = Clock()
    let musicKey: BridgeKey
    let notesKey: BridgeKey
    let messages = AvailabilityMessages(programName: "Test Bridge")

    let songs: [String]
    let outside: String
    let foreign: String
    let mine: String
    let other: String
    let smart: String
    let apple: String
    let folder: String

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        let approvals = Approvals(home: home)
        musicKey = try approvals.approve(.appleMusic)
        notesKey = try approvals.approve(.appleNotes)
        songs = [
            music.song(1, album: 1, track: 2, artwork: true), music.song(2, album: 1, track: 1),
            music.song(3, album: 1, track: 3), music.song(4, album: 2), music.song(5, album: 3),
        ]
        outside = music.song(6, album: 4, inLibrary: false)
        foreign = music.song(7, album: 5, inLibrary: false)
        let podcast = music.song(8, album: 6, kind: nil)
        folder = music.folder(1)
        mine = music.playlist(1, entries: [songs[0], songs[1], songs[2]])
        other = music.playlist(2, entries: [songs[3], outside, podcast], parent: folder)
        smart = music.playlist(3, entries: [songs[4]], smart: true)
        apple = music.playlist(4, entries: [foreign], className: "subscriptionPlaylist")
        music.playlist(5, entries: [songs[0]], special: true)
    }

    func engine(limit: (any WriteLimit)? = nil, changes: (any MusicChangeJournal)? = nil) -> MusicWriteEngine {
        MusicWriteEngine(
            reader: MusicReader(access: music.access, messages: messages, allowed: { true }),
            limit: limit ?? PluginWriteLimit(limits: WriteLimits(home: home), plugin: .appleMusic),
            journal: WriteJournal(home: home), changes: changes ?? MusicChangeFile(home: home),
            deleted: MusicDeletedFile(home: home, now: { [clock] in clock.now }),
            baseline: MusicBaselineFile(home: home), approval: WriteApproval { true },
            now: { [clock] in clock.now },
            pause: { [clock] in clock.advance($0) })
    }

    func service(limits: LibraryService.Limits = .init()) -> MusicService {
        MusicService(
            reader: MusicReader(access: music.access, messages: messages, allowed: { true }),
            pending: MusicChangeFile(home: home),
            baseline: MusicBaselineFile(home: home), now: { [clock] in clock.now }, limits: limits)
    }

    func core(limits: LibraryService.Limits = .init()) throws -> BridgeCore {
        let service = service(limits: limits)
        var engine = engine()
        engine.changed = { service.libraryChanged() }
        return BridgeCore(
            approvals: ApprovalsCache(approvals: Approvals(home: home)),
            reminders: .fixture(try temporary.folder("Stores")),
            notes: NotesReader(folder: try temporary.folder("No Notes"), messages: messages, allowed: { true }),
            voiceMemos: VoiceMemosReader(
                folder: try temporary.folder("No Voice Memos"), messages: messages, allowed: { true }),
            messages: messages,
            music: MusicDoor(
                service: service, engine: engine,
                queue: WriteQueue(label: "test.music", deadline: BridgeProtocol.musicWriteDeadline)),
            now: { [clock] in clock.now })
    }

    func send(
        _ target: String, _ core: BridgeCore, method: String = "GET", body: JSONValue? = nil,
        plugin: BridgePlugin = .appleMusic
    ) async -> BridgeAnswer {
        let key = plugin == .appleMusic ? musicKey : notesKey
        let data = body.map { (try? Answer.encoder().encode($0)) ?? Data() } ?? Data()
        let signed = Signed(
            plugin: plugin.rawValue, key: key, method: method, target: target,
            timestamp: Int64(clock.now.timeIntervalSince1970), body: data)
        return await core.answer(method: method, target: target, authorization: [signed.authorization], body: data)
    }

    func everyPage(_ core: BridgeCore) async throws -> [MusicPage] {
        var answer = await send("/v1/music/library", core)
        var pages: [MusicPage] = []
        while true {
            try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
            pages.append(try JSONDecoder().decode(MusicPage.self, from: answer.body))
            guard let next = pages[pages.count - 1].next else { return pages }
            try #require(pages.count < 50)
            answer = await send("/v1/music/library?page=\(next)", core)
        }
    }

    func playlist(_ id: String, _ core: BridgeCore) async throws -> MusicPlaylist {
        try #require(try await everyPage(core).flatMap(\.playlists).first { $0.id == id })
    }

    // Journals `change` as the bridge does before its first step, from the playlist as the fake holds it now.
    func begin(_ change: MusicPendingChange) throws {
        let held = try #require(music.playlistNamed(change.playlist))
        try MusicChangeFile(home: home).begin(
            MusicJournaledChange(
                change: change,
                start: MusicPlaylistState(
                    className: held.className, smart: held.smart, name: held.name, description: held.description,
                    parent: held.parent, entries: held.entries)))
    }

    func song(_ id: String, _ core: BridgeCore) async throws -> MusicSong {
        try #require(try await everyPage(core).flatMap(\.songs).first { $0.id == id })
    }
}

private func body(_ answer: BridgeAnswer) -> [String: JSONValue] {
    (try? JSONDecoder().decode(JSONValue.self, from: answer.body))?.object ?? [:]
}

private func refusal(_ answer: BridgeAnswer) -> String? {
    body(answer)["code"]?.string
}

private func error(_ answer: BridgeAnswer) -> ErrorReply? {
    try? JSONDecoder().decode(ErrorReply.self, from: answer.body)
}

@Suite struct MusicLibraryTests {
    @Test func theLibraryHoldsThePersonsPlaylistsAndTheirSongs() async throws {
        let bench = try MusicBench()
        let core = try bench.core()

        let pages = try await bench.everyPage(core)

        #expect(pages.count == 1)
        let page = pages[0]
        #expect(page.account == MusicAccess.accountKey("1234567890") && !page.account.contains("1234567890"))
        #expect(page.folders.map(\.id) == [bench.folder])
        let playlists = Dictionary(uniqueKeysWithValues: page.playlists.map { ($0.id, $0) })
        #expect(Set(playlists.keys) == [bench.mine, bench.other, bench.smart, bench.apple])
        #expect(playlists[bench.mine]?.entries == Array(bench.songs.prefix(3)))
        #expect(playlists[bench.mine]?.readOnly == nil && playlists[bench.mine]?.kind == "playlist")
        #expect(playlists[bench.other]?.folder == bench.folder && playlists[bench.other]?.readOnly == "unknown")
        #expect(playlists[bench.smart]?.readOnly == "smart" && playlists[bench.smart]?.kind == "smart")
        #expect(playlists[bench.apple]?.readOnly == "apple_music" && playlists[bench.apple]?.entries == [])
        // The count holds what the library doesn't serve: a podcast, and a song only in an Apple Music playlist.
        #expect(playlists[bench.other]?.entries.count == 2 && playlists[bench.other]?.songCount == 3)
        #expect(playlists[bench.apple]?.songCount == 1)
        // A song only in the person's own playlist is served; one only in an Apple Music playlist isn't.
        #expect(Set(page.songs.map(\.id)) == Set(bench.songs + [bench.outside]))
        let outside = try #require(page.songs.first { $0.id == bench.outside })
        #expect(!outside.inLibrary && outside.favorite == nil && outside.rating == nil)
        #expect(page.albums.map(\.id).count == 4)
        let album = try #require(page.albums.first { $0.title == "Album 1" })
        #expect(album.artwork == nil, "a song reports artwork that loads no image")
        let json = String(decoding: await bench.send("/v1/music/library", core).body, as: UTF8.self)
        #expect(json.hasPrefix(#"{"account":"#) && json.contains(#""next":null"#))
    }

    @Test func aPlaylistKeepsASongItHoldsTwice() async throws {
        let bench = try MusicBench()
        let twice = bench.music.playlist(9, entries: [bench.songs[0], bench.songs[1], bench.songs[0]])

        let playlist = try await bench.playlist(twice, try bench.core())

        #expect(playlist.entries == [bench.songs[0], bench.songs[1], bench.songs[0]])
    }

    @Test func aPublishedPlaylistOrAnUnknownOneIsReadOnly() async throws {
        let bench = try MusicBench()
        let published = bench.music.playlist(9, entries: [bench.songs[0]], published: .yes)
        #expect(try await bench.playlist(published, try bench.core()).readOnly == "published")

        bench.music.change { $0.readsPublished = false }

        #expect(try await bench.playlist(bench.mine, try bench.core()).readOnly == "unknown")
    }

    @Test func theLibraryIsServedInPagesOfOneSnapshot() async throws {
        let bench = try MusicBench()
        for number in 10..<60 { bench.music.song(number, album: number) }
        let core = try bench.core(limits: LibraryService.Limits(pageBytes: 2048))

        let pages = try await bench.everyPage(core)

        #expect(pages.count > 3)
        #expect(Set(pages.map(\.revision)).count == 1)
        #expect(pages.flatMap(\.songs).count == 55 + 1)
        #expect(Set(pages.flatMap(\.songs).map(\.id)).count == 56)
        #expect(pages.flatMap(\.playlists).count == 4)
        #expect(pages.dropLast().allSatisfy { $0.next != nil })
    }

    @Test func anExpiredSnapshotIsRefused() async throws {
        let bench = try MusicBench()
        for number in 10..<60 { bench.music.song(number, album: number) }
        let core = try bench.core(limits: LibraryService.Limits(pageBytes: 2048))
        let first = try JSONDecoder().decode(
            MusicPage.self, from: await bench.send("/v1/music/library", core).body)
        let next = try #require(first.next)

        bench.clock.advance(121)
        let answer = await bench.send("/v1/music/library?page=\(next)", core)

        #expect(answer.status == 409 && error(answer)?.error == "snapshot_expired")
    }

    @Test func theRevisionIsKeptUntilMusicAnnouncesAChange() async throws {
        let bench = try MusicBench()
        let service = bench.service()
        let first = try await service.revision()
        bench.music.clearCalls()

        #expect(try await service.revision() == first)
        #expect(bench.music.calls.isEmpty)

        bench.music.song(40)
        #expect(try await service.revision() == first, "a change Music didn't announce waits for the full pass")
        service.libraryChanged()
        let changed = try await service.revision()
        #expect(changed != first)
        #expect(bench.music.calls.count == 1)
    }

    @Test func aFullPassReadsTheLibraryAgain() async throws {
        let bench = try MusicBench()
        let service = bench.service()
        let first = try await service.revision()
        bench.music.song(40)

        bench.clock.advance(MusicService.fullPass + 1)

        #expect(try await service.revision() != first)
    }

    @Test func theRevisionFollowsTheBridgesOwnWrites() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = body(await bench.send("/v1/music/revision", core))["revision"]
        let playlist = try await bench.playlist(bench.mine, core)

        _ = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(playlist.etag), "name": "Renamed"])

        let after = body(await bench.send("/v1/music/revision", core))["revision"]
        #expect(before != nil && after != nil && before != after)
    }

    @Test func anAlbumDescribesItsArtworkBySizeAndHash() async throws {
        let bench = try MusicBench()
        let picture = Data([1, 2, 3, 4])
        bench.music.change { $0.setArtwork(bench.songs[0], picture, modified: bench.clock.now) }
        let core = try bench.core()

        let page = try await bench.everyPage(core)[0]

        let album = try #require(page.albums.first { $0.title == "Album 1" })
        #expect(album.artwork == NotesFiles.Description(size: 4, sha256: BridgeSignature.sha256Hex(picture)))
        #expect(page.albums.filter { $0.artwork == nil }.count == 3)
        let json = String(decoding: await bench.send("/v1/music/library", core).body, as: UTF8.self)
        #expect(json.contains(#""artwork":{"sha256":"\#(BridgeSignature.sha256Hex(picture))","size":4}"#))
        #expect(json.contains(#""artwork":null"#) && !json.contains("artworkSong"))
    }

    @Test func anAlbumTakesTheFirstSongWhoseArtworkLoads() async throws {
        let bench = try MusicBench()
        let picture = Data([5, 6])
        bench.music.change { music in
            music.setArtwork(bench.songs[1], nil, modified: bench.clock.now)
            music.setArtwork(bench.songs[0], picture, modified: bench.clock.now)
        }

        let page = try await bench.everyPage(try bench.core())[0]

        let album = try #require(page.albums.first { $0.title == "Album 1" })
        #expect(album.artwork?.sha256 == BridgeSignature.sha256Hex(picture))
    }

    @Test func theRevisionMovesWhenArtworkChanges() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.setArtwork(bench.songs[0], Data([1]), modified: bench.clock.now) }
        let service = bench.service()
        let first = try await service.revision()

        bench.clock.advance(1)
        bench.music.change { $0.setArtwork(bench.songs[0], Data([2]), modified: bench.clock.now) }
        service.libraryChanged()

        #expect(try await service.revision() != first)
    }

    @Test func artworkIsHashedAgainOnlyInItsShareOfReads() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.setArtwork(bench.songs[0], Data([1]), modified: bench.clock.now) }
        let service = bench.service()
        let first = try await service.revision()

        for _ in 1..<MusicService.artworkSample {
            bench.clock.advance(MusicService.fullPass + 1)
            #expect(try await service.revision() == first)
        }

        #expect(bench.music.artworkLoads == 2, "once at the first read and once in its share of the next reads")
    }

    @Test func artworkThatFailsToLoadKeepsItsLastDescription() async throws {
        let bench = try MusicBench()
        let picture = Data([1, 2, 3])
        let modified = bench.clock.now
        bench.music.change { $0.setArtwork(bench.songs[0], picture, modified: modified) }
        let service = bench.service()
        let first = try await service.revision()

        bench.clock.advance(MusicService.fullPass + 1)
        bench.music.change { $0.setArtwork(bench.songs[0], nil, modified: modified) }
        #expect(try await service.revision() == first, "iTunesLibrary loads no image now and then")

        bench.music.change { $0.setArtwork(bench.songs[0], nil, modified: modified.addingTimeInterval(1)) }
        service.libraryChanged()
        #expect(try await service.revision() != first)
    }

    @Test func artworkIsServedInRangesAsFilesAre() async throws {
        let bench = try MusicBench()
        let picture = Data(0..<10)
        bench.music.change { $0.setArtwork(bench.songs[0], picture, modified: bench.clock.now) }
        let core = try bench.core()
        let albums = try await bench.everyPage(core)[0].albums
        let album = try #require(albums.first { $0.artwork != nil }).id
        let none = try #require(albums.first { $0.artwork == nil }).id
        func get(_ query: String, _ id: String = album) async -> BridgeAnswer {
            await bench.send("/v1/music/artwork/\(id)\(query)", core)
        }

        let start = await get("?offset=0&length=4")
        #expect(start.status == 200 && start.body == picture.prefix(4))
        #expect(start.contentType == "application/octet-stream")
        let end = await get("?offset=8&length=100")
        #expect(end.status == 200 && end.body == picture.suffix(2))
        let empty = await get("?offset=10&length=1")
        #expect(empty.status == 200 && empty.body.isEmpty)
        for query in [
            "?offset=11&length=1", "?offset=0&length=0", "?offset=0&length=\(NotesFiles.maximumRange + 1)",
            "?length=4", "?offset=-1&length=4", "?offset=0x1&length=4", "",
        ] {
            let answer = await get(query)
            #expect(answer.status == 422 && error(answer)?.error == "invalid_request", "\(query)")
        }
        for id in [none, FakeMusic.id(0xDEAD)] {
            let answer = await get("?offset=0&length=4", id)
            #expect(answer.status == 404 && error(answer)?.error == "not_found")
        }
        let route = await get("?offset=0&length=4", "not-an-id")
        #expect(route.status == 404 && String(decoding: route.body, as: UTF8.self).contains("no such route"))
    }

    @Test func aMusicThatIsSignedOutIsUnavailableNotEmpty() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.account = nil }

        let answer = await bench.send("/v1/music/library", try bench.core())

        #expect(answer.status == 503 && error(answer)?.reason == "music_signed_out")
    }

    @Test func aClosedMusicIsOpenedAndTheCallerToldToRetry() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.running = false }

        let answer = await bench.send("/v1/music/library", try bench.core())

        #expect(answer.status == 503 && error(answer)?.reason == "music_starting")
        #expect(body(answer)["retry"] == true)
        #expect(bench.music.launches == 1)
        #expect(bench.music.calls.isEmpty)
    }

    @Test func refusedAutomationIsUnavailableAndSendsNoScript() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.automation = .notDetermined }

        let answer = await bench.send("/v1/music/library", try bench.core())

        #expect(answer.status == 503 && error(answer)?.reason == "music_automation")
        #expect(bench.music.calls.isEmpty)
    }

    @Test func aScriptThatTimesOutIsBusy() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.scriptOutcome = .timedOut }

        let answer = await bench.send("/v1/music/library", try bench.core())

        #expect(answer.status == 503 && error(answer)?.reason == "music_busy" && body(answer)["retry"] == true)
    }

    @Test func aLibraryStillLoadingIsUnavailable() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.catalogReadable = false }

        let answer = await bench.send("/v1/music/library", try bench.core())

        #expect(answer.status == 503 && error(answer)?.reason == "store_busy")
    }

    @Test func aPlayMovesNoRevisionButShowsInTheNextRead() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = body(await bench.send("/v1/music/revision", core))["revision"]

        bench.music.change { $0.setPlayed(bench.songs[0], count: 9, at: bench.clock.now) }
        core.music?.service.libraryChanged()

        #expect(body(await bench.send("/v1/music/revision", core))["revision"] == before)
        let song = try await bench.song(bench.songs[0], core)
        #expect(song.playCount == 9 && song.skipCount == 9 && song.lastPlayed != nil)
    }

    @Test func aSmartPlaylistsSongsMoveNoRevisionButShowInTheNextRead() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = body(await bench.send("/v1/music/revision", core))["revision"]
        let (a, e) = (bench.songs[0], bench.songs[4])

        bench.music.change { music in
            if let index = music.playlistIndex(bench.smart) { music.setEntries(index, [a, e]) }
        }
        core.music?.service.libraryChanged()

        #expect(body(await bench.send("/v1/music/revision", core))["revision"] == before)
        #expect(try await bench.playlist(bench.smart, core).entries == [a, e])
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.setEntries(index, [a]) }
        }
        core.music?.service.libraryChanged()
        #expect(body(await bench.send("/v1/music/revision", core))["revision"] != before, "a playlist's songs do")
    }

    @Test func publishedIsReadOnlyFromAnIdentifierOnMacOS27() {
        #expect(SystemMusicCatalog.published("pl.u-1234", readable: true) == .yes)
        #expect(SystemMusicCatalog.published("", readable: true) == .no)
        #expect(SystemMusicCatalog.published(nil, readable: true) == .no)
        #expect(SystemMusicCatalog.published(NSNumber(value: 1), readable: true) == .unknown)
        #expect(SystemMusicCatalog.published(NSNull(), readable: true) == .unknown)
        #expect(SystemMusicCatalog.published("pl.u-1234", readable: false) == .unknown)
        #expect(SystemMusicCatalog.readsPublished(major: 27, responds: true))
        #expect(!SystemMusicCatalog.readsPublished(major: 27, responds: false))
        #expect(!SystemMusicCatalog.readsPublished(major: 28, responds: true))
        #expect(!SystemMusicCatalog.readsPublished(major: 26, responds: true))
    }

    @Test func aLibraryThatShrankIsRefusedUntilTheOwnerAcceptsIt() async throws {
        let bench = try MusicBench()
        let many = (0..<600).map { bench.music.song(0x20000 + $0, album: 7) }
        let core = try bench.core()
        #expect(await bench.send("/v1/music/revision", core).status == 200)
        #expect(
            try FileManager.default.attributesOfItem(atPath: bench.home.musicBaselineFile.path)[.posixPermissions]
                as? Int == 0o600)

        bench.music.change { music in for song in many.dropFirst(100) { music.removeFromLibrary(song) } }
        core.music?.service.libraryChanged()
        let shrank = await bench.send("/v1/music/library", core)

        #expect(shrank.status == 503 && error(shrank)?.reason == "music_library_shrank")
        #expect(
            body(shrank)["retry"] == false
                && body(shrank)["message"]?.string?.contains("apple-bridge accept music") == true)
        try MusicBaseline.forget(in: bench.home)
        #expect(await bench.send("/v1/music/library", core).status == 200)
    }

    @Test func aLibraryWhoseCloudSongsWentIsRefused() async throws {
        let bench = try MusicBench()
        let many = (0..<600).map { bench.music.song(0x20000 + $0, album: 7) }
        let core = try bench.core()
        #expect(await bench.send("/v1/music/revision", core).status == 200)

        bench.music.change { music in for song in many { music.setCloudStatus(song, "not uploaded") } }
        core.music?.service.libraryChanged()
        let shrank = await bench.send("/v1/music/revision", core)

        #expect(shrank.status == 503 && error(shrank)?.reason == "music_library_shrank")
    }

    @Test func aLibraryIsMeasuredAgainstTheLargestItHeld() async throws {
        let bench = try MusicBench()
        let many = (0..<600).map { bench.music.song(0x20000 + $0, album: 7) }
        let core = try bench.core()
        #expect(await bench.send("/v1/music/revision", core).status == 200)

        bench.music.change { music in for song in many.prefix(300) { music.removeFromLibrary(song) } }
        core.music?.service.libraryChanged()

        #expect(await bench.send("/v1/music/revision", core).status == 200, "less than half went")
        #expect(try MusicBaselineFile(home: bench.home).load()?.songs == 605)
        bench.music.change { music in for song in many.dropFirst(300).prefix(200) { music.removeFromLibrary(song) } }
        core.music?.service.libraryChanged()
        let shrank = await bench.send("/v1/music/revision", core)
        #expect(shrank.status == 503 && error(shrank)?.reason == "music_library_shrank", "500 of 605 went in all")
        try MusicBaseline.forget(in: bench.home)
        #expect(await bench.send("/v1/music/revision", core).status == 200)
        #expect(try MusicBaselineFile(home: bench.home).load()?.songs == 105)
    }

    @Test func aWriteIsRefusedWhileTheLibraryHasShrunk() async throws {
        let bench = try MusicBench()
        let many = (0..<600).map { bench.music.song(0x20000 + $0, album: 7) }
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        let deleted = await bench.send(
            "/v1/music/playlists/\(bench.mine)/delete", core, method: "POST",
            body: ["request": "d1", "etag": .string(before.etag)])
        #expect(deleted.status == 200)

        bench.music.change { music in
            for song in many.dropFirst(50) + bench.songs.dropFirst() { music.removeFromLibrary(song) }
        }
        bench.music.clearCalls()
        let restored = await bench.send(
            "/v1/music/playlists/\(bench.mine)/restore", core, method: "POST", body: ["request": "x1"])
        let created = await bench.send(
            "/v1/music/playlists", core, method: "POST",
            body: ["request": "c1", "name": "New", "songs": [.string(bench.songs[0])]])

        for answer in [restored, created] {
            #expect(answer.status == 503 && error(answer)?.reason == "music_library_shrank")
        }
        let copies = MusicDeletedFile(home: bench.home, now: { [clock = bench.clock] in clock.now })
        #expect(bench.music.writeCalls.isEmpty)
        #expect(try copies.copy(of: bench.mine) != nil && copies.copy(of: bench.mine)?.restoredAs == nil)
        try MusicBaseline.forget(in: bench.home)
        let accepted = await bench.send(
            "/v1/music/playlists/\(bench.mine)/restore", core, method: "POST", body: ["request": "x1"])
        #expect(accepted.status == 200, "the songs were removed on purpose")
        #expect(try copies.copy(of: bench.mine)?.restoredAs == body(accepted)["id"]?.string)
    }

    @Test func anotherAppsPluginIsRefused() async throws {
        let bench = try MusicBench()

        let answer = await bench.send("/v1/music/library", try bench.core(), plugin: .appleNotes)

        #expect(answer.status == 403 && error(answer)?.error == "wrong_app")
    }

    @Test func statusReportsMusicsPermissionAndCapabilities() async throws {
        let bench = try MusicBench()
        let core = try bench.core()

        let status = try JSONDecoder().decode(
            AppStatus.self, from: await bench.send("/v1/status", core).body)

        #expect(status.app == .music && status.available)
        #expect(status.permissions.automation == .granted && status.permissions.fullDiskAccess == nil)
        #expect(status.capabilities == ["published": true, "write": true])
        #expect(status.droppedChanges == [])
        #expect(status.writeLimit?.readable == true && status.writeLimit?.playlists == nil)

        bench.music.change {
            $0.automation = .denied
            $0.readsPublished = false
        }
        let refused = try JSONDecoder().decode(
            AppStatus.self, from: await bench.send("/v1/status", core).body)
        #expect(refused.capabilities == ["published": false, "write": false])
        #expect(refused.permissions.automation == .denied)
    }
}

@Suite struct MusicWriteTests {
    // MARK: Playlist changes

    @Test func aChangeAddsRemovesReordersAndRenames() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        let (a, b, c, d) = (bench.songs[0], bench.songs[1], bench.songs[2], bench.songs[3])

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: [
                "request": "r1", "etag": .string(before.etag), "name": "New name", "description": "Words",
                "folder": .string(bench.folder), "remove": [.string(b)], "add": [.string(d)],
                "order": [.string(d), .string(c), .string(a)],
            ])

        #expect(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        #expect(body(answer)["applied"] == true && body(answer)["notAdded"] == [])
        let held = try #require(bench.music.playlistNamed(bench.mine))
        #expect(held.entries == [d, c, a] && held.name == "New name" && held.description == "Words")
        #expect(held.parent == bench.folder)
        let served = try await bench.playlist(bench.mine, core)
        #expect(body(answer)["playlist"]?.object?["etag"]?.string == served.etag)
        #expect(served.entries == [d, c, a])
    }

    @Test func aMoveOutOfAFolderIsRefusedAndNothingIsWritten() async throws {
        let bench = try MusicBench()
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.setParent(index, bench.folder) }
        }
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        #expect(before.folder == bench.folder)

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "folder": .null, "name": "Renamed"])

        #expect(answer.status == 422 && refusal(answer) == "cannot_leave_folder")
        #expect(bench.music.writeCalls.isEmpty)
        #expect(bench.music.playlistNamed(bench.mine)?.parent == bench.folder)
    }

    @Test func aMoveToTheTopOfAPlaylistAlreadyThereChangesNothing() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "folder": .null])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func removingASongRemovesEveryCopy() async throws {
        let bench = try MusicBench()
        let (a, b) = (bench.songs[0], bench.songs[1])
        let twice = bench.music.playlist(9, entries: [a, b, a, b, a])
        let core = try bench.core()
        let before = try await bench.playlist(twice, core)

        let answer = await bench.send(
            "/v1/music/playlists/\(twice)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "remove": [.string(a)]])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        #expect(bench.music.entries(twice) == [b, b])
    }

    @Test func aPlaylistWithASongTwiceIsNotReordered() async throws {
        let bench = try MusicBench()
        let (a, b) = (bench.songs[0], bench.songs[1])
        let twice = bench.music.playlist(9, entries: [a, b, a])
        let core = try bench.core()
        let before = try await bench.playlist(twice, core)
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(twice)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "order": [.string(b), .string(a)]])

        #expect(answer.status == 422 && refusal(answer) == "duplicate_songs")
        #expect(bench.music.writeCalls.isEmpty)
        #expect(bench.music.entries(twice) == [a, b, a])
    }

    @Test func anOrderThatLeavesOutASongIsRefused() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "order": [.string(bench.songs[0])]])

        #expect(answer.status == 422 && refusal(answer) == "order_mismatch")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func aStaleEtagIsAConflictAndWritesNothing() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.setName(index, "Changed in Music") }
        }
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "add": [.string(bench.songs[4])]])

        #expect(answer.status == 409 && error(answer)?.error == "conflict")
        #expect(body(answer)["playlist"]?.object?["name"] == "Changed in Music")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func aChangeThatChangesNothingWritesNothing() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: [
                "request": "r1", "etag": .string(before.etag), "name": .string(before.name),
                "add": [.string(bench.songs[0])], "order": .array(before.entries.map(JSONValue.string)),
            ])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func readOnlyPlaylistsAreRefusedAndNeverWritten() async throws {
        let bench = try MusicBench()
        let published = bench.music.playlist(9, entries: [bench.songs[0]], published: .yes)
        let core = try bench.core()
        let pages = try await bench.everyPage(core)
        let etags = Dictionary(uniqueKeysWithValues: pages.flatMap(\.playlists).map { ($0.id, $0.etag) })
        bench.music.clearCalls()

        for id in [bench.smart, bench.apple, published, bench.other] {
            let answer = await bench.send(
                "/v1/music/playlists/\(id)/change", core, method: "POST",
                body: ["request": .string("r-\(id)"), "etag": .string(etags[id] ?? ""), "name": "x"])
            #expect(answer.status == 422 && refusal(answer) == "read_only_playlist", "\(id)")
            let deleted = await bench.send(
                "/v1/music/playlists/\(id)/delete", core, method: "POST",
                body: ["request": .string("d-\(id)"), "etag": .string(etags[id] ?? "")])
            #expect(deleted.status == 422 && refusal(deleted) == "read_only_playlist", "\(id)")
        }
        let folder = await bench.send(
            "/v1/music/playlists/\(bench.folder)/change", core, method: "POST",
            body: ["request": "r-folder", "etag": "x", "name": "x"])
        #expect(folder.status == 422 && refusal(folder) == "read_only_playlist")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func everyPlaylistIsReadOnlyWhenMacOSCantTellPublishedOnesApart() async throws {
        let bench = try MusicBench()
        bench.music.change { $0.readsPublished = false }
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "name": "x"])

        #expect(answer.status == 422 && refusal(answer) == "read_only_playlist")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func aPlaylistOutsideTheLimitIsRefused() async throws {
        let bench = try MusicBench()
        try WriteLimits(home: bench.home).set([FakeMusic.id(0xBEEF)], for: .appleMusic)
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "name": "x"])

        #expect(answer.status == 422 && refusal(answer) == "outside_limit")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func onlySongsInTheLibraryAreAdded() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)

        let outside = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "add": [.string(bench.outside)]])
        let unknown = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r2", "etag": .string(before.etag), "add": [.string(FakeMusic.id(0xDEAD))]])

        #expect(outside.status == 422 && refusal(outside) == "song_not_in_library")
        #expect(unknown.status == 422 && refusal(unknown) == "song_not_found")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func aChangeTooLargeForTheDeadlineIsRefused() async throws {
        let bench = try MusicBench()
        let many = (0..<(MusicWriteEngine.maximumEvents + 1)).map { bench.music.song(0x10000 + $0, album: 9) }
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.clearCalls()

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "add": .array(many.map(JSONValue.string))])

        #expect(answer.status == 422 && refusal(answer) == "too_many_changes")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func badRequestsAreRefused() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let etag = try await bench.playlist(bench.mine, core).etag
        let target = "/v1/music/playlists/\(bench.mine)/change"
        let a = JSONValue.string(bench.songs[0])

        let cases: [(JSONValue, String)] = [
            (["request": "r1", "etag": .string(etag), "add": [a, a]], "invalid_request"),
            (["request": "r2", "etag": .string(etag), "add": [a], "remove": [a]], "invalid_request"),
            (["request": "r3", "etag": .string(etag), "add": ["lowercase0000000"]], "invalid_request"),
            (["request": "r4", "etag": .string(etag), "name": ""], "invalid_name"),
            (["request": "r5", "etag": .string(etag), "name": "Two\nlines"], "invalid_name"),
            (["request": "r6", "etag": .string(etag), "folder": .string(FakeMusic.id(0xDEAD))], "folder_not_found"),
            (["request": "r7", "etag": .string(etag), "colour": "red"], "invalid_request"),
        ]
        for (request, expected) in cases {
            let answer = await bench.send(target, core, method: "POST", body: request)
            #expect(answer.status == 422 && refusal(answer) == expected, "\(request)")
        }
        #expect(await bench.send(target, core).status == 405)
        #expect(await bench.send("/v1/music/playlists/\(bench.mine)/rename", core, method: "POST").status == 404)
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func movesKeepTheLongestStartAlreadyInOrder() {
        func positions(_ entries: [String], _ order: [String]) -> [Int] {
            MusicWriteEngine.moves(from: entries, to: order).map(\.position)
        }
        #expect(positions(["a", "b", "c"], ["a", "b", "c"]) == [])
        #expect(positions(["a", "b", "c"], ["a", "c", "b"]) == [2])
        #expect(positions(["a", "b", "c", "d"], ["d", "c", "b", "a"]) == [3, 2, 1])
        #expect(positions(["b", "a", "c"], ["a", "b", "c"]) == [1, 2])
        for _ in 0..<200 {
            let order = ["a", "b", "c", "d", "e", "f"].shuffled()
            let entries = order.shuffled()
            var list = entries
            for move in MusicWriteEngine.moves(from: entries, to: order) {
                #expect(list[move.position - 1] == move.song)
                list.append(list.remove(at: move.position - 1))
            }
            #expect(list == order, "\(entries) to \(order)")
        }
    }

    @Test func musicUndoingAChangeIsReportedNotApplied() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        bench.music.change { music in
            music.afterWrite = {
                if let index = music.playlistIndex(bench.mine) { music.setName(index, before.name) }
            }
        }

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "name": "Renamed"])

        #expect(answer.status == 200 && body(answer)["applied"] == false)
        #expect(body(answer)["playlist"]?.object?["name"]?.string == before.name)
    }

    @Test func aRemovalTakesTheSongNotThePositionItHadAtTheStart() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        let (a, b, c, d) = (bench.songs[0], bench.songs[1], bench.songs[2], bench.songs[3])
        bench.music.change { music in
            music.beforeWrite = { script in
                guard script == MusicScripts.removeEntries, let index = music.playlistIndex(bench.mine) else { return }
                music.setEntries(index, [d, a, b, c])
            }
        }

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "name": "Renamed", "remove": [.string(b)]])

        #expect(answer.status == 200)
        #expect(bench.music.entries(bench.mine) == [d, a, c])
    }

    @Test func aReorderThatMeetsAnEditInMusicStopsAndDropsTheChange() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        let (a, b, c, d) = (bench.songs[0], bench.songs[1], bench.songs[2], bench.songs[3])
        bench.music.change { music in
            music.beforeWrite = { script in
                guard script == MusicScripts.moveToEnd, let index = music.playlistIndex(bench.mine) else { return }
                music.setEntries(index, [d, a, b, c])
                music.beforeWrite = { _ in }
            }
        }

        let answer = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(before.etag), "order": [.string(c), .string(b), .string(a)]])

        #expect(answer.status == 504 && error(answer)?.error == "outcome_unknown")
        #expect(bench.music.entries(bench.mine) == [d, a, b, c])
        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r1")

        #expect(bench.engine().recover())
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
        #expect(bench.music.entries(bench.mine) == [d, a, b, c], "the edit made in Music stays")
    }

    @Test func aChangeIsOnItsWayOnlyThroughItsOwnSteps() {
        let start = MusicPlaylistState(
            className: "userPlaylist", smart: false, name: "Old", description: "", parent: nil,
            entries: ["a", "b", "c", "x"])
        let journaled = MusicJournaledChange(
            change: MusicPendingChange(
                request: "r1", playlist: "P", name: "New", remove: ["x"], add: ["d", "e"],
                order: ["e", "d", "c", "b", "a"]),
            start: start)
        func state(_ entries: [String], name: String = "New") -> MusicPlaylistState {
            MusicPlaylistState(
                className: "userPlaylist", smart: false, name: name, description: "", parent: nil, entries: entries)
        }
        var reached = [["a", "b", "c", "x"], ["a", "b", "c"], ["a", "b", "c", "d"], ["a", "b", "c", "e"]]
        var list = ["a", "b", "c", "d", "e"]
        reached.append(list)
        for move in MusicWriteEngine.moves(from: list, to: journaled.change.order ?? []) {
            list.append(list.remove(at: move.position - 1))
            reached.append(list)
        }
        for entries in reached {
            #expect(MusicWriteEngine.isOnItsWay(state(entries), journaled), "\(entries)")
            #expect(MusicWriteEngine.isOnItsWay(state(entries, name: "Old"), journaled), "\(entries)")
        }
        #expect(!MusicWriteEngine.isOnItsWay(state(["a", "b", "c", "x"], name: "Other"), journaled))
        for entries in [["b", "a", "c", "x"], ["a", "b", "c", "x", "y"], ["a", "c"], ["c", "a", "b", "d", "e"]] {
            #expect(!MusicWriteEngine.isOnItsWay(state(entries), journaled), "\(entries)")
        }
    }

    @Test func movesCutShortAreOnTheirWayFromWhereTheyStarted() {
        let order = ["d", "c", "b", "a"]
        var journaled = MusicJournaledChange(
            change: MusicPendingChange(request: "r1", playlist: "P", order: order),
            start: MusicPlaylistState(
                className: "userPlaylist", smart: false, name: "N", description: "", parent: nil,
                entries: ["a", "b", "c", "d"]))
        // A first run moved d and c, then a second run started from there.
        journaled.moving = ["a", "b", "d", "c"]
        var list = journaled.moving ?? []
        for move in MusicWriteEngine.moves(from: list, to: order) {
            list.append(list.remove(at: move.position - 1))
            #expect(
                MusicWriteEngine.isOnItsWay(
                    MusicPlaylistState(
                        className: "userPlaylist", smart: false, name: "N", description: "", parent: nil, entries: list),
                    journaled), "\(list)")
        }
        #expect(list == order)
    }

    @Test func aMoveIntoAFolderBesideItsOwnIsAnEditInMusic() {
        let journaled = MusicJournaledChange(
            change: MusicPendingChange(request: "r1", playlist: "P", folder: .some("F")),
            start: MusicPlaylistState(
                className: "userPlaylist", smart: false, name: "N", description: "", parent: nil, entries: []))
        func state(_ parent: String?) -> MusicPlaylistState {
            MusicPlaylistState(
                className: "userPlaylist", smart: false, name: "N", description: "", parent: parent, entries: [])
        }

        #expect(MusicWriteEngine.isOnItsWay(state(nil), journaled))
        #expect(MusicWriteEngine.isOnItsWay(state("F"), journaled))
        #expect(!MusicWriteEngine.isOnItsWay(state("G"), journaled))
    }

    // MARK: An unfinished change

    @Test func aChangeWhoseAnswerIsLostIsFinishedBeforeAnythingElse() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let before = try await bench.playlist(bench.mine, core)
        let (a, b, c, e) = (bench.songs[0], bench.songs[1], bench.songs[2], bench.songs[4])
        bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }

        let lost = await bench.send(
            "/v1/music/playlists/\(bench.mine)/change", core, method: "POST",
            body: [
                "request": "r1", "etag": .string(before.etag), "remove": [.string(a)], "add": [.string(e)],
                "order": [.string(e), .string(c), .string(b)],
            ])
        #expect(lost.status == 504 && error(lost)?.error == "outcome_unknown")
        #expect(bench.music.entries(bench.mine) == [b, c])
        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r1")
        #expect(
            try FileManager.default.attributesOfItem(atPath: bench.home.musicJournalFile.path)[.posixPermissions]
                as? Int == 0o600)

        let writing = await bench.send("/v1/music/revision", core)
        #expect(writing.status == 503 && error(writing)?.reason == "music_writing" && body(writing)["retry"] == true)

        // The read that found the change starts finishing it on the write queue.
        for _ in 0..<400 where (try? MusicChangeFile(home: bench.home).pending()) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
        #expect(bench.music.entries(bench.mine) == [e, c, b])
        #expect(await bench.send("/v1/music/revision", core).status == 200)
    }

    @Test func aPendingChangeIsFinishedByTheNextWrite() async throws {
        let bench = try MusicBench()
        let (a, d) = (bench.songs[0], bench.songs[3])
        try bench.begin(
            MusicPendingChange(request: "r0", playlist: bench.mine, add: [d]))
        let engine = bench.engine()

        let answer = engine.perform(
            .changeSong(
                request: "s1", id: a, etag: MusicSong.etag(favorite: false, disliked: false, rating: nil),
                favorite: true, disliked: nil, rating: nil))

        #expect(answer.status == 200)
        #expect(bench.music.entries(bench.mine)?.last == d)
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aPendingChangeStaysWhenFinishingItTimesOut() async throws {
        let bench = try MusicBench()
        let d = bench.songs[3]
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [d]))
        bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }
        let core = try bench.core()

        let answer = await bench.send(
            "/v1/music/songs/\(bench.songs[0])/change", core, method: "POST",
            body: [
                "request": "s1", "etag": .string(MusicSong.etag(favorite: false, disliked: false, rating: nil)),
                "favorite": true,
            ])

        #expect(answer.status == 503 && error(answer)?.reason == "music_writing" && body(answer)["retry"] == true)
        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r0")
        #expect(bench.engine().recover())
        #expect(bench.music.entries(bench.mine)?.last == d)
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aPendingChangeToAPlaylistEditedInMusicIsDroppedAndReported() async throws {
        let bench = try MusicBench()
        let (a, b, c, d) = (bench.songs[0], bench.songs[1], bench.songs[2], bench.songs[3])
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, name: "Renamed", add: [d]))
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.setEntries(index, [c, a, b]) }
        }
        bench.music.clearCalls()
        let core = try bench.core()

        _ = await bench.send("/v1/music/revision", core)
        for _ in 0..<400 where (try? MusicChangeFile(home: bench.home).pending()) != nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
        #expect(bench.music.writeCalls.isEmpty)
        #expect(
            bench.music.entries(bench.mine) == [c, a, b] && bench.music.playlistNamed(bench.mine)?.name != "Renamed")
        let status = try JSONDecoder().decode(AppStatus.self, from: await bench.send("/v1/status", core).body)
        #expect(status.droppedChanges?.map(\.request) == ["r0"])
        #expect(status.droppedChanges?.first?.reason == .changedInMusic)
        #expect(status.droppedChanges?.first?.playlist == bench.mine)
    }

    @Test func aPendingChangeToADeletedPlaylistIsDropped() throws {
        let bench = try MusicBench()
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.removePlaylist(index) }
        }
        let engine = bench.engine()

        #expect(engine.recover())

        #expect(engine.dropped.value.map(\.reason) == [.deleted])
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aPendingChangeToAPlaylistNowReadOnlyIsDropped() throws {
        let bench = try MusicBench()
        try bench.begin(
            MusicPendingChange(request: "r0", playlist: bench.smart, add: [bench.songs[3]]))
        let engine = bench.engine()
        bench.music.clearCalls()

        #expect(engine.recover())

        #expect(bench.music.writeCalls.isEmpty)
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aPendingChangeWaitsWhileMusicIsClosed() throws {
        let bench = try MusicBench()
        try bench.begin(
            MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        bench.music.change { $0.running = false }

        #expect(!bench.engine().recover())

        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r0")
    }

    @Test func aPendingChangeIntoAFolderMusicNoLongerHoldsIsDropped() throws {
        let bench = try MusicBench()
        let gone = bench.music.folder(2)
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, name: "Renamed", folder: .some(gone)))
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.setName(index, "Renamed") }
            if let index = music.playlistIndex(gone) { music.removePlaylist(index) }
        }
        bench.music.clearCalls()
        let engine = bench.engine()

        #expect(engine.recover())

        #expect(engine.dropped.value.map(\.reason) == [.refused])
        #expect(bench.music.writeCalls.isEmpty)
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aCreateCutShortIntoAFolderMusicNoLongerHoldsIsDropped() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        bench.music.change { $0.failNext = (MusicScripts.moveToFolder, .timedOut) }
        let lost = await bench.send(
            "/v1/music/playlists", core, method: "POST",
            body: ["request": "c1", "name": "New", "folder": .string(bench.folder), "songs": [.string(bench.songs[0])]])
        let id = try #require(body(lost)["id"]?.string)
        #expect(lost.status == 504)
        bench.music.change { music in
            if let index = music.playlistIndex(bench.folder) { music.removePlaylist(index) }
        }
        bench.music.clearCalls()
        let engine = bench.engine()

        #expect(engine.recover())

        #expect(engine.dropped.value.map(\.reason) == [.refused] && engine.dropped.value.first?.playlist == id)
        #expect(bench.music.writeCalls.isEmpty && bench.music.entries(id) == [])
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
    }

    @Test func aPendingChangeThatKeepsFailingIsDroppedAfterThreeTries() throws {
        let bench = try MusicBench()
        let d = bench.songs[3]
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [d]))
        let engine = bench.engine()

        for attempt in 1...3 {
            bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }
            #expect(engine.recover() == (attempt == 3), "attempt \(attempt)")
            bench.clock.advance(MusicWriteEngine.attemptSpacing)
        }

        #expect(engine.dropped.value.map(\.reason.rawValue) == ["failed"])
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
        #expect(bench.music.entries(bench.mine)?.contains(d) == false)
    }

    @Test func failuresInQuickSuccessionCountAsOneTry() throws {
        let bench = try MusicBench()
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        let engine = bench.engine()

        for _ in 1...3 {
            bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }
            #expect(!engine.recover())
            bench.clock.advance(60)
        }

        #expect(try MusicChangeFile(home: bench.home).pending()?.attempts == 1)
        #expect(engine.dropped.value.isEmpty)
    }

    @Test func aBusyOrStartingMusicCountsNoTry() throws {
        let bench = try MusicBench()
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        let engine = bench.engine()

        for _ in 1...3 {
            bench.music.change { $0.scriptOutcome = .timedOut }
            #expect(!engine.recover())
            bench.music.change { music in
                music.scriptOutcome = nil
                music.running = false
            }
            #expect(!engine.recover())
            bench.music.change { $0.running = true }
            bench.clock.advance(MusicWriteEngine.attemptSpacing)
        }

        #expect(try MusicChangeFile(home: bench.home).pending()?.attempts == 0)
        #expect(engine.dropped.value.isEmpty)
    }

    @Test func aPendingChangeIsKeptWhileTheLibraryHasShrunk() async throws {
        let bench = try MusicBench()
        let many = (0..<600).map { bench.music.song(0x20000 + $0, album: 7) }
        let core = try bench.core()
        #expect(await bench.send("/v1/music/revision", core).status == 200)
        try bench.begin(MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        bench.music.change { music in
            if let index = music.playlistIndex(bench.mine) { music.removePlaylist(index) }
            for song in many + bench.songs.dropFirst() { music.removeFromLibrary(song) }
        }
        let engine = bench.engine()

        #expect(!engine.recover())

        #expect(engine.dropped.value.isEmpty)
        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r0")
    }

    // MARK: Create, delete and restore

    @Test func aCreateMakesThePlaylistOnceAndJoinsTheLimit() async throws {
        let bench = try MusicBench()
        try WriteLimits(home: bench.home).set([bench.mine], for: .appleMusic)
        let core = try bench.core()
        let request: JSONValue = [
            "request": "c1", "name": "Made in Marfa", "description": "Words", "folder": .string(bench.folder),
            "songs": [.string(bench.songs[1]), .string(bench.songs[0])],
        ]

        let made = await bench.send("/v1/music/playlists", core, method: "POST", body: request)
        let again = await bench.send("/v1/music/playlists", core, method: "POST", body: request)

        #expect(made.status == 200 && body(made)["made"] == "new" && body(made)["applied"] == true)
        let id = try #require(body(made)["id"]?.string)
        #expect(body(again)["made"] == "earlier" && body(again)["id"]?.string == id)
        #expect(bench.music.writeCalls.filter { $0.script == MusicScripts.make }.count == 1)
        let held = try #require(bench.music.playlistNamed(id))
        #expect(held.entries == [bench.songs[1], bench.songs[0]] && held.parent == bench.folder)
        #expect(held.description == "Words")
        #expect(try WriteLimits(home: bench.home).lists(for: .appleMusic) == [bench.mine, id])
        let served = try await bench.playlist(id, core)
        #expect(served.readOnly == nil && served.published == false)
    }

    @Test func aCreateCutShortIsFinishedByItsRetry() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let (a, b) = (bench.songs[0], bench.songs[1])
        bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }
        let request: JSONValue = [
            "request": "c1", "name": "Made in Marfa", "description": "Words", "songs": [.string(b), .string(a)],
        ]

        let lost = await bench.send("/v1/music/playlists", core, method: "POST", body: request)
        let id = try #require(body(lost)["id"]?.string)
        #expect(lost.status == 504 && bench.music.entries(id) == [])
        #expect(try MusicChangeFile(home: bench.home).pending()?.made == true)
        let retried = await bench.send("/v1/music/playlists", core, method: "POST", body: request)

        #expect(retried.status == 200 && body(retried)["made"] == "earlier" && body(retried)["id"]?.string == id)
        #expect(body(retried)["applied"] == true && body(retried)["notAdded"] == [])
        #expect(bench.music.entries(id) == [b, a] && bench.music.playlistNamed(id)?.description == "Words")
    }

    @Test func aRetriedCreateSaysWhatTheRequestLacks() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let (a, b) = (bench.songs[0], bench.songs[1])
        bench.music.change { $0.failNext = (MusicScripts.addSongs, .timedOut) }
        let request: JSONValue = ["request": "c1", "name": "Made in Marfa", "songs": [.string(b), .string(a)]]
        let lost = await bench.send("/v1/music/playlists", core, method: "POST", body: request)
        let id = try #require(body(lost)["id"]?.string)
        bench.music.change { music in
            if let index = music.playlistIndex(id) { music.setName(index, "Renamed in Music") }
        }

        let retried = await bench.send("/v1/music/playlists", core, method: "POST", body: request)

        #expect(retried.status == 200 && body(retried)["made"] == "earlier")
        #expect(body(retried)["applied"] == false && body(retried)["notAdded"] == [.string(b), .string(a)])
        #expect(bench.music.entries(id) == [])
    }

    @Test func aPlaylistITunesLibraryDoesntListIsServedOnlyToTheWriteThatMadeIt() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        bench.music.change { $0.listsNew = false }

        let made = await bench.send(
            "/v1/music/playlists", core, method: "POST", body: ["request": "c1", "name": "Made in Marfa"])

        #expect(made.status == 200 && body(made)["applied"] == true)
        #expect(body(made)["playlist"]?.object?["readOnly"] == .null)
        let id = try #require(body(made)["id"]?.string)
        let etag = try #require(body(made)["playlist"]?.object?["etag"]?.string)
        let changed = await bench.send(
            "/v1/music/playlists/\(id)/change", core, method: "POST",
            body: ["request": "r1", "etag": .string(etag), "name": "x"])
        #expect(changed.status == 422 && refusal(changed) == "read_only_playlist")
    }

    @Test func aCreateWhoseAnswerIsLostIsNotMadeAgain() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        bench.music.change { $0.failNext = (MusicScripts.make, .timedOut) }
        let request: JSONValue = ["request": "c1", "name": "Made in Marfa"]

        let lost = await bench.send("/v1/music/playlists", core, method: "POST", body: request)
        let retried = await bench.send("/v1/music/playlists", core, method: "POST", body: request)

        #expect(lost.status == 504 && retried.status == 504)
        #expect(bench.music.writeCalls.filter { $0.script == MusicScripts.make }.count == 1)
    }

    @Test func aDeleteKeepsACopyThatARestoreMakesAgain() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let (a, b, c) = (bench.songs[0], bench.songs[1], bench.songs[2])
        let before = try await bench.playlist(bench.mine, core)

        let deleted = await bench.send(
            "/v1/music/playlists/\(bench.mine)/delete", core, method: "POST",
            body: ["request": "d1", "etag": .string(before.etag)])
        #expect(deleted.status == 200 && body(deleted)["deleted"] == true && body(deleted)["applied"] == true)
        #expect(bench.music.playlistNamed(bench.mine) == nil)
        #expect(
            try FileManager.default.attributesOfItem(atPath: bench.home.musicDeletedFile.path)[.posixPermissions]
                as? Int == 0o600)
        let again = await bench.send(
            "/v1/music/playlists/\(bench.mine)/delete", core, method: "POST",
            body: ["request": "d1", "etag": .string(before.etag)])
        #expect(again.status == 200 && body(again)["deleted"] == true)

        bench.music.change { music in music.removeFromLibrary(c) }
        let restored = await bench.send(
            "/v1/music/playlists/\(bench.mine)/restore", core, method: "POST", body: ["request": "x1"])

        #expect(restored.status == 200, "\(String(decoding: restored.body, as: UTF8.self))")
        let id = try #require(body(restored)["id"]?.string)
        #expect(id != bench.mine && body(restored)["made"] == "new")
        #expect(body(restored)["notAdded"] == [.string(c)])
        #expect(bench.music.playlistNamed(id)?.entries == [a, b])
        #expect(bench.music.playlistNamed(id)?.name == before.name)

        let twice = await bench.send(
            "/v1/music/playlists/\(bench.mine)/restore", core, method: "POST", body: ["request": "x1"])
        #expect(body(twice)["id"]?.string == id && body(twice)["made"] == "earlier")
        #expect(body(twice)["applied"] == true && body(twice)["notAdded"] == [.string(c)])
        let none = await bench.send(
            "/v1/music/playlists/\(bench.mine)/restore", core, method: "POST", body: ["request": "x2"])
        #expect(none.status == 404)
    }

    @Test func aDeletedCopyIsKeptThirtyDays() throws {
        let bench = try MusicBench()
        let store = MusicDeletedFile(home: bench.home, now: { [clock = bench.clock] in clock.now })
        try store.keep(
            MusicDeletedPlaylist(
                id: bench.mine, name: "x", description: "", folder: nil, entries: [], deleted: bench.clock.now))

        bench.clock.advance(29 * 24 * 60 * 60)
        #expect(try store.copy(of: bench.mine) != nil)
        bench.clock.advance(2 * 24 * 60 * 60)
        #expect(try store.copy(of: bench.mine) == nil)
    }

    // MARK: Songs

    @Test func aSongIsLovedRatedAndAnsweredAsMusicHoldsIt() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let a = bench.songs[0]
        bench.music.change { $0.setSong(a, disliked: true) }
        let before = try await bench.song(a, core)
        #expect(before.disliked == true && before.rating == nil)

        let answer = await bench.send(
            "/v1/music/songs/\(a)/change", core, method: "POST",
            body: ["request": "s1", "etag": .string(before.etag), "favorite": true, "rating": 80])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        let song = try #require(body(answer)["song"]?.object)
        #expect(song["favorite"] == true && song["disliked"] == false && song["rating"] == 80)
        let calls = bench.music.writeCalls.filter { $0.script == MusicScripts.changeSong }
        #expect(calls.map(\.arguments) == [[a, "favorited", "true", "rating", "80"]])
        let after = try await bench.song(a, core)
        #expect(after.etag == song["etag"]?.string && after.favorite == true && after.rating == 80)
    }

    @Test func aLovedSongIsDisliked() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let a = bench.songs[0]
        let loved = await bench.send(
            "/v1/music/songs/\(a)/change", core, method: "POST",
            body: ["request": "s1", "etag": .string(try await bench.song(a, core).etag), "favorite": true])
        #expect(body(loved)["song"]?.object?["favorite"] == true)

        let answer = await bench.send(
            "/v1/music/songs/\(a)/change", core, method: "POST",
            body: [
                "request": "s2", "etag": .string(try await bench.song(a, core).etag), "favorite": false,
                "disliked": true,
            ])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        let song = try #require(body(answer)["song"]?.object)
        #expect(song["favorite"] == false && song["disliked"] == true)
    }

    @Test func aSongChangeChecksItsEtagAndValues() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let a = bench.songs[0]
        let etag = try await bench.song(a, core).etag
        let target = "/v1/music/songs/\(a)/change"

        let stale = await bench.send(
            target, core, method: "POST", body: ["request": "s1", "etag": "stale", "favorite": true])
        let rating = await bench.send(
            target, core, method: "POST", body: ["request": "s2", "etag": .string(etag), "rating": 50])
        let both = await bench.send(
            target, core, method: "POST",
            body: ["request": "s3", "etag": .string(etag), "favorite": true, "disliked": true])
        let outside = await bench.send(
            "/v1/music/songs/\(bench.outside)/change", core, method: "POST",
            body: ["request": "s4", "etag": .string(etag), "favorite": true])

        #expect(stale.status == 409 && error(stale)?.error == "conflict")
        #expect(rating.status == 422 && refusal(rating) == "invalid_rating")
        #expect(both.status == 422 && refusal(both) == "invalid_request")
        #expect(outside.status == 422 && refusal(outside) == "song_not_in_library")
        #expect(bench.music.writeCalls.isEmpty)
    }

    @Test func aRatingOfZeroClearsIt() async throws {
        let bench = try MusicBench()
        let core = try bench.core()
        let a = bench.songs[0]
        bench.music.change { $0.setSong(a, rating: 60) }
        let before = try await bench.song(a, core)
        #expect(before.rating == 60)

        let answer = await bench.send(
            "/v1/music/songs/\(a)/change", core, method: "POST",
            body: ["request": "s1", "etag": .string(before.etag), "rating": 0])

        #expect(answer.status == 200 && body(answer)["applied"] == true)
        #expect(body(answer)["song"]?.object?["rating"] == .null)
    }

    // MARK: Self-test

    @Test func theSelfTestPassesAndLeavesNothingBehind() throws {
        let bench = try MusicBench()
        let before = bench.music.locked { bench.music.playlists.map(\.id) }
        let rating = bench.music.locked { bench.music.songs[bench.songs[0]]?.rating }
        var test = MusicSelfTest(engine: bench.engine())

        let report = test.run(request: "t1")

        #expect(report.passed, "\(report.checks.filter { !$0.passed }.map { "\($0.name) \($0.detail)" })")
        #expect(report.checks.count > 10)
        #expect(bench.music.locked { bench.music.playlists.map(\.id) } == before)
        #expect(bench.music.locked { bench.music.songs[bench.songs[0]]?.rating } == rating)
        #expect(!FileManager.default.fileExists(atPath: bench.home.musicDeletedFile.path))
        #expect(!FileManager.default.fileExists(atPath: bench.home.musicJournalFile.path))
        // Every write went to a playlist or folder the test made, or to the one song it set back.
        let writes = bench.music.writeCalls.filter {
            $0.script != MusicScripts.make && $0.script != MusicScripts.makeFolder
        }
        #expect(!writes.isEmpty && writes.allSatisfy { !before.contains($0.arguments[0]) })
        #expect(
            writes.filter { $0.script == MusicScripts.changeSong }.allSatisfy { $0.arguments[0] == bench.songs[0] })
    }

    @Test func theSelfTestDeletesAPlaylistWhoseCreateLostItsAnswer() throws {
        let bench = try MusicBench()
        let before = bench.music.locked { bench.music.playlists.map(\.id) }
        bench.music.change { $0.failAfterApplying = (MusicScripts.make, .timedOut) }
        var test = MusicSelfTest(engine: bench.engine())

        let report = test.run(request: "t1")

        #expect(bench.music.writeCalls.contains { $0.script == MusicScripts.make })
        #expect(report.checks.first { $0.name == "Create a playlist" }?.passed == false)
        #expect(
            report.checks.last?.name == "Delete the test's playlists and folder" && report.checks.last?.passed == true)
        #expect(bench.music.locked { bench.music.playlists.map(\.id) } == before)
    }

    @Test func theSelfTestFailsWhenItCannotFindWhatItMade() throws {
        let bench = try MusicBench()
        bench.music.change { $0.failNext = (MusicScripts.playlistsNamed, .timedOut) }
        var test = MusicSelfTest(engine: bench.engine())

        let report = test.run(request: "t1")

        #expect(report.checks.last?.passed == false && report.checks.last?.detail == "1 left")
    }
}

@Suite struct MusicServerTests {
    @Test func aRunningBridgeFinishesAChangeWatchesTheLibraryAndOpensMusic() async throws {
        let bench = try MusicBench()
        try bench.begin(
            MusicPendingChange(request: "r0", playlist: bench.mine, add: [bench.songs[3]]))
        bench.music.change { $0.running = false }
        let stores = try bench.temporary.folder("Stores")
        let bridge = try await RunningBridge.start(
            BridgeConfiguration(
                home: bench.home, port: 0, programName: "Test Bridge", remindersStores: stores,
                notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory),
                musicAccess: bench.music.access))

        for _ in 0..<400 where bench.music.launches == 0 || bench.music.observers.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(bench.music.launches > 0 && bench.music.observers.count == 1)
        #expect(try MusicChangeFile(home: bench.home).pending()?.change.request == "r0", "Music is closed, so it waits")

        bench.music.change { $0.running = true }
        for _ in 0..<400 where (try? MusicChangeFile(home: bench.home).pending()) != nil {
            _ = try? await bridge.server.core.music?.revision()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try MusicChangeFile(home: bench.home).pending() == nil)
        #expect(bench.music.entries(bench.mine)?.last == bench.songs[3])
        await bridge.stop()
    }
}
