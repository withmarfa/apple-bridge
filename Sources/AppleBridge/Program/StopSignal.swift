import CoreServices
import Foundation
import Synchronization

// What ends a served bridge from outside it: a signal, or a Quit Apple event.
final class StopSignal: Sendable {
    enum Request: Sendable, Equatable {
        case stop
        case restart

        init(quitReason reason: OSType?) {
            switch reason {
            case OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAERestart), OSType(kAEShowRestartDialog),
                OSType(kAEShutDown), OSType(kAEShowShutdownDialog):
                self = .stop
            default: self = .restart
            }
        }

        init(quitEvent event: NSAppleEventDescriptor?) {
            let keyword = AEKeyword(kAEQuitReason)
            let reason = event.flatMap {
                $0.attributeDescriptor(forKeyword: keyword) ?? $0.paramDescriptor(forKeyword: keyword)
            }
            self.init(quitReason: reason.map { $0.typeCodeValue != 0 ? $0.typeCodeValue : $0.enumCodeValue })
        }
    }

    private struct State {
        var requested: Request?
        var handler: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var requested: Request? { state.withLock(\.requested) }

    func request(_ request: Request) {
        let handler = state.withLock { state in
            state.requested = state.requested == .stop || request == .stop ? .stop : .restart
            return state.handler
        }
        handler?()
    }

    func whenRequested(_ handler: @escaping @Sendable () -> Void) {
        let requested = state.withLock { state in
            state.handler = handler
            return state.requested != nil
        }
        if requested { handler() }
    }
}
