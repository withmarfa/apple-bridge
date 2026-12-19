import AppleBridgeControl
import Foundation
import Testing

@testable import AppleBridge

@Suite struct SelfTestTests {
    let door = DoorUnderTest()

    private func run() -> SelfTestReport {
        var test = SelfTest(door: door.door())
        return test.run(request: "self-test")
    }

    private func checks(_ report: SelfTestReport, _ names: [String]) -> [Bool] {
        names.map { name in report.checks.first { $0.name == name }?.passed ?? false }
    }

    @Test func aPassingSelfTestTurnsAnActionThatWasOffBackOn() {
        door.gate.turnOff(.flag)
        let report = run()
        #expect(checks(report, ["Flag", "Clear the flag"]) == [true, true])
        #expect(door.gate.offMessage(.flag) == nil)
    }

    @Test func aChangeStepThatFailsKeepsItsActionOff() {
        door.gate.turnOff(.flag)
        // Reminders keeps the flag of the changed reminder whatever the change asks.
        door.reminders.with {
            $0.afterSave = { state, id in
                guard let reminder = state.reminders[id], reminder.title == "Self-test reminder, changed",
                    !reminder.flagged
                else { return }
                state.reminders[id] = reminder.with { $0.flagged = true }
            }
        }
        let report = run()
        #expect(checks(report, ["Flag"]) == [true])
        #expect(door.gate.offMessage(.flag) != nil)
    }

    @Test func aFailingSelfTestTurnsNothingOff() {
        door.reminders.with { $0.dropped = [.tags] }
        let report = run()
        #expect(checks(report, ["Tags"]) == [false])
        #expect(door.gate.offMessage(.tags) == nil)
    }

    @Test func aMissingSelectorStillKeepsAnActionOff() {
        door.reminders.with { $0.missing[.flag] = ["REMReminderChangeItem -flaggedContext"] }
        _ = run()
        #expect(door.gate.offMessage(.flag) != nil)
    }

    @Test func itWritesOnlyInTheListsItMakesAndDeletesThem() {
        let before = door.reminders.with { $0.lists }
        let report = run()
        #expect(report.checks.first { $0.name == "Delete the test's lists and reminders" }?.passed == true)
        #expect(door.reminders.with { $0.lists } == before)
        #expect(door.reminders.with { $0.reminders.isEmpty })
    }
}
