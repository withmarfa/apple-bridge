import AppleBridgeControl
import Foundation
import Synchronization

// Rereads `plugins.json` only when its stamp changes, so a revoke holds from the next request.
final class ApprovalsCache: Sendable {
    private let approvals: Approvals
    private let state = Mutex<(stamp: FileStamp?, result: Result<[BridgePlugin: Approval], BridgeFileError>)?>(nil)

    init(approvals: Approvals) {
        self.approvals = approvals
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
