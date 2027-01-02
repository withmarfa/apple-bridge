import AppleBridgeControl
import CryptoKit
import Foundation
import Synchronization

// Serves the Music library in pages of one snapshot, and its revision from the last read until the library
// changes.
final class MusicService: Sendable {
    // A change that posts no notification shows in the revision within this, apart from artwork `artworkSample` covers.
    static let fullPass: TimeInterval = 15 * 60

    private struct Snapshot {
        let id: String
        let made: Date
        let pages: [Data]
    }

    private struct State {
        var snapshots: [BridgePlugin: Snapshot] = [:]
        var revision: String?
        var computed = Date.distantPast
        // Counts the changes Music announced, so a read that overlapped one doesn't count as current.
        var changes = 0
        var computedAt = -1
        var artwork: [String: String] = [:]
        var passes = 0
    }

    private struct Described {
        let modified: Date?
        let description: NotesFiles.Description
    }

    private struct Encoded {
        let revision: String
        let sections: [(name: String, items: [Data])]
    }

    // Each read hashes again the artwork of one song in this many whose modification date didn't change.
    static let artworkSample = 24

    let reader: MusicReader
    let pending: any MusicChangeJournal
    let baseline: MusicBaselineFile
    let now: @Sendable () -> Date
    let limits: LibraryService.Limits
    private let state = Mutex(State())
    // Each song's artwork description, so a read hashes only artwork whose song changed.
    private let described = Mutex([String: Described]())
    private let reads = DispatchQueue(label: "so.marfa.apple-bridge.music-reads", qos: .userInitiated)

    init(
        reader: MusicReader, pending: any MusicChangeJournal, baseline: MusicBaselineFile,
        now: @escaping @Sendable () -> Date, limits: LibraryService.Limits = .init()
    ) {
        self.reader = reader
        self.pending = pending
        self.baseline = baseline
        self.now = now
        self.limits = limits
    }

    var messages: AvailabilityMessages { reader.messages }

    func libraryChanged() {
        state.withLock { $0.changes += 1 }
    }

    func revision() async throws(Unavailable) -> String {
        if let cached { return cached }
        return try await onQueue { () throws(Unavailable) in
            if let cached = self.cached { return cached }
            return try self.read().encoded.revision
        }
    }

    private var cached: String? {
        state.withLock { state in
            guard state.computedAt == state.changes, now().timeIntervalSince(state.computed) < Self.fullPass else {
                return nil
            }
            return state.revision
        }
    }

    func firstPage(for plugin: BridgePlugin) async throws(Unavailable) -> Data {
        let (library, encoded) = try await onQueue { () throws(Unavailable) in try self.read() }
        let id = BridgeSignature.makeNonce()
        let snapshot = Snapshot(id: id, made: now(), pages: pages(of: library, encoded, snapshot: id))
        state.withLock { $0.snapshots[plugin] = snapshot }
        // Frees the snapshot once it has expired even when no request follows.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limits.snapshotLifetime + 1) { [weak self] in
            self?.dropExpired()
        }
        Log.music.info(
            "Read the library: \(library.songs.count) songs, \(library.playlists.count) playlists in \(snapshot.pages.count) pages"
        )
        return snapshot.pages[0]
    }

    func page(_ token: String, for plugin: BridgePlugin) -> Data? {
        dropExpired()
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let index = Int(parts[1]), String(index) == parts[1] else { return nil }
        return state.withLock { state in
            guard let snapshot = state.snapshots[plugin], snapshot.id == parts[0],
                snapshot.pages.indices.contains(index)
            else { return nil }
            return snapshot.pages[index]
        }
    }

    func artwork(album: String, offset: Int64, length: Int) async throws(Unavailable) -> NotesFiles.Range {
        if state.withLock({ $0.computedAt < 0 }) {
            _ = try await onQueue { () throws(Unavailable) in try self.read() }
        }
        guard let song = state.withLock({ $0.artwork[album] }), let data = reader.access.artwork(song) else {
            return .missing
        }
        guard offset <= Int64(data.count) else { return .beyondEnd }
        let start = Int(offset)
        return .bytes(Data(data[start..<start + min(length, data.count - start)]))
    }

    private func describe(_ song: MusicCatalog.Item, pass: Int) -> NotesFiles.Description? {
        let known = described.withLock { $0[song.id] }.flatMap { $0.modified == song.modified ? $0 : nil }
        let share = UInt64(song.id, radix: 16).map { Int($0 % UInt64(Self.artworkSample)) }
        if let known, share != pass % Self.artworkSample { return known.description }
        // iTunesLibrary now and then loads no image for a song whose image it loaded before (macOS 27).
        guard let data = reader.access.artwork(song.id) else { return known?.description }
        let description = NotesFiles.Description(size: Int64(data.count), sha256: BridgeSignature.sha256Hex(data))
        described.withLock { $0[song.id] = Described(modified: song.modified, description: description) }
        return description
    }

    private func checkSize(of library: MusicLibrary) throws(Unavailable) {
        let now = MusicBaseline(library)
        let largest = try baseline.load(messages)
        if let largest, largest.shrank(to: now) {
            Log.music.error("Music holds far fewer songs than the largest read: \(now.songs) of \(largest.songs)")
            throw messages.musicLibraryShrank()
        }
        let raised = largest?.raised(to: now) ?? now
        guard raised != largest else { return }
        do {
            try baseline.save(raised)
        } catch {
            Log.music.error("The bridge couldn't keep the library's size (music-baseline.json)")
        }
    }

    private func read() throws(Unavailable) -> (library: MusicLibrary, encoded: Encoded) {
        let changes = state.withLock { $0.changes }
        let waiting: Bool
        do {
            waiting = try pending.pending() != nil
        } catch {
            throw messages.writeFailed("The bridge can't read its record of Music changes (music-journal.json).")
        }
        if waiting { throw messages.musicWriting() }
        let pass = state.withLock { state in
            defer { state.passes += 1 }
            return state.passes
        }
        let library: MusicLibrary
        do throws(Unavailable) {
            library = try reader.library(artwork: { self.describe($0, pass: pass) }).0
            try checkSize(of: library)
        } catch {
            reader.access.keepArtwork(Set(state.withLock { $0.artwork.values }))
            throw error
        }
        let encoded = Self.encode(library)
        let artwork = Dictionary(
            library.albums.compactMap { album in album.artworkSong.map { (album.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        let kept = Set(artwork.values)
        reader.access.keepArtwork(kept)
        described.withLock { $0 = $0.filter { kept.contains($0.key) } }
        let made = now()
        state.withLock { state in
            state.revision = encoded.revision
            state.computed = made
            state.computedAt = changes
            state.artwork = artwork
        }
        return (library, encoded)
    }

    private static func encode(_ library: MusicLibrary) -> Encoded {
        let encoder = Answer.encoder()
        func encode(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data("null".utf8) }
        let sections: [(name: String, items: [Data])] = [
            ("folders", library.folders.map(encode)), ("playlists", library.playlists.map(encode)),
            ("albums", library.albums.map(encode)), ("songs", library.songs.map(encode)),
        ]
        var hash = SHA256()
        hash.update(data: Data(library.account.utf8))
        let hashed = [
            sections[0], (name: "playlists", items: library.playlists.map { encode($0.withoutSmartEntries) }),
            sections[2], (name: "songs", items: library.songs.map { encode($0.withoutPlays) }),
        ]
        for section in hashed {
            hash.update(data: Data("\n\(section.name)".utf8))
            for item in section.items {
                hash.update(data: Data("\n".utf8))
                hash.update(data: item)
            }
        }
        return Encoded(revision: Base64URL.encode(Array(hash.finalize())), sections: sections)
    }

    // `changes` moves on, so a read that overlapped this doesn't count as current.
    func forget() {
        state.withLock { state in
            let changes = state.changes + 1
            state = State()
            state.changes = changes
        }
        described.withLock { $0.removeAll() }
        reader.access.keepArtwork([])
    }

    private func dropExpired() {
        let now = now()
        state.withLock { state in
            state.snapshots = state.snapshots.filter { now.timeIntervalSince($0.value.made) <= limits.snapshotLifetime }
        }
    }

    // Each page is the whole answer with a slice of each kind, filled in order: folders, playlists, albums, songs.
    private func pages(of library: MusicLibrary, _ encoded: Encoded, snapshot id: String) -> [Data] {
        var slices: [[String: [Data]]] = [[:]]
        var size = 0
        for section in encoded.sections {
            for item in section.items {
                if size > 0, size + item.count > limits.pageBytes {
                    slices.append([:])
                    size = 0
                }
                slices[slices.count - 1][section.name, default: []].append(item)
                size += item.count + 1
            }
        }
        let encoder = Answer.encoder()
        func encode(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data("null".utf8) }
        let comma = Data(",".utf8)
        return slices.enumerated().map { index, slice in
            func array(_ name: String) -> Data {
                Data("[".utf8) + Data(slice[name, default: []].joined(separator: comma)) + Data("]".utf8)
            }
            var page = Data(#"{"account":"#.utf8)
            page.append(encode(library.account))
            page.append(Data(#","albums":"#.utf8))
            page.append(array("albums"))
            page.append(Data(#","folders":"#.utf8))
            page.append(array("folders"))
            page.append(Data(#","next":"#.utf8))
            page.append(encode(index + 1 < slices.count ? "\(id).\(index + 1)" : String?.none))
            page.append(Data(#","playlists":"#.utf8))
            page.append(array("playlists"))
            page.append(Data(#","revision":"#.utf8))
            page.append(encode(encoded.revision))
            page.append(Data(#","songs":"#.utf8))
            page.append(array("songs"))
            page.append(Data("}".utf8))
            return page
        }
    }

    // Scripts and iTunesLibrary block, so a read runs off the cooperative pool, one at a time.
    private func onQueue<Value: Sendable>(
        _ body: @escaping @Sendable () throws(Unavailable) -> Value
    ) async throws(Unavailable) -> Value {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Value, Unavailable>, Never>) in
            reads.async {
                do throws(Unavailable) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }
}
