import CoreServices
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

@Suite struct BridgeStopTests {
    private static func quitEvent(reason: OSType?, asParameter: Bool = false) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        if let reason {
            let value = NSAppleEventDescriptor(typeCode: reason)
            if asParameter {
                event.setParam(value, forKeyword: AEKeyword(kAEQuitReason))
            } else {
                event.setAttribute(value, forKeyword: AEKeyword(kAEQuitReason))
            }
        }
        return event
    }

    @Test(arguments: [
        OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAERestart), OSType(kAEShowRestartDialog),
        OSType(kAEShutDown), OSType(kAEShowShutdownDialog),
    ])
    func aQuitBecauseTheSessionEndsStopsTheBridge(reason: OSType) {
        #expect(StopSignal.Request(quitReason: reason) == .stop)
        #expect(StopSignal.Request(quitEvent: Self.quitEvent(reason: reason)) == .stop)
        #expect(StopSignal.Request(quitEvent: Self.quitEvent(reason: reason, asParameter: true)) == .stop)
    }

    @Test func anyOtherQuitRestartsTheBridge() {
        #expect(StopSignal.Request(quitReason: nil) == .restart)
        #expect(StopSignal.Request(quitReason: OSType(kAEQuitAll)) == .restart)
        #expect(StopSignal.Request(quitEvent: Self.quitEvent(reason: nil)) == .restart)
        #expect(StopSignal.Request(quitEvent: nil) == .restart)
    }

    @Test func aStopOutranksARestart() {
        let signal = StopSignal()
        #expect(signal.requested == nil)
        signal.request(.restart)
        #expect(signal.requested == .restart)
        signal.request(.stop)
        signal.request(.restart)
        #expect(signal.requested == .stop)
    }

    @Test func aRequestMadeBeforeTheBridgeListensStillStopsIt() {
        let signal = StopSignal()
        let heard = Mutex(0)
        signal.request(.restart)
        signal.whenRequested { heard.withLock { $0 += 1 } }
        #expect(heard.withLock(\.self) == 1)
        signal.request(.stop)
        #expect(heard.withLock(\.self) == 2)
    }

    @Test func aRestartRequestExitsForLaunchdToStartTheBridgeAgain() {
        #expect(BridgeTool.exit(after: .stopped, requested: .restart, underLaunchd: true) == .restart)
        #expect(BridgeTool.exit(after: .stopped, requested: .restart, underLaunchd: false) == .success)
        #expect(BridgeTool.exit(after: .stopped, requested: .stop, underLaunchd: true) == .success)
        #expect(BridgeTool.exit(after: .stopped, requested: nil, underLaunchd: true) == .success)
        #expect(BridgeTool.exit(after: .restart, requested: .stop, underLaunchd: true) == .restart)
        #expect(BridgeTool.exit(after: .failed, requested: .restart, underLaunchd: true) == .failure)
    }
}
