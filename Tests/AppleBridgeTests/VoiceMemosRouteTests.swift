import AppleBridgeControl
import Foundation
import Testing

@testable import AppleBridge

private struct VoiceMemosPage: Decodable {
    let folders: [VoiceMemosFolder]
    let recordings: [VoiceMemosRecording]
    let next: String?
    let revision: String
}

@Suite struct VoiceMemosRouteTests {
    static let now = Date(timeIntervalSince1970: TimeInterval(BridgeCoreTests.now))

    let temporary: TemporaryFolder
    let home: BridgeHome
    let fixture: VoiceMemosFixture
    let voiceMemosKey: BridgeKey
    let notesKey: BridgeKey

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        fixture = try VoiceMemosFixture(in: temporary)
        let approvals = Approvals(home: home)
        voiceMemosKey = try approvals.approve(.appleVoiceMemos)
        notesKey = try approvals.approve(.appleNotes)
    }

    private func core(limits: LibraryService.Limits = LibraryService.Limits(), reader: VoiceMemosReader? = nil) throws
        -> BridgeCore
    {
        BridgeCoreTests.makeCore(
            home: home, stores: try temporary.folder("Stores"), limits: limits,
            voiceMemos: reader ?? fixture.reader())
    }

    private func get(
        _ target: String, _ core: BridgeCore, plugin: BridgePlugin = .appleVoiceMemos, method: String = "GET"
    ) async -> BridgeAnswer {
        let key = plugin == .appleVoiceMemos ? voiceMemosKey : notesKey
        let signed = Signed(
            plugin: plugin.rawValue, key: key, method: method, target: target,
            timestamp: Int64(core.now().timeIntervalSince1970))
        let answer = await core.answer(
            method: method, target: target, authorization: [signed.authorization], body: Data())
        #expect(
            BridgeSignature.isValidResponse(
                header: answer.signature, nonce: signed.nonce, status: answer.status, body: answer.body, key: key),
            "\(target) answered \(answer.status) without a valid signature")
        return answer
    }

    private func page(_ target: String, _ core: BridgeCore) async throws -> VoiceMemosPage {
        let answer = await get(target, core)
        try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        return try JSONDecoder().decode(VoiceMemosPage.self, from: answer.body)
    }

    private func error(_ answer: BridgeAnswer) -> ErrorReply? {
        try? JSONDecoder().decode(ErrorReply.self, from: answer.body)
    }

    private func fill(_ count: Int) throws {
        try fixture.folder(key: 1, uuid: "F1", name: "Folder")
        for index in 1...count {
            try fixture.recording(
                key: Int64(index), id: String(format: "R%03d", index), title: "Recording \(index)", folder: 1,
                path: "\(index).m4a")
            try fixture.audio("\(index).m4a", transcript: VoiceMemosFixture.transcript(["Word \(index)"]))
        }
    }

    @Test func theLibraryIsServedInTheWireFormat() async throws {
        try fixture.folder(key: 1, uuid: "5e7a", name: "Legacy")
        try fixture.recording(key: 1, id: "9b20", title: "New Recording 158", folder: 1, path: "a.m4a")
        try fixture.recording(key: 2, id: "0002", path: "b.m4a", date: nil, duration: nil)
        try fixture.audio("a.m4a", transcript: VoiceMemosFixture.transcript(["Hello"]))
        let core = try core()

        let answer = await get("/v1/voice-memos/library", core)

        #expect(answer.status == 200 && answer.contentType == "application/json")
        let page = try JSONDecoder().decode(VoiceMemosPage.self, from: answer.body)
        #expect(
            page.recordings.map(\.id) == ["0002", "9B20"] && page.folders.map(\.id) == ["5E7A"] && page.next == nil)
        let json = String(decoding: answer.body, as: UTF8.self)
        #expect(
            json.hasPrefix(#"{"folders":[{"id":"5E7A","name":"Legacy"}],"next":null,"recordings":[{"changed":null,"#))
        #expect(
            json.contains(#""duration":null"#) && json.contains(#""locale":null"#) && json.contains(#""recorded":null"#)
        )
        #expect(json.contains(#""transcriptState":"unknown""#) && json.contains(#""transcriptState":"present""#))
        #expect(page.revision == (try await fixture.reader().revision()))
    }

    @Test func theRevisionRouteAnswersWhatTheLibraryCarries() async throws {
        try fill(2)
        let core = try core()

        let answer = await get("/v1/voice-memos/revision", core)

        #expect(answer.status == 200)
        let value = try JSONDecoder().decode(LibraryRevision.self, from: answer.body).revision
        #expect(value == (try await page("/v1/voice-memos/library", core)).revision)
        try fixture.update(1, "ZENCRYPTEDTITLE = 'Changed'")
        let changed = try JSONDecoder().decode(
            LibraryRevision.self, from: await get("/v1/voice-memos/revision", core).body
        ).revision
        #expect(changed != value)
    }

    @Test func pagesHoldASnapshotWithTheFoldersAndRevisionOnEveryPage() async throws {
        try fill(12)
        var limits = LibraryService.Limits()
        limits.pageBytes = 900
        let core = try core(limits: limits)

        var pages = [try await page("/v1/voice-memos/library", core)]
        while let next = pages[pages.count - 1].next {
            #expect(pages.count < 20)
            pages.append(try await page("/v1/voice-memos/library?page=\(next)", core))
        }

        #expect(pages.count > 2)
        #expect(pages.flatMap(\.recordings).map(\.id) == (1...12).map { String(format: "R%03d", $0) })
        #expect(Set(pages.map(\.revision)).count == 1 && pages.allSatisfy { $0.folders.map(\.id) == ["F1"] })
        #expect(pages.dropLast().allSatisfy { $0.next != nil } && pages.last?.next == nil)

        // The snapshot stays the one first read, though the library has moved on.
        let first = try await page("/v1/voice-memos/library", core)
        try fixture.update(1, "ZEVICTIONDATE = 700000000")
        let token = try #require(first.next)
        #expect(try await page("/v1/voice-memos/library?page=\(token)", core).revision == first.revision)
    }

    @Test func aPageOfASnapshotNoLongerHeldIsExpired() async throws {
        try fill(6)
        var limits = LibraryService.Limits()
        limits.pageBytes = 400
        let clock = Clock(Self.now)
        let core = BridgeCoreTests.makeCore(
            home: home, stores: try temporary.folder("Stores"), clock: { clock.value }, limits: limits,
            voiceMemos: fixture.reader())
        let first = try await page("/v1/voice-memos/library", core)
        let token = try #require(first.next)

        for target in ["page=nonsense", "page=\(token)9", "page=other.1", "page=\(token.split(separator: ".")[0]).x"] {
            let answer = await get("/v1/voice-memos/library?\(target)", core)
            #expect(answer.status == 409 && error(answer)?.error == "snapshot_expired", "\(target)")
        }
        #expect(await get("/v1/voice-memos/library?page=\(token)", core).status == 200)

        clock.value = Self.now.addingTimeInterval(121)
        let expired = await get("/v1/voice-memos/library?page=\(token)", core)
        #expect(expired.status == 409 && error(expired)?.error == "snapshot_expired")
    }

    @Test func anotherAppsPluginIsRefusedAsWrongAppAndMethodsOtherThanGetAreRefused() async throws {
        try fill(1)
        let core = try core()

        for target in ["/v1/voice-memos/library", "/v1/voice-memos/revision"] {
            let answer = await get(target, core, plugin: .appleNotes)
            #expect(answer.status == 403 && error(answer)?.error == "wrong_app", "\(target)")
            #expect(await get(target, core, method: "POST").status == 405, "\(target)")
        }
        let reminders = await get("/v1/reminders/library", core)
        #expect(reminders.status == 403 && error(reminders)?.error == "wrong_app")
        #expect(await get("/v1/voice-memos/other", core).status == 404)
        #expect(await get("/v1/voice-memos/library", core).status == 200)
    }

    @Test func anUnreadableStoreIsAnAnswerOf503WithItsReasonNeverAnEmptyLibrary() async throws {
        let nowhere = VoiceMemosReader(
            folder: temporary.url.appending(path: "Nowhere"),
            messages: AvailabilityMessages(programName: "Test Bridge"),
            allowed: { true })
        let core = try core(reader: nowhere)

        for target in ["/v1/voice-memos/library", "/v1/voice-memos/revision"] {
            let answer = await get(target, core)
            #expect(answer.status == 503, "\(target)")
            #expect(error(answer)?.reason == "store_missing", "\(target)")
        }
    }

    // MARK: Status

    private func status(_ core: BridgeCore) async throws -> AppStatus {
        let answer = await get("/v1/status", core)
        #expect(answer.status == 200)
        return try JSONDecoder().decode(AppStatus.self, from: answer.body)
    }

    @Test func statusSaysVoiceMemosIsAvailableAndReadable() async throws {
        try fill(1)

        let status = try await status(try core())

        #expect(status.app == .voiceMemos && status.available && status.reason == nil && status.message == nil)
        #expect(status.permissions.fullDiskAccess == .granted)
        #expect(status.capabilities.isEmpty && status.writeLimit == nil)
    }

    @Test func statusSaysWhyVoiceMemosIsUnavailable() async throws {
        #expect(chmod(fixture.database.path, 0o000) == 0)
        defer { chmod(fixture.database.path, 0o600) }

        let denied = try await status(try core())
        #expect(!denied.available && denied.reason == .fullDiskAccess)
        #expect(denied.permissions.fullDiskAccess == .denied)

        let nowhere = VoiceMemosReader(
            folder: temporary.url.appending(path: "Nowhere"),
            messages: AvailabilityMessages(programName: "Test Bridge"),
            allowed: { true })
        let missing = try await status(try core(reader: nowhere))
        #expect(!missing.available && missing.reason == .storeMissing)
        #expect(missing.permissions.fullDiskAccess == .unknown)
    }

    @Test func statusSaysTheShapeIsUnknown() async throws {
        try fixture.execute("ALTER TABLE ZCLOUDRECORDING DROP COLUMN ZPATH")

        let shaped = try await status(try core())

        #expect(!shaped.available && shaped.reason == .storeShape && shaped.permissions.fullDiskAccess == .granted)
    }
}

private final class Clock: @unchecked Sendable {
    var value: Date
    init(_ value: Date) { self.value = value }
}
