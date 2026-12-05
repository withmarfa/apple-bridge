import Foundation
import Testing

@testable import AppleBridge

// Reads this Mac's own Reminders store, so it runs only when asked and only from a terminal that has
// Full Disk Access. It prints counts and kinds, never a name.
//
//     APPLE_BRIDGE_REAL_STORE=1 swift test --filter RealStoreTests
//
// `APPLE_BRIDGE_REAL_STORE_EXPECT` adds the counts to compare, such as
// `stores=4,lists=8,groups=3,smart=13,shared=1,activeAccounts=2`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["APPLE_BRIDGE_REAL_STORE"] == "1"))
struct RealStoreTests {
    @Test func theListsReaderReadsTheRealStore() throws {
        let reader = RemindersReader(messages: AvailabilityMessages(programName: "the test runner"))
        let files = try reader.storeFiles()
        let result = try reader.lists()

        let accountIDs = Set(result.accounts.map(\.id))
        let groupIDs = Set(result.lists.filter { $0.kind == .group }.map(\.id))
        #expect(accountIDs.count == result.accounts.count)
        #expect(Set(result.lists.map(\.id)).count == result.lists.count)
        #expect(result.lists.allSatisfy { $0.account.map(accountIDs.contains) ?? true })
        #expect(result.lists.allSatisfy { $0.group.map(groupIDs.contains) ?? true })
        #expect(result.lists.allSatisfy { ($0.kind == .smart) == ($0.smartType != nil) })

        let counts: [String: Int] = [
            "stores": files.count,
            "lists": result.lists.filter { $0.kind == .list }.count,
            "groups": groupIDs.count,
            "smart": result.lists.filter { $0.kind == .smart }.count,
            "shared": result.lists.filter(\.shared).count,
            "grouped": result.lists.filter { $0.group != nil }.count,
            "unnamed": result.lists.filter { $0.name == nil }.count,
            "accounts": result.accounts.count,
            "activeAccounts": result.accounts.filter(\.active).count,
            "icloudAccounts": result.accounts.filter { $0.kind == .icloud }.count,
            "listsWithoutAccount": result.lists.filter { $0.account == nil }.count,
        ]
        print("Real store:", counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
        #expect(counts["activeAccounts", default: 0] >= 1)

        let expected = ProcessInfo.processInfo.environment["APPLE_BRIDGE_REAL_STORE_EXPECT"] ?? ""
        for pair in expected.split(separator: ",") {
            let parts = pair.split(separator: "=")
            guard parts.count == 2, let value = Int(parts[1]) else {
                Issue.record("APPLE_BRIDGE_REAL_STORE_EXPECT has a malformed entry: \(pair)")
                continue
            }
            #expect(counts[String(parts[0])] == value, "\(parts[0])")
        }
    }
}
