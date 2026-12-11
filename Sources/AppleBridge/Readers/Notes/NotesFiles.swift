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

    // The length and SHA-256 of the file, or `nil` when it can't be read whole or changed while it was read.
    static func describe(_ url: URL, cache: NotesFileHashes) -> Description? {
        guard let before = Identity(url) else { return nil }
        if let known = cache.value(for: before) { return known }
        guard let hash = hash(url), let after = Identity(url), after == before else { return nil }
        let description = Description(size: before.size, sha256: hash)
        cache.store(description, for: before)
        return description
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

    private static func hash(_ url: URL) -> String? {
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

final class NotesFileHashes: Sendable {
    private let known = Mutex<[String: (NotesFiles.Identity, NotesFiles.Description)]>([:])

    func value(for identity: NotesFiles.Identity) -> NotesFiles.Description? {
        known.withLock { known in
            guard let entry = known[identity.path], entry.0 == identity else { return nil }
            return entry.1
        }
    }

    func store(_ description: NotesFiles.Description, for identity: NotesFiles.Identity) {
        known.withLock { $0[identity.path] = (identity, description) }
    }

    // Forgets the files that no read named, so the cache holds only what the library still has.
    func keep(_ paths: Set<String>) {
        known.withLock { known in known = known.filter { paths.contains($0.key) } }
    }
}
