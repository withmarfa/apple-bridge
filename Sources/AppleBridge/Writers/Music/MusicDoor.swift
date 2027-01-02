import AppleBridgeControl
import Foundation

// Every Music route: the library, its revision and artwork, and the writes.
final class MusicDoor: Sendable {
    let service: MusicService
    let engine: MusicWriteEngine
    let queue: WriteQueue

    init(service: MusicService, engine: MusicWriteEngine, queue: WriteQueue) {
        self.service = service
        self.engine = engine
        self.queue = queue
    }

    var messages: AvailabilityMessages { engine.messages }
    var access: MusicAccess { service.reader.access }

    struct Reply: Sendable {
        let status: Int
        let body: Data
        var contentType = "application/json"
    }

    func answer(_ route: MusicRoute, method: String, target: String, body: Data, plugin: BridgePlugin) async -> Reply {
        guard method == route.method else {
            return Reply(
                status: 405,
                body: Answer.errorBody(code: "method_not_allowed", message: "Use \(route.method) for this route."))
        }
        switch route {
        case .library:
            guard let token = BridgeCore.query("page", in: target) else {
                return await read { () async throws(Unavailable) in try await self.service.firstPage(for: plugin) }
            }
            guard let page = service.page(token, for: plugin) else {
                return Reply(
                    status: 409,
                    body: Answer.errorBody(
                        code: "snapshot_expired",
                        message: "The bridge no longer holds that read of the library. Read it again from the start."))
            }
            return Reply(status: 200, body: page)
        case .revision:
            return await read { () async throws(Unavailable) in
                Answer.encode(LibraryRevision(revision: try await self.revision()))
            }
        case .artwork(let album):
            do throws(Unavailable) {
                let service = service
                let answer = try await NotesFiles.answer(to: target) { offset, length throws(Unavailable) in
                    try await service.artwork(album: album, offset: offset, length: length)
                }
                return Reply(status: answer.status, body: answer.body, contentType: answer.contentType)
            } catch {
                return unavailable(error)
            }
        default:
            let command: MusicWriteCommand
            do throws(InvalidRequest) {
                guard let parsed = try route.command(from: body) else {
                    return Reply(
                        status: 404, body: Answer.errorBody(code: "not_found", message: "The bridge has no such route.")
                    )
                }
                command = parsed
            } catch {
                return reply(.refused(.invalidRequest, error.message))
            }
            return reply(await write(command))
        }
    }

    // Starts finishing an unfinished change when it finds one.
    func revision() async throws(Unavailable) -> String {
        do throws(Unavailable) {
            return try await service.revision()
        } catch {
            if error.reason == .musicWriting { recover() }
            throw error
        }
    }

    func write(_ command: MusicWriteCommand) async -> WriteAnswer {
        let engine = self.engine
        switch await queue.run(key: "music \(command.kind) \(command.request)", { engine.perform(command) }) {
        case .finished(let answer):
            return answer
        case .inFlight:
            return .musicOutcomeUnknown
        case .neverStarted:
            Log.music.notice("A \(command.kind, privacy: .public) never started before the deadline")
            return .unavailable(messages.writeBusy())
        case .unknown:
            Log.music.error("A \(command.kind, privacy: .public) did not finish before the deadline")
            return .musicOutcomeUnknown
        }
    }

    // Finishes a change the bridge started and didn't finish, on the write queue.
    func recover() {
        let engine = self.engine
        Task { _ = await queue.run(key: "music recover") { engine.recover() } }
    }

    func capabilities(automation: AutomationAccess) -> Capabilities {
        var capabilities = Capabilities.none
        if !limitIsReadable {
            capabilities.off["write"] =
                WriteEngine.limitUnreadable + " Correct or remove limits.json in the bridge's folder, or set the "
                + "limit again with apple-bridge limit."
        } else if automation != .granted {
            capabilities.off["write"] = messages.musicAutomation(automation).message
        } else {
            capabilities.on.insert("write")
        }
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        if access.readsPublished() {
            capabilities.on.insert("published")
        } else if major == 27 {
            capabilities.off["published"] =
                "This update of macOS doesn't show which playlists are published to Apple Music, so the bridge "
                + "changes no playlist. Update the bridge."
        } else {
            capabilities.off["published"] =
                "The bridge tells playlists published to Apple Music apart only on macOS 27, and this Mac runs macOS "
                + "\(major), so it changes no playlist. Update the bridge."
        }
        return capabilities
    }

    func writeLimit() -> AppStatus.WriteLimit {
        do {
            return AppStatus.WriteLimit(
                playlists: try engine.limit.lists()?.sorted(), readable: true, refused: engine.outsideLimit.value)
        } catch {
            return AppStatus.WriteLimit(readable: false, refused: engine.outsideLimit.value)
        }
    }

    private var limitIsReadable: Bool {
        do {
            _ = try engine.limit.lists()
            return true
        } catch {
            return false
        }
    }

    // Music's scripting answers only while Music is open.
    func keepMusicRunning() {
        guard !access.isRunning() else { return }
        Log.music.info("Opening Music in the background")
        access.launch()
    }

    func selfTest(request: String) async -> SelfTestReport {
        await queue.exclusive {
            var test = MusicSelfTest(engine: self.engine)
            return test.run(request: request)
        }
    }

    private func read(_ body: @escaping @Sendable () async throws(Unavailable) -> Data) async -> Reply {
        do throws(Unavailable) {
            return Reply(status: 200, body: try await body())
        } catch {
            if error.reason == .musicWriting { recover() }
            return unavailable(error)
        }
    }

    private func unavailable(_ error: Unavailable) -> Reply {
        Log.music.notice("Music unavailable: \(error.reason.rawValue, privacy: .public)")
        return Reply(status: 503, body: Answer.unavailableBody(error))
    }

    private func reply(_ answer: WriteAnswer) -> Reply {
        Reply(status: answer.status, body: Answer.encode(answer.body))
    }
}
