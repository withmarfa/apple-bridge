import AppleBridgeControl
import CryptoKit
import Foundation
import Synchronization

// Serves the Reminders library in pages of one snapshot, and its revision without a full read when
// no store has a new transaction.
final class LibraryService: Sendable {
    struct Limits: Sendable {
        // The most a page holds of encoded reminders; a page always holds at least one.
        var pageBytes = 4 * 1024 * 1024
        var snapshotLifetime: TimeInterval = 120
    }

    private struct Snapshot {
        let id: String
        let made: Date
        let pages: [Data]
    }

    private struct State {
        var snapshots: [BridgePlugin: Snapshot] = [:]
        var stores: [String: StoreDigest] = [:]
    }

    let reader: RemindersReader
    let defaultList: @Sendable () -> String?
    let timeZone: @Sendable () -> String
    let now: @Sendable () -> Date
    let limits: Limits
    private let state = Mutex(State())

    init(
        reader: RemindersReader, defaultList: @escaping @Sendable () -> String?,
        timeZone: @escaping @Sendable () -> String, now: @escaping @Sendable () -> Date, limits: Limits = Limits()
    ) {
        self.reader = reader
        self.defaultList = defaultList
        self.timeZone = timeZone
        self.now = now
        self.limits = limits
    }

    func firstPage(for plugin: BridgePlugin) throws(Unavailable) -> Data {
        let library = try reader.library()
        let zone = timeZone()
        let lists = Set(library.lists.map(\.list.id))
        let id = BridgeSignature.makeNonce()
        let snapshot = Snapshot(
            id: id, made: now(),
            pages: pages(
                of: library, snapshot: id, revision: library.revision(timeZone: zone), timeZone: zone,
                defaultList: defaultList().flatMap { lists.contains($0) ? $0 : nil }))
        state.withLock { state in
            state.snapshots[plugin] = snapshot
            state.stores = Dictionary(
                library.stores.filter(\.mark.provesUnchanged).map { ($0.file, $0) },
                uniquingKeysWith: { first, _ in first })
        }
        // Frees the snapshot once it has expired even when no request follows.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limits.snapshotLifetime + 1) { [weak self] in
            self?.dropExpired()
        }
        Log.reminders.info("Read the library: \(library.reminders.count) reminders in \(snapshot.pages.count) pages")
        return snapshot.pages[0]
    }

    // `nil` when `token` names no page of a snapshot the bridge still holds for `plugin`.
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

    func revision() throws(Unavailable) -> String {
        dropExpired()
        let stores = try reader.storeDigests(known: state.withLock { $0.stores })
        state.withLock { state in
            state.stores = Dictionary(
                stores.filter(\.mark.provesUnchanged).map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return StoreDigest.revision(stores, timeZone: timeZone())
    }

    func forget() {
        state.withLock { $0 = State() }
        reader.forget()
    }

    private func dropExpired() {
        let now = now()
        state.withLock { state in
            state.snapshots = state.snapshots.filter { now.timeIntervalSince($0.value.made) <= limits.snapshotLifetime }
        }
    }

    // Each page is the whole answer with a slice of the reminders, its keys sorted as every answer's are.
    private func pages(
        of library: RemindersLibrary, snapshot id: String, revision: String, timeZone: String, defaultList: String?
    ) -> [Data] {
        let encoder = Answer.encoder()
        func encode(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data("null".utf8) }
        var slices: [[Data]] = [[]]
        var size = 0
        for reminder in library.reminders {
            let encoded = encode(reminder)
            if !slices[slices.count - 1].isEmpty, size + encoded.count > limits.pageBytes {
                slices.append([])
                size = 0
            }
            slices[slices.count - 1].append(encoded)
            size += encoded.count + 1
        }
        var head = Data(#"{"accounts":"#.utf8)
        head.append(encode(library.accounts))
        head.append(Data(#","defaultList":"#.utf8))
        head.append(encode(defaultList))
        head.append(Data(#","lists":"#.utf8))
        head.append(encode(library.lists))
        head.append(Data(#","next":"#.utf8))
        var tail = Data(#"],"revision":"#.utf8)
        tail.append(encode(revision))
        tail.append(Data(#","timeZone":"#.utf8))
        tail.append(encode(timeZone))
        tail.append(Data("}".utf8))
        return slices.enumerated().map { index, slice in
            var page = head
            page.append(encode(index + 1 < slices.count ? "\(id).\(index + 1)" : String?.none))
            page.append(Data(#","reminders":["#.utf8))
            page.append(Data(slice.joined(separator: Data(",".utf8))))
            page.append(tail)
            return page
        }
    }
}
