import AppleBridgeControl
import Darwin
import Foundation
import Testing

@Suite struct BridgeStatusTests {
    let temporary: TemporaryFolder
    let home: BridgeHome

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
    }

    @Test func noStatusAPartOfOneOrAnotherVersionsIsNone() throws {
        #expect(BridgeStatus.read(home: home) == nil)

        let status = BridgeStatus.current()
        try status.write(to: home)
        let data = try Data(contentsOf: home.statusFile)
        #expect(BridgeStatus.read(home: home) == status)

        try home.writeAtomically(data.prefix(data.count / 2), to: home.statusFile)
        #expect(BridgeStatus.read(home: home) == nil)

        let other = String(decoding: data, as: UTF8.self).replacingOccurrences(
            of: #""format" : 1"#, with: #""format" : 2"#)
        try home.writeAtomically(Data(other.utf8), to: home.statusFile)
        #expect(BridgeStatus.read(home: home) == nil)
    }

    @Test func aNewerBridgesStatusIsReadWithoutWhatThisVersionDoesntKnow() throws {
        let status = BridgeStatus.current()
        try status.write(to: home)
        var newer = try #require(try home.object(in: home.statusFile))
        newer["mood"] = "fine"
        newer["approved"] = ["apple-reminders", "apple-calendar"]
        newer["permissions"] = ["reminders": "granted", "calendars": "granted", "notes": "sometimes"]
        try home.store(newer, in: home.statusFile)

        let read = try #require(BridgeStatus.read(home: home))

        #expect(read.isCurrent() && read.server == status.server)
        #expect(read.approved == [.appleReminders])
        #expect(read.permissions == [.remindersFullAccess: .granted, .notesControl: .unknown])

        for server in [["paused": ["until": "tomorrow"]], ["running": [:]]] as [[String: [String: String]]] {
            newer["server"] = server
            try home.store(newer, in: home.statusFile)
            let read = try #require(BridgeStatus.read(home: home))
            #expect(read.isCurrent() && read.server == .unknown && read.pid == status.pid)
        }
    }

    @Test func aStatusIsCurrentWhileItsProcessRunsItsProgramAndItIsRecent() throws {
        #expect(BridgeStatus.current().isCurrent())
        #expect(!BridgeStatus.current(pid: try exitedProcess()).isCurrent())
        #expect(!BridgeStatus.current(pid: 1).isCurrent())
        #expect(!BridgeStatus.current(updatedAt: Date().addingTimeInterval(-60)).isCurrent())
        #expect(!BridgeStatus.current(updatedAt: Date().addingTimeInterval(60)).isCurrent())
    }

    @Test func fiveStartsInTwoMinutesIsABridgeThatKeepsStopping() {
        let now = Date()
        let starts = (0..<5).map { now.addingTimeInterval(TimeInterval(-25 * $0)) }
        #expect(BridgeStatus.current(recentStarts: starts).keepsStopping(now: now))
        #expect(!BridgeStatus.current(recentStarts: Array(starts.prefix(4))).keepsStopping(now: now))
        #expect(!BridgeStatus.current(recentStarts: starts).keepsStopping(now: now.addingTimeInterval(30)))
    }
}

@Suite struct BridgeRequestsTests {
    let temporary: TemporaryFolder
    let home: BridgeHome
    let requests: BridgeRequests

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        requests = BridgeRequests(home: home)
    }

    private func waiting() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.requestsFolder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }
    }

    private func request(
        _ ask: BridgeRequests.Ask, id: String = UUID().uuidString, askedAt: Date = Date(), named name: String? = nil
    ) throws {
        try BridgeHome.preparePrivateFolder(home.requestsFolder)
        let request: [String: Any] = [
            "id": id, "ask": try JSONSerialization.jsonObject(with: JSONEncoder().encode(ask)),
            "askedAt": askedAt.ISO8601Format(),
        ]
        try home.writeAtomically(
            try JSONSerialization.data(withJSONObject: request),
            to: home.requestsFolder.appending(path: "\(name ?? id).json"))
    }

    // Answers each request with its own ask, until cancelled.
    private func answering(_ status: BridgeStatus) -> Task<Void, Never> {
        let requests = requests
        return Task {
            while !Task.isCancelled {
                if let request = requests.takeNext() {
                    try? requests.answer(request, with: .init(status: status, message: "\(request.ask)"))
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    @Test func noRunningBridgeMeansNoRequestIsLeft() async throws {
        await #expect(throws: BridgeRequestError.notRunning) { try await requests.ask(.refresh) }
        try BridgeStatus.current(pid: try exitedProcess()).write(to: home)
        await #expect(throws: BridgeRequestError.notRunning) { try await requests.ask(.refresh) }

        #expect(waiting().isEmpty)
    }

    @Test func aRequestNoOneTakesIsWithdrawnWhenTheWaitEnds() async throws {
        try BridgeStatus.current().write(to: home)
        let requests = requests
        let asking = Task { try await requests.ask(.refresh, waitingUpTo: .seconds(1)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(waiting().count == 1)

        await #expect(throws: BridgeRequestError.timedOut) { try await asking.value }

        #expect(waiting().isEmpty)
    }

    @Test func aRequestIsWithdrawnWhenTheAskerIsCancelled() async throws {
        try BridgeStatus.current().write(to: home)
        let requests = requests
        let asking = Task { try await requests.ask(.refresh) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(waiting().count == 1)

        asking.cancel()

        await #expect(throws: BridgeRequestError.cancelled) { try await asking.value }
        #expect(waiting().isEmpty)
    }

    @Test func aBridgeThatStopsWhileAskedIsNotWaitedFor() async throws {
        try BridgeStatus.current().write(to: home)
        let requests = requests
        let asking = Task { try await requests.ask(.refresh, waitingUpTo: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(300))

        try BridgeStatus.current(pid: try exitedProcess()).write(to: home)

        // The witness: an ask that waited out its limit would throw `timedOut` instead.
        await #expect(throws: BridgeRequestError.notRunning) { try await asking.value }
        #expect(waiting().isEmpty)
    }

    @Test func twoAsksAtOnceEachGetTheirOwnReply() async throws {
        let status = BridgeStatus.current()
        try status.write(to: home)
        let bridge = answering(status)
        defer { bridge.cancel() }

        let requests = requests
        async let first = requests.ask(.permission(.remindersFullAccess))
        async let second = requests.ask(.selfTest(.notes))
        let (one, two) = try await (first, second)

        #expect(one.message == "\(BridgeRequests.Ask.permission(.remindersFullAccess))")
        #expect(two.message == "\(BridgeRequests.Ask.selfTest(.notes))")
        #expect(one.status == status)
        #expect(waiting().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.repliesFolder.path).isEmpty)
    }

    @Test func requestsAreTakenOldestFirstAndOnlyOnce() throws {
        let first = UUID().uuidString
        let second = UUID().uuidString
        try request(.refresh, id: first)
        let past = timeval(tv_sec: Int(Date().timeIntervalSince1970) - 30, tv_usec: 0)
        utimes(home.requestsFolder.appending(path: "\(first).json").path, [past, past])
        try request(.selfTest(.music), id: second)

        #expect(requests.takeNext()?.id == first)
        #expect(requests.takeNext()?.id == second)
        #expect(requests.takeNext() == nil)
    }

    @Test func oldMisnamedAndMismatchedRequestsAreNotAnswered() throws {
        let lowercase = UUID().uuidString.lowercased()
        try request(.refresh, askedAt: Date().addingTimeInterval(-BridgeRequests.requestLifetime - 1))
        try request(.refresh, id: lowercase)
        try request(.refresh, named: UUID().uuidString)
        let fresh = UUID().uuidString
        try request(.refresh, id: fresh)

        #expect(requests.takeNext()?.id == fresh)
        #expect(requests.takeNext() == nil)
        #expect(waiting() == ["\(lowercase).json"])
    }

    @Test func oldRepliesAndRequestsAreSweptAndNewOnesKept() throws {
        try BridgeHome.preparePrivateFolder(home.repliesFolder)
        let old = home.repliesFolder.appending(path: "\(UUID().uuidString).json")
        let new = home.repliesFolder.appending(path: "\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: old)
        try Data("{}".utf8).write(to: new)
        let past = timeval(tv_sec: Int(Date().timeIntervalSince1970 - BridgeRequests.replyLifetime) - 10, tv_usec: 0)
        utimes(old.path, [past, past])

        requests.sweep()

        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: new.path))
    }

    @Test func aRequestsFolderThatIsALinkIsRefused() async throws {
        try BridgeStatus.current().write(to: home)
        let elsewhere = try temporary.folder("Elsewhere")
        try FileManager.default.createSymbolicLink(at: home.requestsFolder, withDestinationURL: elsewhere)

        await #expect(throws: BridgeRequestError.self) { try await requests.ask(.refresh, waitingUpTo: .seconds(1)) }

        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }
}

extension BridgeStatus {
    // A status as this test process would write it while serving.
    static func current(
        pid: Int32 = getpid(), updatedAt: Date = Date(), recentStarts: [Date] = [],
        server: Server = .running(port: 54321)
    ) -> BridgeStatus {
        let updatedAt = Date(timeIntervalSince1970: updatedAt.timeIntervalSince1970.rounded(.down))
        return BridgeStatus(
            pid: pid, startedAt: updatedAt, updatedAt: updatedAt, recentStarts: recentStarts, program: .running(),
            port: 54321, server: server, permissions: [.remindersFullAccess: .granted], musicSignedIn: nil,
            approved: [.appleReminders])
    }
}

// The process ID of a process that has exited.
func exitedProcess() throws -> Int32 {
    let process = try Process.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
    process.waitUntilExit()
    return process.processIdentifier
}
