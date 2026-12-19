import AppleBridgeControl
import Foundation
import Testing

@testable import AppleBridge

@Suite struct BridgeServerTests {
    let temporary: TemporaryFolder
    let home: BridgeHome
    let stores: URL
    let key: BridgeKey

    init() throws {
        temporary = try TemporaryFolder()
        home = BridgeHome(folder: try temporary.folder("Home"))
        stores = try temporary.folder("Stores")
        let store = try ReminderStore(folder: stores, name: "Data-\(UUID().uuidString).sqlite")
        try store.list(account: try store.account())
        key = try Approvals(home: home).approve(.appleReminders)
    }

    private func configuration(
        port: Int = 0, requestTimeout: Duration = .seconds(10), maximumConnections: Int = 32
    ) -> BridgeConfiguration {
        var configuration = BridgeConfiguration(
            home: home, port: port, programName: "Test Bridge", remindersStores: stores,
            notesFolder: stores.appending(path: "No Notes", directoryHint: .isDirectory))
        configuration.requestTimeout = requestTimeout
        configuration.maximumConnections = maximumConnections
        return configuration
    }

    private func withBridge(
        _ configuration: BridgeConfiguration? = nil, _ body: (RunningBridge) async throws -> Void
    ) async throws {
        let configuration = configuration ?? self.configuration()
        let bridge = try await RunningBridge.start(configuration)
        do {
            try await body(bridge)
        } catch {
            await bridge.stop()
            throw error
        }
        await bridge.stop()
    }

    private func exchange(_ port: Int, _ request: String) async throws -> RawResponse? {
        let connection = try RawConnection(port: port)
        try connection.send(request)
        return await connection.receive()
    }

    @Test func aSignedReadWorksOverHTTP() async throws {
        try await withBridge { bridge in
            let client = BridgeClient(port: bridge.port)
            #expect(try await client.hello() == 1)
            let reply = try await client.get("/v1/reminders/lists", plugin: .appleReminders, key: key)
            #expect(reply.status == 200)
            #expect(try JSONDecoder().decode(RemindersLists.self, from: reply.body).lists.count == 1)
            let query = try await client.get("/v1/status?verbose=1", plugin: .appleReminders, key: key)
            #expect(query.status == 200)
        }
    }

    @Test func everySignedErrorCarriesTheSignatureHeader() async throws {
        let notesKey = try Approvals(home: home).approve(.appleNotes)
        try await withBridge { bridge in
            let client = BridgeClient(port: bridge.port)
            let wrongApp = try await client.get("/v1/reminders/lists", plugin: .appleNotes, key: notesKey)
            #expect(wrongApp.status == 403)
            let missing = try await client.get("/v1/reminders/items", plugin: .appleReminders, key: key)
            #expect(missing.status == 404)
            let stale = try await client.get(
                "/v1/status", plugin: .appleReminders, key: key, now: Date().addingTimeInterval(-600))
            #expect(stale.status == 401)
        }
    }

    @Test func anUnsignedRefusalIsReportedAsRefused() async throws {
        try await withBridge { bridge in
            let client = BridgeClient(port: bridge.port)
            await #expect(throws: BridgeClient.Failure.refused(status: 401, error: "not_approved")) {
                try await client.get("/v1/status", plugin: .appleReminders, key: BridgeKey.generate())
            }
        }
    }

    @Test func nothingListeningIsUnreachable() async throws {
        let bridge = try await RunningBridge.start(configuration())
        let port = bridge.port
        await bridge.stop()
        let client = BridgeClient(port: port, timeout: .seconds(2))
        do {
            _ = try await client.hello()
            Issue.record("a stopped bridge answered")
        } catch {
            guard case .unreachable = error else {
                Issue.record("expected unreachable, got \(error)")
                return
            }
        }
    }

    @Test func helloOverRawHTTP() async throws {
        try await withBridge { bridge in
            let response = try #require(
                try await exchange(bridge.port, "GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(bridge.port)\r\n\r\n"))
            #expect(response.status == 200)
            #expect(response.header("Content-Type") == "application/json")
            #expect(response.header("Cache-Control") == "no-store")
            #expect(response.header("MarfaBridge-Signature") == nil)
        }
    }

    @Test func anOriginHeaderIsRefusedBeforeRouting() async throws {
        try await withBridge { bridge in
            for origin in ["http://example.com", "null", "http://127.0.0.1:\(bridge.port)"] {
                let response = try #require(
                    try await exchange(
                        bridge.port,
                        "GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(bridge.port)\r\nOrigin: \(origin)\r\n\r\n"))
                #expect(response.status == 403)
                #expect(response.error == "forbidden_origin")
            }
        }
    }

    @Test func anyHostButTheBridgesIsRefused() async throws {
        try await withBridge { bridge in
            let port = bridge.port
            for hosts in [
                [], ["localhost:\(port)"], ["127.0.0.1"], ["127.0.0.1:\(port + 1)"], ["evil.example:\(port)"],
                ["127.0.0.1:\(port)", "127.0.0.1:\(port)"], ["evil.example", "127.0.0.1:\(port)"],
                ["127.0.0.1:\(port)", "evil.example"], ["[::1]:\(port)"],
            ] {
                let headerLines = hosts.map { "Host: \($0)\r\n" }.joined()
                let response = try #require(try await exchange(port, "GET /v1/hello HTTP/1.1\r\n\(headerLines)\r\n"))
                #expect(response.status == 403, "\(hosts)")
                #expect(response.error == "forbidden_origin")
            }
        }
    }

    @Test func aTargetThatCouldBeReadTwoWaysIsRefused() async throws {
        try await withBridge { bridge in
            let port = bridge.port
            for target in [
                "/v1/reminders/../notes/x", "/v1/reminders/./lists/..", "/v1/reminders%2Flists",
                "/v1/reminders%2flists",
                "/v1/%2E%2E/status", "//v1/status", "/v1//status", "/v1/hello#top", "/v1\\hello",
                "http://127.0.0.1:\(port)/v1/hello", "http://evil.example/v1/hello", "*", "v1/hello",
            ] {
                let response = try #require(
                    try await exchange(port, "GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"), "\(target)")
                #expect(response.status == 400, "\(target)")
                // NIO's parser refuses some targets itself; Hummingbird then answers an empty 400.
                #expect(response.error == "bad_target" || response.body.isEmpty, "\(target)")
            }
        }
    }

    @Test func aChunkedOversizedOrBodiedGetIsRefused() async throws {
        try await withBridge { bridge in
            let port = bridge.port
            let host = "Host: 127.0.0.1:\(port)\r\n"
            let cases: [(String, Int, String)] = [
                (
                    "POST /v1/status HTTP/1.1\r\n\(host)Transfer-Encoding: chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n", 400,
                    "bad_request"
                ),
                ("POST /v1/status HTTP/1.1\r\n\(host)Content-Length: 65537\r\n\r\n", 413, "too_large"),
                ("GET /v1/status HTTP/1.1\r\n\(host)Content-Length: 5\r\n\r\nhello", 400, "bad_request"),
                ("GET /v1/hello HTTP/1.0\r\n\(host)\r\n", 400, "bad_request"),
            ]
            for (request, status, code) in cases {
                let response = try #require(try await exchange(port, request))
                #expect(response.status == status, "\(request)")
                #expect(response.error == code, "\(request)")
                #expect(response.header("Connection") == "close")
            }
        }
    }

    @Test func conflictingContentLengthsNeverReachTheRoutes() async throws {
        try await withBridge { bridge in
            let port = bridge.port
            for lengths in ["Content-Length: 1\r\nContent-Length: 2\r\n", "Content-Length: 1\r\nContent-Length: 1\r\n"]
            {
                let connection = try RawConnection(port: port)
                try connection.send("POST /v1/status HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(lengths)\r\nx")
                #expect(await connection.receive()?.status == 400)
            }
        }
    }

    @Test func aConnectionServesSeveralRequests() async throws {
        try await withBridge { bridge in
            let connection = try RawConnection(port: bridge.port)
            for _ in 0..<3 {
                try connection.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(bridge.port)\r\n\r\n")
                #expect(await connection.receive()?.status == 200)
            }
        }
    }

    // The witness is the connection that sends in time and is answered.
    @Test func aRequestThatDoesNotArriveInTimeClosesTheConnection() async throws {
        try await withBridge(configuration(requestTimeout: .milliseconds(500))) { bridge in
            let slow = try RawConnection(port: bridge.port, receiveTimeout: .seconds(5))
            try slow.send("GET /v1/hello HTTP/1.1\r\n")
            let start = ContinuousClock.now
            #expect(await slow.isClosed())
            #expect(ContinuousClock.now - start < .seconds(4))

            let idle = try RawConnection(port: bridge.port, receiveTimeout: .seconds(5))
            try idle.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(bridge.port)\r\n\r\n")
            #expect(await idle.receive()?.status == 200)
            #expect(await idle.isClosed())
        }
    }

    // The witness is the third connection being answered once another closes.
    @Test func connectionsBeyondTheCapWait() async throws {
        try await withBridge(configuration(maximumConnections: 2)) { bridge in
            let port = bridge.port
            let first = try RawConnection(port: port)
            let second = try RawConnection(port: port)
            try first.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            #expect(await first.receive()?.status == 200)
            try second.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            #expect(await second.receive()?.status == 200)

            let third = try RawConnection(port: port, receiveTimeout: .milliseconds(500))
            try third.send("GET /v1/hello HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            #expect(await third.receive() == nil)
            first.close()
            let answer = await third.receiveAgain(attempts: 10)
            #expect(answer?.status == 200)
        }
    }

    @Test func aPortInUseIsTriedAgainAndNeverMovedFrom() async throws {
        let holder = try PortHolder()
        let (states, continuation) = AsyncStream.makeStream(of: BridgeServer.State.self)
        var configuration = configuration(port: holder.port)
        configuration.portRetryInterval = .milliseconds(100)
        let server = BridgeServer(configuration: configuration) { continuation.yield($0) }
        let running = Task {
            defer { continuation.finish() }
            try await server.run()
        }
        var seen: [BridgeServer.State] = []
        for await state in states {
            seen.append(state)
            if seen.count == 2 { holder.close() }
            if case .running = state { break }
        }
        running.cancel()
        try await running.value
        #expect(seen == [.portInUse(holder.port), .portInUse(holder.port), .running(port: holder.port)])
    }

    @Test func theServerListensOnLoopbackOnly() async throws {
        try await withBridge { bridge in
            let output = try Self.run(
                "/usr/sbin/lsof", ["-nP", "-a", "-p", "\(getpid())", "-iTCP:\(bridge.port)", "-sTCP:LISTEN"])
            #expect(output.contains("127.0.0.1:\(bridge.port)"))
            #expect(!output.contains("*:\(bridge.port)"))
        }
    }

    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

extension RawConnection {
    // Keeps reading through receive timeouts, for an answer that is expected but delayed.
    func receiveAgain(attempts: Int) async -> RawResponse? {
        for _ in 0..<attempts {
            if let response = await receive() { return response }
        }
        return nil
    }
}
