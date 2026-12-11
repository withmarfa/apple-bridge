import CryptoKit
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

// What the bridge says of an attachment's file, and the bytes of a range of it.
enum NotesFiles {
    struct Description: Sendable, Equatable {
        let size: Int64
        let sha256: String
    }

    // The most one range answers.
    static let maximumRange = 8 * 1024 * 1024

    static func mimeType(of url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    enum Range: Sendable, Equatable {
        case missing
        case beyondEnd
        case bytes(Data)
    }

    // Up to `length` bytes from `offset`, fewer at the end of the file.
    static func read(_ url: URL, offset: Int64, length: Int) -> Range {
        guard let identity = Identity(url) else { return .missing }
        guard offset >= 0, offset <= identity.size else { return .beyondEnd }
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return .missing }
        defer { close(descriptor) }
        let wanted = Int(min(Int64(length), identity.size - offset))
        var data = Data(count: wanted)
        var done = 0
        while done < wanted {
            let count = data.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return pread(descriptor, base + done, wanted - done, off_t(offset) + off_t(done))
            }
            if count < 0 { return .missing }
            if count == 0 { break }
            done += count
        }
        return .bytes(data.prefix(done))
    }

    fileprivate static func hash(_ url: URL) -> String? {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(data: buffer.prefix(count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // A file as the file system names it, so a cached hash is used only for the file it was made from.
    struct Identity: Hashable {
        let path: String
        let size: Int64
        let modified: Int64
        let inode: UInt64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            path = url.path
            size = Int64(info.st_size)
            modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            inode = UInt64(info.st_ino)
        }
    }
}

// The SHA-256 of each attachment file, computed one file at a time in the background so that no read of the
// library waits on a large file.
final class NotesFileHashes: Sendable {
    enum Outcome: Sendable, Equatable {
        case ready(NotesFiles.Description)
        case pending
        case absent
        case failed
    }

    private enum Known {
        case hashed(NotesFiles.Description)
        case failed
    }

    private struct State {
        var known: [String: (identity: NotesFiles.Identity, result: Known)] = [:]
        var pending: Set<NotesFiles.Identity> = []
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "so.marfa.apple-bridge.notes-hashes", qos: .utility)

    func outcome(for url: URL, willHash: @escaping @Sendable () -> Void) -> Outcome {
        guard let identity = NotesFiles.Identity(url) else { return .absent }
        let (outcome, start) = state.withLock { state -> (Outcome, Bool) in
            if let known = state.known[identity.path], known.identity == identity {
                switch known.result {
                case .hashed(let description): return (.ready(description), false)
                case .failed: return (.failed, false)
                }
            }
            return (.pending, state.pending.insert(identity).inserted)
        }
        if start {
            queue.async { [self] in
                willHash()
                let hash = NotesFiles.hash(url)
                let after = NotesFiles.Identity(url)
                state.withLock { state in
                    state.pending.remove(identity)
                    guard after == identity else { return }
                    state.known[identity.path] = (
                        identity,
                        hash.map { .hashed(NotesFiles.Description(size: identity.size, sha256: $0)) } ?? .failed
                    )
                }
            }
        }
        return outcome
    }

    // Forgets the files that no read named, so the cache holds only what the library still has.
    func keep(_ paths: Set<String>) {
        state.withLock { state in state.known = state.known.filter { paths.contains($0.key) } }
    }
}

struct NotesStoreMark: Equatable, Sendable {
    private struct File: Equatable, Sendable {
        let size: Int64
        let modified: Int64
        let inode: UInt64
    }

    private let files: [File?]

    init(folder: URL, database: String) {
        files = [database, database + "-wal"].map { name in
            var info = stat()
            guard stat(folder.appending(path: name, directoryHint: .notDirectory).path, &info) == 0 else { return nil }
            return File(
                size: Int64(info.st_size),
                modified: Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec),
                inode: UInt64(info.st_ino))
        }
    }

    var isReadable: Bool { files[0] != nil }
}
