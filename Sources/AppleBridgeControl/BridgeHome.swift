import Darwin
import Foundation

/// The folder that holds the bridge's approvals and settings.
///
/// `APPLE_BRIDGE_HOME` names another folder, so tests never touch the person's. A release build of the bridge
/// ignores it, so no other folder gets the bridge's permissions.
public struct BridgeHome: Sendable, Equatable {
    public static let environmentVariable = "APPLE_BRIDGE_HOME"

    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> BridgeHome {
        if let override = environment[environmentVariable], !override.isEmpty {
            return BridgeHome(folder: URL(fileURLWithPath: override, isDirectory: true))
        }
        return BridgeHome(
            folder: realHomeDirectory()
                .appending(path: "Library/Application Support/WithMarfa/Apple Bridge", directoryHint: .isDirectory)
        )
    }

    public var approvalsFile: URL { folder.appending(path: "plugins.json", directoryHint: .notDirectory) }
    public var settingsFile: URL { folder.appending(path: "bridge.json", directoryHint: .notDirectory) }
    public var limitsFile: URL { folder.appending(path: "limits.json", directoryHint: .notDirectory) }
    /// What the running bridge says of itself, which ``BridgeStatus`` reads.
    public var statusFile: URL { folder.appending(path: "status.json", directoryHint: .notDirectory) }
    /// The copy of the bridge's helper app that launchd runs.
    public var installedProgram: URL {
        folder.appending(path: "Marfa Apple Bridge.app", directoryHint: .isDirectory)
    }
    // The copy to go back to, kept until the installed one has reported.
    package var previousProgram: URL {
        folder.appending(path: ".Marfa Apple Bridge (previous).app", directoryHint: .isDirectory)
    }
    package var requestsFolder: URL { folder.appending(path: "requests", directoryHint: .isDirectory) }
    package var repliesFolder: URL { folder.appending(path: "replies", directoryHint: .isDirectory) }
    package var journalFile: URL { folder.appending(path: "journal.json", directoryHint: .notDirectory) }
    package var notesShortcutFile: URL { folder.appending(path: "notes-shortcut.json", directoryHint: .notDirectory) }
    package var musicJournalFile: URL { folder.appending(path: "music-journal.json", directoryHint: .notDirectory) }
    package var musicDeletedFile: URL { folder.appending(path: "music-deleted.json", directoryHint: .notDirectory) }
    package var musicBaselineFile: URL { folder.appending(path: "music-baseline.json", directoryHint: .notDirectory) }
    package var lockFile: URL { folder.appending(path: ".lock", directoryHint: .notDirectory) }
    package var serviceLockFile: URL { folder.appending(path: ".service-lock", directoryHint: .notDirectory) }

    package func prepare() throws {
        try Self.preparePrivateFolder(folder)
    }

    package static func preparePrivateFolder(_ folder: URL) throws {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw BridgeFileError.invalid(folder.path, "the folder can't be made")
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { throw BridgeFileError.system("stat", folder.path, errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw BridgeFileError.invalid(folder.path, "not a folder") }
        guard info.st_uid == getuid() else { throw BridgeFileError.invalid(folder.path, "owned by another user") }
        guard info.st_mode & 0o777 == 0o700 || chmod(folder.path, 0o700) == 0 else {
            throw BridgeFileError.system("chmod", folder.path, errno)
        }
    }

    package func withLock<T>(_ body: () throws -> T) throws -> T {
        try withLock(lockFile, body)
    }

    // Held while a plugin's key changes, from before the key is made until it is saved.
    package func approveLockFile(_ plugin: BridgePlugin) -> URL {
        folder.appending(path: ".approve-\(plugin.rawValue)", directoryHint: .notDirectory)
    }

    package func withLock<T>(_ lock: URL, _ body: () throws -> T) throws -> T {
        let descriptor = try hold(lock)
        defer { close(descriptor) }
        return try body()
    }

    // Waits until nothing else holds `lock`; closing the returned descriptor lets it go.
    package func hold(_ lock: URL) throws -> Int32 {
        try prepare()
        let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeFileError.system("open", lock.path, errno) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            let code = errno
            close(descriptor)
            throw BridgeFileError.system("flock", lock.path, code)
        }
        return descriptor
    }

    // The JSON object a private file holds, as a dictionary, so a change to it keeps what this version doesn't know.
    package func object(in file: URL) throws -> [String: Any]? {
        guard let data = try readPrivateFile(file) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeFileError.invalid(file.path, "not the JSON the bridge writes")
        }
        return object
    }

    package func store(_ object: [String: Any], in file: URL) throws {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeAtomically(JSONSerialization.data(withJSONObject: object, options: options), to: file)
    }

    package func writeAtomically(_ data: Data, to url: URL) throws {
        try prepare()
        let temporary = url.deletingLastPathComponent().appending(
            path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp", directoryHint: .notDirectory)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeFileError.system("open", temporary.path, errno) }
        var renamed = false
        defer {
            if !renamed { unlink(temporary.path) }
        }
        do {
            defer { close(descriptor) }
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = write(descriptor, base + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw BridgeFileError.system("write", temporary.path, errno)
                    }
                    offset += written
                }
            }
            guard fchmod(descriptor, 0o600) == 0 else { throw BridgeFileError.system("chmod", temporary.path, errno) }
            guard fsync(descriptor) == 0 else { throw BridgeFileError.system("fsync", temporary.path, errno) }
        }
        guard rename(temporary.path, url.path) == 0 else { throw BridgeFileError.system("rename", url.path, errno) }
        renamed = true
    }
}

/// A file the bridge could not read or write.
public enum BridgeFileError: Error, Sendable, Equatable, CustomStringConvertible {
    case system(String, String, Int32)
    case invalid(String, String)

    public var description: String {
        switch self {
        case .system(let call, let path, let code):
            "\(path): \(call) failed: \(String(cString: strerror(code)))"
        case .invalid(let path, let reason):
            "\(path) is not valid: \(reason)"
        }
    }
}

// From the user database: a sandboxed app's `NSHomeDirectory()` is its container.
package func realHomeDirectory() -> URL {
    if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
        return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    }
    return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
}

package func readPrivateFile(_ url: URL, maximumSize: Int = 1 << 20) throws -> Data? {
    var info = stat()
    if lstat(url.path, &info) != 0 {
        if errno == ENOENT { return nil }
        throw BridgeFileError.system("stat", url.path, errno)
    }
    guard info.st_mode & S_IFMT == S_IFREG else { throw BridgeFileError.invalid(url.path, "not a regular file") }
    guard info.st_uid == getuid() else { throw BridgeFileError.invalid(url.path, "owned by another user") }
    guard info.st_mode & 0o077 == 0 else {
        throw BridgeFileError.invalid(url.path, "readable or writable by others; set its mode to 0600")
    }
    guard info.st_size <= maximumSize else { throw BridgeFileError.invalid(url.path, "too large") }
    do {
        return try Data(contentsOf: url)
    } catch {
        throw BridgeFileError.invalid(url.path, "unreadable")
    }
}

package struct FileStamp: Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: timespec
    let changed: timespec

    package init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    package static func == (lhs: FileStamp, rhs: FileStamp) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}
