import AppleBridgeObjC
import Foundation
import Testing

// The Objective-C target's own decisions, which need no ReminderKit and no store.
@Suite struct ReminderKitProbeTests {
    @Test func aSectionIsRefusedOnlyOnAReminderTheChangeLeavesASubtask() {
        #expect(ABSectionLeftOnSubtask(false, false, true))
        #expect(ABSectionLeftOnSubtask(true, true, false))
        #expect(!ABSectionLeftOnSubtask(true, false, true))
        #expect(!ABSectionLeftOnSubtask(false, false, false))
    }

    @Test func theSubtasksProbeAsksForEverySelectorAParentWriteCalls() {
        let required = ABReminderKit.requiredSelectors(forAction: "subtasks")
        #expect(required.contains("REMReminder -storage"))
        #expect(required.contains("REMReminderStorage -parentReminderID"))
    }
}
