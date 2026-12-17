import Foundation
import Testing

@testable import AppleBridge

@Suite struct AppleEventsTests {
    @Test func aRunningProgramIsFoundWithItsStartUntilItEnds() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        let started = Date()
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }

        let start = try #require(AppleEvents.processes(running: "/bin/sleep")[child.processIdentifier])
        #expect(abs(start.timeIntervalSince(started)) < 5)
        child.terminate()
        child.waitUntilExit()
        #expect(AppleEvents.processes(running: "/bin/sleep")[child.processIdentifier] == nil)
    }
}
