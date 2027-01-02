import AppleBridgeControl
import Foundation
import Synchronization

// Says whether the bridge may open an app's data: whatever opens it, and every background job, asks here. Rereads
// `plugins.json` only when its stamp changes, so a revoke holds from the next question.
final class ApprovalsCache: Sendable {
    private let approvals: Approvals
    private let testing = Mutex<[BridgedApp: Int]>([:])
    private let state = Mutex<(stamp: FileStamp?, result: Result<[BridgePlugin: Approval], BridgeFileError>)?>(nil)

    init(approvals: Approvals) {
        self.approvals = approvals
    }

    func allows(_ app: BridgedApp) -> Bool {
        if testing.withLock({ $0[app] ?? 0 }) > 0 { return true }
        guard case .success(let approved) = current() else { return false }
        return approved.keys.contains { $0.app == app }
    }

    // A self-test is the person's own request, so it opens the app whether or not a plugin is approved.
    func allowing<Value>(_ app: BridgedApp, whileTesting body: () async -> Value) async -> Value {
        testing.withLock { $0[app, default: 0] += 1 }
        defer { testing.withLock { $0[app, default: 0] -= 1 } }
        return await body()
    }

    func current() -> Result<[BridgePlugin: Approval], BridgeFileError> {
        let stamp = FileStamp(approvals.home.approvalsFile)
        if let cached = state.withLock({ $0 }), cached.stamp == stamp, stamp != nil {
            return cached.result
        }
        let result: Result<[BridgePlugin: Approval], BridgeFileError>
        do {
            result = .success(try approvals.load())
        } catch let error as BridgeFileError {
            Log.auth.error("Approvals file refused: \(error.description, privacy: .public)")
            result = .failure(error)
        } catch {
            result = .failure(.invalid(approvals.home.approvalsFile.path, "unreadable"))
        }
        state.withLock { $0 = (stamp, result) }
        return result
    }
}
