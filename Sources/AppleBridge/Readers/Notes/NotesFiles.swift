import AppleBridgeControl
import CryptoKit
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

enum NotesFiles {
    struct Description: Sendable, Equatable, Codable {
        let size: Int64
        let sha256: String
    }

    static let maximumRange = 8 * 1024 * 1024

    static func mimeType(of url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    enum Range: Sendable, Equatable {
        case missing
        case beyondEnd
        case bytes(Data)
    }

    // Answers a file route's `offset` and `length`, for Notes files and Music artwork alike.
    static func answer(
        to target: String, read: (_ offset: Int64, _ length: Int) async throws(Unavailable) -> Range
    ) async throws(Unavailable) -> (status: Int, body: Data, contentType: String) {
        let json = "application/json"
        guard let offset = BridgeCore.number("offset", in: target),
            let length = BridgeCore.number("length", in: target),
            (1...Int64(maximumRange)).contains(length)
        else {
            let message = "Give offset and length as whole numbers, with a length from 1 to \(maximumRange)."
            return (422, Answer.errorBody(code: "invalid_request", message: message), json)
        }
        switch try await read(offset, Int(length)) {
        case .bytes(let bytes):
            return (200, bytes, "application/octet-stream")
        case .beyondEnd:
            return (
                422, Answer.errorBody(code: "invalid_request", message: "The offset is past the end of the file."), json
            )
        case .missing:
            return (404, Answer.errorBody(code: "not_found", message: "The bridge has no such file."), json)
        }
    }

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

    // Throws once `allowed` says no.
    fileprivate static func hash(_ url: URL, while allowed: () -> Bool) throws(CancellationError) -> String? {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            guard allowed() else { throw CancellationError() }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(data: buffer.prefix(count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    struct Identity: Hashable {
        let path: String
        let size: Int64
        let modified: Int64
        let inode: UInt64

        var modifiedDate: Date { Date(timeIntervalSince1970: Double(modified) / 1e9) }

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
    enum Outcome: Sendable, Equatable {
        case ready(NotesFiles.Description)
        case pending
        case unsettled
        case absent
        case failed
    }

    struct Observation: Sendable, Equatable {
        let outcome: Outcome
        let token: String
    }

    enum Start: Sendable {
        case none
        case churners
        case any
    }

    private enum Known {
        case hashed(NotesFiles.Description)
        case failed
    }

    private struct State {
        var known: [String: (identity: NotesFiles.Identity, result: Known)] = [:]
        var pending: Set<String> = []
        var churned: [String: Date] = [:]
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "so.marfa.apple-bridge.notes-hashes", qos: .utility)
    private let settle: TimeInterval

    init(settle: Duration) {
        let parts = settle.components
        self.settle = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    func observe(
        _ url: URL, start: Start, allowed: @escaping @Sendable () -> Bool, willHash: @escaping @Sendable () -> Void
    ) -> Observation {
        guard let identity = NotesFiles.Identity(url) else { return Observation(outcome: .absent, token: "-") }
        let now = Date()
        let (outcome, begin) = state.withLock { state -> (Outcome, Bool) in
            if let known = state.known[identity.path], known.identity == identity {
                switch known.result {
                case .hashed(let description): return (.ready(description), false)
                case .failed: return (.failed, false)
                }
            }
            let churned = state.churned[identity.path]
            if abs(now.timeIntervalSince(max(identity.modifiedDate, churned ?? .distantPast))) < settle {
                return (.unsettled, false)
            }
            let settling: Outcome = churned == nil ? .pending : .unsettled
            switch start {
            case .any: break
            case .churners: guard churned != nil else { return (.pending, false) }
            case .none: return (settling, false)
            }
            return (settling, state.pending.insert(identity.path).inserted)
        }
        if begin {
            queue.async { [self] in
                willHash()
                let hash: String?
                do {
                    hash = try NotesFiles.hash(url, while: allowed)
                } catch {
                    state.withLock { _ = $0.pending.remove(identity.path) }
                    return
                }
                let after = NotesFiles.Identity(url)
                state.withLock { state in
                    state.pending.remove(identity.path)
                    guard after == identity else {
                        state.churned[identity.path] = Date()
                        return
                    }
                    state.churned[identity.path] = nil
                    state.known[identity.path] = (
                        identity,
                        hash.map { .hashed(NotesFiles.Description(size: identity.size, sha256: $0)) } ?? .failed
                    )
                }
            }
        }
        return Observation(
            outcome: outcome, token: outcome == .unsettled ? "u" : "\(identity.size)|\(identity.modified)")
    }

    func keep(_ paths: Set<String>) {
        state.withLock { state in
            state.known = state.known.filter { paths.contains($0.key) }
            state.churned = state.churned.filter { paths.contains($0.key) }
        }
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
