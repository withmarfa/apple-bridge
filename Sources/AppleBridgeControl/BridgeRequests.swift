import Darwin
import Foundation

/// Asks the running bridge to act, through files in its home.
///
/// The bridge acts as its own program, so a permission it asks macOS for is the bridge's and not the asking app's.
public struct BridgeRequests: Sendable {
    public enum Ask: Sendable, Codable, Equatable {
        /// Raises macOS's prompt for the permission, or for Full Disk Access and the shortcut, opens where to give it.
        case permission(BridgePermission)
        /// Runs the self-test of every change the bridge makes to the app, in lists or folders of its own.
        case selfTest(BridgedApp)
        /// Checks every permission again.
        case refresh
    }

    public struct Reply: Sendable, Codable, Equatable {
        /// The bridge's status, written after it checked its permissions in a fresh process.
        public let status: BridgeStatus
        public let selfTest: SelfTestReport?
        /// Why the bridge could not do what was asked, for the person.
        public let message: String?

        package init(status: BridgeStatus, selfTest: SelfTestReport? = nil, message: String? = nil) {
            self.status = status
            self.selfTest = selfTest
            self.message = message
        }
    }

    package struct Request: Sendable, Codable, Equatable {
        package let id: String
        package let ask: Ask
        package let askedAt: Date
    }

    package static let pollInterval: Duration = .milliseconds(200)
    package static let requestLifetime: TimeInterval = 120
    package static let replyLifetime: TimeInterval = 15 * 60

    public let home: BridgeHome

    public init(home: BridgeHome) {
        self.home = home
    }

    /// Leaves `ask` for the running bridge and waits for its reply.
    ///
    /// Throws ``BridgeRequestError/notRunning`` at once, or while waiting, when no current ``BridgeStatus`` shows a
    /// running bridge. A request the bridge has not taken when this gives up is withdrawn.
    public func ask(_ ask: Ask, waitingUpTo limit: Duration = .seconds(60)) async throws(BridgeRequestError) -> Reply {
        guard BridgeStatus.read(home: home)?.isCurrent() == true else { throw .notRunning }
        let request = Request(id: UUID().uuidString, ask: ask, askedAt: Date())
        let requestFile = home.requestsFolder.appending(path: "\(request.id).json", directoryHint: .notDirectory)
        let replyFile = home.repliesFolder.appending(path: "\(request.id).json", directoryHint: .notDirectory)
        do {
            try BridgeHome.preparePrivateFolder(home.requestsFolder)
            try home.writeAtomically(Self.encoder.encode(request), to: requestFile)
        } catch let error as BridgeFileError {
            throw .file(error)
        } catch {
            throw .file(.invalid(requestFile.path, "the request can't be written"))
        }
        defer {
            unlink(requestFile.path)
            unlink(replyFile.path)
        }
        let deadline = ContinuousClock.now.advanced(by: limit)
        var checked = ContinuousClock.now
        while true {
            if let data = try? readPrivateFile(replyFile, maximumSize: 4 << 20),
                let reply = try? Self.decoder.decode(Reply.self, from: data)
            {
                return reply
            }
            let now = ContinuousClock.now
            guard now < deadline else { throw .timedOut }
            if now - checked >= .seconds(1) {
                checked = now
                guard BridgeStatus.read(home: home)?.isCurrent() == true else { throw .notRunning }
            }
            do {
                try await Task.sleep(for: Self.pollInterval)
            } catch {
                throw .cancelled
            }
        }
    }

    // The oldest request waiting, taken by renaming it, so a second bridge on the same home can't take it too.
    // Requests older than `requestLifetime` go unanswered: their askers stopped waiting.
    package func takeNext(now: Date = Date()) -> Request? {
        let folder = home.requestsFolder
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        var waiting: [(name: String, modified: Int)] = []
        for name in names where name.hasSuffix(".json") && Identifier.isValid(String(name.dropLast(".json".count))) {
            var info = stat()
            guard lstat(folder.appending(path: name, directoryHint: .notDirectory).path, &info) == 0 else { continue }
            waiting.append((name, info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec))
        }
        for (name, _) in waiting.sorted(by: { ($0.modified, $0.name) < ($1.modified, $1.name) }) {
            let id = String(name.dropLast(".json".count))
            let mine = folder.appending(path: ".\(id).taken", directoryHint: .notDirectory)
            guard rename(folder.appending(path: name, directoryHint: .notDirectory).path, mine.path) == 0 else {
                continue
            }
            defer { unlink(mine.path) }
            guard let data = try? readPrivateFile(mine),
                let request = try? Self.decoder.decode(Request.self, from: data),
                request.id == id, now.timeIntervalSince(request.askedAt) < Self.requestLifetime
            else { continue }
            return request
        }
        return nil
    }

    package func answer(_ request: Request, with reply: Reply) throws {
        try BridgeHome.preparePrivateFolder(home.repliesFolder)
        let file = home.repliesFolder.appending(path: "\(request.id).json", directoryHint: .notDirectory)
        try home.writeAtomically(Self.encoder.encode(reply), to: file)
    }

    // Replies no one read, and files a stopped writer left, go once they are old.
    package func sweep(now: Date = Date()) {
        for (folder, lifetime) in [
            (home.requestsFolder, Self.requestLifetime), (home.repliesFolder, Self.replyLifetime),
        ] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names {
                let file = folder.appending(path: name, directoryHint: .notDirectory)
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
                if now.timeIntervalSince(modified) > lifetime { unlink(file.path) }
            }
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Why ``BridgeRequests/ask(_:waitingUpTo:)`` got no reply.
public enum BridgeRequestError: Error, Sendable, Equatable {
    case notRunning
    case timedOut
    case cancelled
    case file(BridgeFileError)
}
