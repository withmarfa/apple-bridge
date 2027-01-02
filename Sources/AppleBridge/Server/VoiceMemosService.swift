import AppleBridgeControl
import Foundation
import Synchronization

final class VoiceMemosService: Sendable {
    private struct Snapshot {
        let id: String
        let made: Date
        let pages: [Data]
    }

    let reader: VoiceMemosReader
    let now: @Sendable () -> Date
    let limits: LibraryService.Limits
    private let snapshots = Mutex<[BridgePlugin: Snapshot]>([:])

    init(reader: VoiceMemosReader, now: @escaping @Sendable () -> Date, limits: LibraryService.Limits = .init()) {
        self.reader = reader
        self.now = now
        self.limits = limits
    }

    func revision() async throws(Unavailable) -> String {
        try await reader.revision()
    }

    func firstPage(for plugin: BridgePlugin) async throws(Unavailable) -> Data {
        let library = try await reader.library()
        let id = BridgeSignature.makeNonce()
        let snapshot = Snapshot(id: id, made: now(), pages: pages(of: library, snapshot: id))
        snapshots.withLock { $0[plugin] = snapshot }
        // Frees the snapshot once it has expired even when no request follows.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limits.snapshotLifetime + 1) { [weak self] in
            self?.dropExpired()
        }
        Log.voiceMemos.info(
            "Read the library: \(library.recordings.count) recordings in \(snapshot.pages.count) pages")
        return snapshot.pages[0]
    }

    func page(_ token: String, for plugin: BridgePlugin) -> Data? {
        dropExpired()
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let index = Int(parts[1]), String(index) == parts[1] else { return nil }
        return snapshots.withLock { snapshots in
            guard let snapshot = snapshots[plugin], snapshot.id == parts[0], snapshot.pages.indices.contains(index)
            else { return nil }
            return snapshot.pages[index]
        }
    }

    func forget() {
        snapshots.withLock { $0.removeAll() }
        reader.decodes.keep([])
    }

    private func dropExpired() {
        let now = now()
        snapshots.withLock { snapshots in
            snapshots = snapshots.filter { now.timeIntervalSince($0.value.made) <= limits.snapshotLifetime }
        }
    }

    private func pages(of library: VoiceMemosLibrary, snapshot id: String) -> [Data] {
        let encoder = Answer.encoder()
        func encode(_ value: some Encodable) -> Data { (try? encoder.encode(value)) ?? Data("null".utf8) }
        var slices: [(recordings: [Data], size: Int)] = [([], 0)]
        for recording in library.recordings {
            let encoded = encode(recording)
            let last = slices.count - 1
            if !slices[last].recordings.isEmpty, slices[last].size + encoded.count + 1 > limits.pageBytes {
                slices.append(([], 0))
            }
            slices[slices.count - 1].recordings.append(encoded)
            slices[slices.count - 1].size += encoded.count + 1
        }
        let comma = Data(",".utf8)
        var head = Data(#"{"folders":"#.utf8)
        head.append(encode(library.folders))
        head.append(Data(#","next":"#.utf8))
        var tail = Data(#"],"revision":"#.utf8)
        tail.append(encode(library.revision))
        tail.append(Data("}".utf8))
        return slices.enumerated().map { index, slice in
            var page = head
            page.append(encode(index + 1 < slices.count ? "\(id).\(index + 1)" : String?.none))
            page.append(Data(#","recordings":["#.utf8))
            page.append(Data(slice.recordings.joined(separator: comma)))
            page.append(tail)
            return page
        }
    }
}
