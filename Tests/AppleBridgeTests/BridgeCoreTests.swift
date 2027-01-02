import AppleBridgeControl
import Foundation
import Synchronization
import Testing

@testable import AppleBridge

struct Signed {
    let authorization: String
    let nonce: String

    init(
        plugin: String, key: BridgeKey, method: String = "GET", target: String, timestamp: Int64,
        nonce: String = BridgeSignature.makeNonce(), body: Data = Data()
    ) {
        let canonical = BridgeSignature.canonicalRequest(
            method: method, target: target, timestamp: timestamp, nonce: nonce, body: body)
        authorization = BridgeSignature.authorization(
            plugin: plugin, timestamp: timestamp, nonce: nonce, signature: BridgeSignature.sign(canonical, key: key))
        self.nonce = nonce
    }
}

struct ErrorReply: Decodable, Equatable {
    let error: String
    let reason: String?
}

@Suite struct BridgeCoreTests {
    static let now: Int64 = 1_764_936_000

    let temporary: TemporaryFolder
    let home: BridgeHome
    let remindersKey: BridgeKey
    let notesKey: BridgeKey
    let core: BridgeCore

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        let stores = try temporary.folder("Stores")
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        let approvals = Approvals(home: home)
        remindersKey = try approvals.approve(.appleReminders)
        notesKey = try approvals.approve(.appleNotes)
        core = Self.makeCore(home: home, stores: stores)
    }

    // The default list and the time zone are always given, so no test asks EventKit or the Mac.
    static func makeCore(
        home: BridgeHome, stores: URL, nonces: NonceCache = NonceCache(),
        clock: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: TimeInterval(now)) },
        defaultList: @escaping @Sendable () -> String? = { nil },
        timeZone: @escaping @Sendable () -> String = { "Europe/London" },
        limits: LibraryService.Limits = LibraryService.Limits(), notes: NotesReader? = nil,
        voiceMemos: VoiceMemosReader? = nil
    ) -> BridgeCore {
        let messages = AvailabilityMessages(programName: "Test Bridge")
        // Without a Notes folder of its own, a core reads one that is not there, never this Mac's.
        let notes =
            notes
            ?? NotesReader(
                folder: stores.appending(path: "No Notes", directoryHint: .isDirectory), messages: messages,
                allowed: { true })
        return BridgeCore(
            approvals: ApprovalsCache(approvals: Approvals(home: home)), reminders: .fixture(stores), notes: notes,
            voiceMemos: voiceMemos
                ?? VoiceMemosReader(
                    folder: stores.appending(path: "No Voice Memos", directoryHint: .isDirectory), messages: messages,
                    allowed: { true }),
            messages: messages,
            nonces: nonces,
            now: clock, defaultRemindersList: defaultList, timeZone: timeZone, libraryLimits: limits)
    }

    private func send(
        _ target: String, plugin: BridgePlugin = .appleReminders, key: BridgeKey? = nil, method: String = "GET",
        timestamp: Int64 = now, nonce: String = BridgeSignature.makeNonce(), core: BridgeCore? = nil
    ) async -> (BridgeAnswer, Signed) {
        let signed = Signed(
            plugin: plugin.rawValue, key: key ?? remindersKey, method: method, target: target, timestamp: timestamp,
            nonce: nonce)
        let answer = await (core ?? self.core).answer(
            method: method, target: target, authorization: [signed.authorization], body: Data())
        return (answer, signed)
    }

    private func isSigned(_ answer: BridgeAnswer, _ signed: Signed, key: BridgeKey? = nil) -> Bool {
        BridgeSignature.isValidResponse(
            header: answer.signature, nonce: signed.nonce, status: answer.status, body: answer.body,
            key: key ?? remindersKey)
    }

    private func error(_ answer: BridgeAnswer) -> String? {
        (try? JSONDecoder().decode(ErrorReply.self, from: answer.body))?.error
    }

    @Test func theListsPathReadsWithGetAndWritesWithPost() async throws {
        let (read, _) = await send("/v1/reminders/lists")
        #expect(read.status == 200)
        // This core has no write door, so a request that reaches the write path is answered as unsupported.
        let (write, signed) = await send("/v1/reminders/lists", method: "POST")
        #expect(write.status == 503)
        #expect(isSigned(write, signed))
        let (other, _) = await send("/v1/reminders/lists", method: "PUT")
        #expect(other.status == 405)
    }

    @Test func anAppStaysOpenOnlyForAPluginThatUsedTheBridgeInTheLastDay() async throws {
        let start = Date(timeIntervalSince1970: TimeInterval(Self.now))
        let clock = Mutex(start)
        let core = Self.makeCore(home: home, stores: try temporary.folder("Stores"), clock: { clock.withLock { $0 } })
        let (checked, _) = await send("/v1/status", plugin: .appleNotes, key: notesKey, core: core)
        #expect(checked.status == 200)
        #expect(!core.keepsAppOpen(for: .appleNotes))

        let (answer, _) = await send("/v1/none", plugin: .appleNotes, key: notesKey, core: core)
        #expect(answer.status == 404)
        let lastSecond = BridgeCore.appOpenAfterUse - 1
        clock.withLock { $0 = start.addingTimeInterval(lastSecond) }
        #expect(core.keepsAppOpen(for: .appleNotes))
        #expect(!core.keepsAppOpen(for: .appleReminders))
        let (late, _) = await send(
            "/v1/status", plugin: .appleNotes, key: notesKey, timestamp: Self.now + Int64(lastSecond), core: core)
        #expect(late.status == 200)
        clock.withLock { $0 = start.addingTimeInterval(BridgeCore.appOpenAfterUse) }
        #expect(!core.keepsAppOpen(for: .appleNotes))

        clock.withLock { $0 = start }
        _ = try Approvals(home: home).revoke(.appleNotes)
        #expect(!core.keepsAppOpen(for: .appleNotes))
    }

    @Test func helloNeedsNoKeyAndSaysNothingElse() async throws {
        let answer = await core.answer(method: "GET", target: "/v1/hello", authorization: [], body: Data())
        #expect(answer.status == 200)
        #expect(answer.signature == nil)
        #expect(String(data: answer.body, encoding: .utf8) == #"{"bridge":"apple-bridge","protocol":1}"#)

        let post = await core.answer(method: "POST", target: "/v1/hello", authorization: [], body: Data())
        #expect(post.status == 405)
    }

    @Test func anApprovedPluginReadsItsLists() async throws {
        let (answer, signed) = await send("/v1/reminders/lists")
        #expect(answer.status == 200)
        #expect(isSigned(answer, signed))
        let lists = try JSONDecoder().decode(RemindersLists.self, from: answer.body)
        #expect(lists.lists.count == 1)
    }

    @Test func statusAnswersForTheCallersOwnApp() async throws {
        let (reminders, signedReminders) = await send("/v1/status")
        #expect(reminders.status == 200)
        #expect(isSigned(reminders, signedReminders))
        let remindersStatus = try JSONDecoder().decode(AppStatus.self, from: reminders.body)
        #expect(remindersStatus.app == .reminders)
        #expect(remindersStatus.available)
        #expect(remindersStatus.permissions.fullDiskAccess == .granted)

        let (notes, signedNotes) = await send("/v1/status", plugin: .appleNotes, key: notesKey)
        #expect(isSigned(notes, signedNotes, key: notesKey))
        let notesStatus = try JSONDecoder().decode(AppStatus.self, from: notes.body)
        #expect(notesStatus.app == .notes)
        #expect(!notesStatus.available)
        #expect(notesStatus.reason == .storeMissing)
    }

    @Test func anotherAppsRouteIsWrongAppAndSigned() async {
        let (answer, signed) = await send("/v1/reminders/lists", plugin: .appleNotes, key: notesKey)
        #expect(answer.status == 403)
        #expect(error(answer) == "wrong_app")
        #expect(isSigned(answer, signed, key: notesKey))
    }

    @Test func anUnknownOrUnapprovedPluginIsNotApprovedAndUnsigned() async {
        for plugin in ["apple-calendar", "Apple-Reminders"] {
            let signed = Signed(plugin: plugin, key: remindersKey, target: "/v1/status", timestamp: Self.now)
            let answer = await core.answer(
                method: "GET", target: "/v1/status", authorization: [signed.authorization], body: Data())
            #expect(answer.status == 401)
            #expect(answer.signature == nil)
            #expect(error(answer) == "not_approved")
        }
        let (unapproved, _) = await send("/v1/status", plugin: .appleVoiceMemos)
        #expect(unapproved.status == 401)
        #expect(unapproved.signature == nil)
    }

    @Test func aKnownPluginWithABadSignatureGetsTheSameAnswerAsAnUnknownOne() async {
        let (badKey, _) = await send("/v1/status", key: notesKey)
        let unknown = await core.answer(
            method: "GET", target: "/v1/status",
            authorization: [
                Signed(plugin: "apple-calendar", key: notesKey, target: "/v1/status", timestamp: Self.now).authorization
            ],
            body: Data())
        #expect(badKey == unknown)

        let signed = Signed(plugin: "apple-reminders", key: remindersKey, target: "/v1/status", timestamp: Self.now)
        let otherTarget = await core.answer(
            method: "GET", target: "/v1/status?x=1", authorization: [signed.authorization], body: Data())
        #expect(otherTarget == unknown)
        let otherBody = await core.answer(
            method: "GET", target: "/v1/status", authorization: [signed.authorization], body: Data("x".utf8))
        #expect(otherBody == unknown)
    }

    @Test func aMissingMalformedOrRepeatedHeaderIsNotApproved() async {
        let signed = Signed(plugin: "apple-reminders", key: remindersKey, target: "/v1/status", timestamp: Self.now)
        for authorization in [[], ["Bearer token"], [signed.authorization, signed.authorization]] {
            let answer = await core.answer(
                method: "GET", target: "/v1/status", authorization: authorization, body: Data())
            #expect(answer.status == 401)
            #expect(answer.signature == nil)
        }
    }

    @Test func aStaleTimestampIsReplayAndSigned() async {
        for timestamp in [Self.now - 121, Self.now + 121, 0] {
            let (answer, signed) = await send("/v1/status", timestamp: timestamp)
            #expect(answer.status == 401)
            #expect(error(answer) == "replay")
            #expect(isSigned(answer, signed))
        }
        for timestamp in [Self.now - 120, Self.now + 120] {
            let (answer, _) = await send("/v1/status", timestamp: timestamp)
            #expect(answer.status == 200)
        }
    }

    @Test func aReusedNonceIsReplay() async {
        let nonce = BridgeSignature.makeNonce()
        let (first, _) = await send("/v1/status", nonce: nonce)
        #expect(first.status == 200)
        let (second, signed) = await send("/v1/status", nonce: nonce)
        #expect(second.status == 401)
        #expect(error(second) == "replay")
        #expect(isSigned(second, signed))
    }

    @Test func aNonceIsRecordedOnlyAfterTheSignatureVerifies() async {
        let nonce = BridgeSignature.makeNonce()
        let (forged, _) = await send("/v1/status", key: notesKey, nonce: nonce)
        #expect(forged.status == 401)
        let (genuine, _) = await send("/v1/status", nonce: nonce)
        #expect(genuine.status == 200)
    }

    @Test func aRevokedPluginIsRefusedOnTheNextRequest() async throws {
        let (before, _) = await send("/v1/status")
        #expect(before.status == 200)
        try Approvals(home: home).revoke(.appleReminders)
        let (after, _) = await send("/v1/status")
        #expect(after.status == 401)
        #expect(error(after) == "not_approved")

        let newKey = try Approvals(home: home).approve(.appleReminders)
        let (old, _) = await send("/v1/status")
        #expect(old.status == 401)
        let (renewed, _) = await send("/v1/status", key: newKey)
        #expect(renewed.status == 200)
    }

    @Test func anInvalidApprovalsFileRefusesEveryone() async throws {
        try Data("{ not json".utf8).write(to: home.approvalsFile)
        chmod(home.approvalsFile.path, 0o600)
        let (answer, _) = await send("/v1/status")
        #expect(answer.status == 401)
        #expect(error(answer) == "not_approved")

        try Data(#"{"plugins":{}}"#.utf8).write(to: home.approvalsFile)
        chmod(home.approvalsFile.path, 0o644)
        let (open, _) = await send("/v1/status")
        #expect(open.status == 401)
    }

    @Test func unknownRoutesAndMethodsAreSignedErrors() async {
        for (method, target, status, code) in [
            ("GET", "/v1/notes/folders", 404, "not_found"),
            ("GET", "/v1/reminders/lists/", 404, "not_found"),
            ("GET", "/v1/reminders", 404, "not_found"),
            ("PUT", "/v1/reminders/lists", 405, "method_not_allowed"),
            ("GET", "/v1/reminders/reminders", 405, "method_not_allowed"),
            ("DELETE", "/v1/status", 405, "method_not_allowed"),
        ] {
            let (answer, signed) = await send(target, method: method)
            #expect(answer.status == status, "\(method) \(target)")
            #expect(error(answer) == code)
            #expect(isSigned(answer, signed))
        }
    }

    @Test func aQueryIsSignedAndRoutedByPath() async {
        let (answer, signed) = await send("/v1/reminders/lists?kind=all")
        #expect(answer.status == 200)
        #expect(isSigned(answer, signed))
    }

    @Test func unavailableIsASigned503() async throws {
        let empty = try temporary.folder("Empty")
        let core = Self.makeCore(home: home, stores: empty)
        let (answer, signed) = await send("/v1/reminders/lists", core: core)
        #expect(answer.status == 503)
        #expect(isSigned(answer, signed))
        let reply = try JSONDecoder().decode(ErrorReply.self, from: answer.body)
        #expect(reply == ErrorReply(error: "unavailable", reason: "store_missing"))
        let json = try #require(String(data: answer.body, encoding: .utf8))
        #expect(json.contains(#""retry":false"#))
    }

    @Test func aFullNonceCacheRefusesRatherThanForgets() async throws {
        let stores = try temporary.folder("Stores")
        let core = Self.makeCore(home: home, stores: stores, nonces: NonceCache(capacity: 2))
        for _ in 0..<2 {
            let (answer, _) = await send("/v1/status", core: core)
            #expect(answer.status == 200)
        }
        let (full, signed) = await send("/v1/status", core: core)
        #expect(full.status == 429)
        #expect(error(full) == "rate_limited")
        #expect(isSigned(full, signed))
    }

    @Test func aPluginThatFillsItsNonceCacheLeavesAnotherServed() async throws {
        let stores = try temporary.folder("Stores")
        let core = Self.makeCore(home: home, stores: stores, nonces: NonceCache(capacity: 2))
        for _ in 0..<2 {
            let (answer, _) = await send("/v1/status", core: core)
            #expect(answer.status == 200)
        }
        let (full, _) = await send("/v1/status", core: core)
        #expect(full.status == 429)

        let (other, signed) = await send("/v1/status", plugin: .appleNotes, key: notesKey, core: core)
        #expect(other.status == 200)
        #expect(isSigned(other, signed, key: notesKey))
    }

    @Test func statusDeniesFullDiskAccessWhenTheReadWasDeniedInsideAListableFolder() async throws {
        let stores = try temporary.folder("Stores")
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        store.close()
        #expect(chmod(store.url.path, 0o000) == 0)
        defer { chmod(store.url.path, 0o600) }
        let core = Self.makeCore(home: home, stores: stores)

        let (answer, _) = await send("/v1/status", core: core)

        let status = try JSONDecoder().decode(AppStatus.self, from: answer.body)
        #expect(status.reason == .fullDiskAccess)
        #expect(status.permissions.fullDiskAccess == .denied)
        #expect(Access.folder(stores) == .granted)
    }
}

@Suite struct NonceCacheTests {
    @Test func eachPluginHasItsOwnCapacity() {
        let cache = NonceCache(capacity: 1, window: 120)
        #expect(cache.record(plugin: "p", nonce: "a", timestamp: 1000, now: 1000) == .recorded)
        #expect(cache.record(plugin: "p", nonce: "b", timestamp: 1000, now: 1000) == .full)
        #expect(cache.record(plugin: "q", nonce: "a", timestamp: 1000, now: 1000) == .recorded)
        #expect(cache.record(plugin: "q", nonce: "a", timestamp: 1000, now: 1000) == .reused)
    }

    @Test func dropsOnlyNoncesOutsideTheWindow() {
        let cache = NonceCache(capacity: 2, window: 120)
        #expect(cache.record(plugin: "p", nonce: "a", timestamp: 1000, now: 1000) == .recorded)
        #expect(cache.record(plugin: "p", nonce: "c", timestamp: 1000, now: 1000) == .recorded)
        #expect(cache.record(plugin: "p", nonce: "a", timestamp: 1000, now: 1000) == .reused)
        #expect(cache.record(plugin: "p", nonce: "b", timestamp: 1100, now: 1100) == .full)
        #expect(cache.record(plugin: "p", nonce: "b", timestamp: 1121, now: 1121) == .recorded)
        #expect(cache.record(plugin: "p", nonce: "c", timestamp: 1121, now: 1121) == .recorded)
        #expect(cache.record(plugin: "p", nonce: "b", timestamp: 1121, now: 1121) == .reused)
    }
}
