import Foundation
import SQLite3
import Synchronization

// Every database this process opens, counted in SQLite itself, so a count holds whichever code opens it, TopoText's
// included.
enum StoreOpens {
    private struct State {
        var paths: [String] = []
        var watchers: [(folder: String, act: @Sendable (Int) -> Void)] = []
    }

    private static let state = Mutex(State())
    private nonisolated(unsafe) static let original: UnsafeMutablePointer<sqlite3_vfs> = sqlite3_vfs_find(nil)

    private static let installed: Bool = {
        let counting = UnsafeMutablePointer<sqlite3_vfs>.allocate(capacity: 1)
        counting.initialize(to: original.pointee)
        counting.pointee.zName = UnsafePointer(strdup("counting"))
        counting.pointee.xOpen = { _, name, file, flags, outFlags in
            if flags & SQLITE_OPEN_MAIN_DB != 0, let name { StoreOpens.record(String(cString: name)) }
            return StoreOpens.original.pointee.xOpen(StoreOpens.original, name, file, flags, outFlags)
        }
        return sqlite3_vfs_register(counting, 1) == SQLITE_OK
    }()

    static func start() throws {
        guard installed else { throw FixtureError("SQLite took no counting VFS") }
    }

    static func count(in folder: URL) -> Int {
        state.withLock { count(in: folder.lastPathComponent, $0) }
    }

    // Calls `act` with the count so far inside each open of a database in `folder`, before the open goes on.
    static func whenOpening(in folder: URL, _ act: @escaping @Sendable (Int) -> Void) {
        state.withLock { $0.watchers.append((folder.lastPathComponent, act)) }
    }

    private static func record(_ path: String) {
        let calls = state.withLock { state in
            state.paths.append(path)
            return state.watchers.filter { path.contains("/\($0.folder)/") }.map {
                ($0.act, count(in: $0.folder, state))
            }
        }
        for (act, count) in calls { act(count) }
    }

    private static func count(in folder: String, _ state: State) -> Int {
        state.paths.count { $0.contains("/\(folder)/") }
    }
}
