import Darwin
import Foundation

/// What the running bridge says of itself, from `status.json`.
///
/// The bridge rewrites it every 10 seconds; ``isCurrent(now:)`` tells a live bridge from one that stopped.
public struct BridgeStatus: Sendable, Codable, Equatable {
    package static let format = 1
    static let staleAfter: TimeInterval = 45

    public enum Server: Sendable, Codable, Equatable {
        case starting
        case running(port: Int)
        /// `byBridge`: what holds the port answers as an Apple bridge.
        case portInUse(port: Int, byBridge: Bool)
        case failed(reason: String)
        /// The bridge runs and says something this version doesn't know.
        case unknown
    }

    let format: Int
    public let pid: Int32
    public let startedAt: Date
    public let updatedAt: Date
    /// When the bridge last started, oldest first, up to 10.
    public let recentStarts: [Date]
    public let program: BridgeProgram
    /// The port the bridge reads from `bridge.json`, whatever the server's state.
    public let port: Int
    public let server: Server
    /// Each permission as a fresh process saw it; empty until the bridge's first check.
    public let permissions: [BridgePermission: PermissionState]
    /// Whether Music is signed in to an Apple Account; `nil` until checked.
    public let musicSignedIn: Bool?
    public let approved: [BridgePlugin]

    package init(
        pid: Int32, startedAt: Date, updatedAt: Date, recentStarts: [Date], program: BridgeProgram, port: Int,
        server: Server, permissions: [BridgePermission: PermissionState], musicSignedIn: Bool?,
        approved: [BridgePlugin]
    ) {
        self.format = Self.format
        self.pid = pid
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.recentStarts = recentStarts
        self.program = program
        self.port = port
        self.server = server
        self.permissions = permissions
        self.musicSignedIn = musicSignedIn
        self.approved = approved
    }

    /// The status in `home`, or `nil` when there is none or it is not one this version reads.
    public static func read(home: BridgeHome) -> BridgeStatus? {
        guard let data = try? readPrivateFile(home.statusFile) else { return nil }
        return try? decoder.decode(BridgeStatus.self, from: data)
    }

    /// Whether the bridge wrote it lately and its process still runs the program it names.
    public func isCurrent(now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(updatedAt) < Self.staleAfter, updatedAt.timeIntervalSince(now) < Self.staleAfter
        else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return URL(fileURLWithPath: BridgeProgram.text(path)).resolvingSymlinksInPath()
            == program.executable.resolvingSymlinksInPath()
    }

    /// Whether the bridge started 5 times or more in the 2 minutes before `now`.
    public func keepsStopping(now: Date = Date()) -> Bool {
        recentStarts.count { now.timeIntervalSince($0) <= 120 } >= 5
    }

    package func write(to home: BridgeHome) throws {
        try home.writeAtomically(Self.encoder.encode(self), to: home.statusFile)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(Int.self, forKey: .format)
        guard format == Self.format else {
            throw DecodingError.dataCorruptedError(
                forKey: .format, in: container, debugDescription: "Written by another version of the bridge.")
        }
        pid = try container.decode(Int32.self, forKey: .pid)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        recentStarts = try container.decode([Date].self, forKey: .recentStarts)
        program = try container.decode(BridgeProgram.self, forKey: .program)
        port = try container.decode(Int.self, forKey: .port)
        // A newer bridge can hold a server state, permission or plugin this version doesn't know.
        server = (try? container.decode(Server.self, forKey: .server)) ?? .unknown
        permissions = try container.decode([String: String].self, forKey: .permissions).reduce(into: [:]) {
            guard let permission = BridgePermission(rawValue: $1.key) else { return }
            $0[permission] = PermissionState(rawValue: $1.value) ?? .unknown
        }
        musicSignedIn = try container.decodeIfPresent(Bool.self, forKey: .musicSignedIn)
        approved = try container.decode([String].self, forKey: .approved).compactMap(BridgePlugin.init(rawValue:))
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
