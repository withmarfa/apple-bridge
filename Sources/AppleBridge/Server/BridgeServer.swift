import AppleBridgeControl
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import ServiceLifecycle
import Synchronization

/// Where the bridge listens and what it reads.
public struct BridgeConfiguration: Sendable {
    public var home: BridgeHome
    /// The port on 127.0.0.1; 0 picks a free one, for tests.
    public var port: Int
    public var remindersStores: URL
    public var notesFolder: URL
    public var voiceMemosFolder: URL
    /// The program that holds the permissions, as messages name it, such as "Marfa Apple Bridge".
    public var programName: String
    public var maximumConnections = 32
    public var portRetryInterval: Duration = .seconds(30)
    /// How often the bridge rewrites its status, and how often it checks its permissions in a new process for 60
    /// times this after a request; each check after that waits twice as long, up to 360 times this.
    public var checkInterval: Duration = .seconds(10)
    public var requestTimeout: Duration = .seconds(10)
    public var storeBusyTimeout: Duration = .seconds(2)
    /// How the bridge reaches Notes to write to it; `nil` turns Notes writes off.
    public var notesWriting: NotesWriting?
    /// How the bridge reaches Music; `nil` turns the Music routes off.
    public var musicAccess: MusicAccess?

    public init(
        home: BridgeHome, port: Int, programName: String, remindersStores: URL = RemindersReader.defaultStoresFolder,
        notesFolder: URL = NotesReader.defaultFolder,
        voiceMemosFolder: URL = VoiceMemosReader.defaultFolder, notesWriting: NotesWriting? = nil,
        musicAccess: MusicAccess? = nil
    ) {
        self.notesWriting = notesWriting
        self.musicAccess = musicAccess
        self.home = home
        self.port = port
        self.programName = programName
        self.remindersStores = remindersStores
        self.notesFolder = notesFolder
        self.voiceMemosFolder = voiceMemosFolder
    }
}

/// The bridge's HTTP server, on 127.0.0.1 only.
///
/// A port another program holds is reported as ``State/portInUse(_:)`` and tried again every
/// ``BridgeConfiguration/portRetryInterval``; the bridge never moves to another port on its own.
public final class BridgeServer: Sendable {
    public enum State: Sendable, Equatable {
        case starting
        case running(port: Int)
        case portInUse(Int)
        case failed(String)
        case stopped
    }

    public let configuration: BridgeConfiguration
    let core: BridgeCore
    private let stateBox = Mutex<State>(.starting)
    private let onStateChange: @Sendable (State) -> Void

    public init(configuration: BridgeConfiguration, onStateChange: @escaping @Sendable (State) -> Void = { _ in }) {
        self.configuration = configuration
        self.onStateChange = onStateChange
        let messages = AvailabilityMessages(programName: configuration.programName)
        let approvals = ApprovalsCache(approvals: Approvals(home: configuration.home))
        let reader = RemindersReader(
            storesFolder: configuration.remindersStores, messages: messages,
            busyTimeout: configuration.storeBusyTimeout, allowed: { approvals.allows(.reminders) })
        let notes = NotesReader(
            folder: configuration.notesFolder, messages: messages, busyTimeout: configuration.storeBusyTimeout,
            allowed: { approvals.allows(.notes) })
        let voiceMemos = VoiceMemosReader(
            folder: configuration.voiceMemosFolder, messages: messages, busyTimeout: configuration.storeBusyTimeout,
            allowed: { approvals.allows(.voiceMemos) })
        let rich = ReminderKitWriter()
        let gate = WriteGate(missing: { rich.missing($0) })
        let remindersApproval = WriteApproval(reader.allowed)
        var remindersStore = reader
        remindersStore.allowed = remindersApproval.allows
        let engine = WriteEngine(
            store: remindersStore, basic: EventKitWriter(), rich: rich, gate: gate,
            limit: PluginWriteLimit(limits: WriteLimits(home: configuration.home), plugin: .appleReminders),
            journal: WriteJournal(home: configuration.home), messages: messages,
            approval: remindersApproval)
        let notesWrites = configuration.notesWriting.map { system in
            let approval = WriteApproval(notes.allowed)
            var reader = notes
            reader.allowed = approval.allows
            return NotesWriteDoor(
                engine: NotesWriteEngine(
                    reader: reader, system: system.limited(to: approval.allows),
                    limit: PluginWriteLimit(limits: WriteLimits(home: configuration.home), plugin: .appleNotes),
                    journal: WriteJournal(home: configuration.home),
                    record: NotesShortcutFile(home: configuration.home), approval: approval),
                queue: WriteQueue(label: "so.marfa.apple-bridge.notes-writes"))
        }
        let music = configuration.musicAccess.map { access in
            let reader = MusicReader(access: access, messages: messages, allowed: { approvals.allows(.music) })
            let approval = WriteApproval { approvals.allows(.music) }
            let changes = MusicChangeFile(home: configuration.home)
            let service = MusicService(
                reader: reader, pending: changes, baseline: MusicBaselineFile(home: configuration.home),
                now: { Date() })
            return MusicDoor(
                service: service,
                engine: MusicWriteEngine(
                    reader: MusicReader(access: access, messages: messages, allowed: approval.allows),
                    limit: PluginWriteLimit(limits: WriteLimits(home: configuration.home), plugin: .appleMusic),
                    journal: WriteJournal(home: configuration.home), changes: changes,
                    deleted: MusicDeletedFile(home: configuration.home),
                    baseline: MusicBaselineFile(home: configuration.home), approval: approval,
                    changed: { service.libraryChanged() }),
                queue: WriteQueue(
                    label: "so.marfa.apple-bridge.music-writes", deadline: BridgeProtocol.musicWriteDeadline))
        }
        self.core = BridgeCore(
            approvals: approvals, reminders: reader, notes: notes,
            voiceMemos: voiceMemos, messages: messages,
            writes: WriteDoor(engine: engine, gate: gate, queue: WriteQueue()),
            notesWrites: notesWrites, music: music)
    }

    public var state: State { stateBox.withLock { $0 } }

    /// The status the bridge would answer a plugin of `app` with, unavailable while none is approved.
    public func status(for app: BridgedApp) async -> AppStatus {
        await core.status(for: app)
    }

    /// The self-test of every change the bridge makes to `app`, in lists or folders of its own, whether or not a
    /// plugin for the app is approved.
    public func selfTest(_ app: BridgedApp, request: String) async -> SelfTestReport {
        let core = self.core
        let ran: SelfTestReport? = await core.approvals.allowing(app) {
            switch app {
            case .reminders: await core.writes?.selfTest(request: request)
            case .notes: await core.notesWrites?.selfTest(request: request)
            case .music: await core.music?.selfTest(request: request)
            case .voiceMemos: nil
            }
        }
        return ran
            ?? SelfTestReport(
                request: request, passed: false,
                checks: [.init(name: "Writes", passed: false, detail: core.messages.notWriting(app).message)],
                system: AvailabilityMessages.systemVersion, finishedAt: Date())
    }

    /// Serves until the task is cancelled.
    public func run() async throws {
        let core = self.core
        let following = Task { await core.followApprovals() }
        defer { following.cancel() }
        let notesOpen = Task {
            guard let notesWrites = core.notesWrites else { return }
            while !Task.isCancelled {
                if core.keepsAppOpen(for: .appleNotes) {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .utility).async {
                            notesWrites.keepNotesRunning()
                            continuation.resume()
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer { notesOpen.cancel() }
        let musicOpen = Task {
            guard let music = core.music else { return }
            while !Task.isCancelled {
                if core.keepsAppOpen(for: .appleMusic) {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .utility).async {
                            music.keepMusicRunning()
                            continuation.resume()
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer { musicOpen.cancel() }
        while true {
            let group = serviceGroup()
            do {
                try await withTaskCancellationHandler {
                    try await group.run()
                } onCancel: {
                    Task { await group.triggerGracefulShutdown() }
                }
                setState(.stopped)
                return
            } catch let error as IOError where error.errnoCode == EADDRINUSE {
                Log.server.error("Port \(self.configuration.port) is in use by another program")
                setState(.portInUse(configuration.port))
            } catch {
                Log.server.error("The server stopped: \(String(describing: error), privacy: .public)")
                setState(.failed(String(describing: error)))
                throw error
            }
            do {
                try await Task.sleep(for: configuration.portRetryInterval)
            } catch {
                setState(.stopped)
                return
            }
        }
    }

    private func serviceGroup() -> ServiceGroup {
        let expectedHost: @Sendable () -> String? = { [self] in
            guard case .running(let port) = state else { return nil }
            return "127.0.0.1:\(port)"
        }
        let requestTimeout = TimeAmount.nanoseconds(
            configuration.requestTimeout.components.seconds * 1_000_000_000
                + configuration.requestTimeout.components.attoseconds / 1_000_000_000)
        var logger = Logger(label: Log.subsystem)
        logger.logLevel = .critical
        let application = Application(
            responder: BridgeResponder(core: core),
            server: HTTPServerBuilder { responder in
                BridgeHTTP1Channel(responder: responder, expectedHost: expectedHost, requestTimeout: requestTimeout)
            },
            configuration: ApplicationConfiguration(
                address: .hostname("127.0.0.1", port: configuration.port),
                serverName: nil,
                reuseAddress: true,
                availableConnectionsDelegate: MaximumAvailableConnections(
                    configuration.maximumConnections, logger: logger)
            ),
            onServerRunning: { [weak self] channel in
                let port = channel.localAddress?.port ?? 0
                Log.server.info("Listening on 127.0.0.1:\(port)")
                self?.setState(.running(port: port))
            },
            logger: logger
        )
        return ServiceGroup(services: [application], gracefulShutdownSignals: [], logger: logger)
    }

    private func setState(_ state: State) {
        stateBox.withLock { $0 = state }
        onStateChange(state)
    }
}

struct BridgeResponder: HTTPResponder {
    typealias Context = BasicRequestContext

    let core: BridgeCore

    func respond(to request: Request, context: Context) async throws -> Response {
        let body: Data
        do {
            body = Data(try await request.body.collect(upTo: BridgeProtocol.maximumRequestBody).readableBytesView)
        } catch {
            return Self.response(
                BridgeAnswer(
                    status: 413, body: Answer.errorBody(code: "too_large", message: "The request body is too large."),
                    signature: nil))
        }
        let answer = await core.answer(
            method: request.method.rawValue,
            target: request.head.path ?? "",
            authorization: request.headers[values: .authorization],
            body: body)
        return Self.response(answer)
    }

    private static let signatureField = HTTPField.Name(BridgeProtocol.responseSignatureHeader)

    static func response(_ answer: BridgeAnswer) -> Response {
        var headers: HTTPFields = [.contentType: answer.contentType, .cacheControl: "no-store"]
        if let signature = answer.signature, let field = signatureField {
            headers[field] = signature
        }
        return Response(
            status: HTTPResponse.Status(code: answer.status),
            headers: headers,
            body: ResponseBody(byteBuffer: ByteBuffer(bytes: answer.body)))
    }
}

struct BridgeHTTP1Channel: ServerChildChannel, HTTPChannelHandler {
    typealias Value = NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>

    let responder: HTTPChannelHandler.Responder
    let expectedHost: @Sendable () -> String?
    let requestTimeout: TimeAmount

    func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
        channel.eventLoop.makeCompletedFuture {
            var limits = NIOHTTPDecoderLimitConfiguration()
            limits.maxHeaderFieldSize = 8 * 1024
            limits.maxHeaderListSize = 32 * 1024
            limits.maxHeaderFieldCount = 64
            try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                withPipeliningAssistance: false,
                withErrorHandling: false,
                withOutboundHeaderValidation: false,
                withEncoderConfiguration: .init(),
                withDecoderLimitConfiguration: limits
            )
            try channel.pipeline.syncOperations.addHandler(
                RequestGuard(expectedHost: expectedHost, requestTimeout: requestTimeout))
            try channel.pipeline.syncOperations.addHandler(HTTP1ToHTTPServerCodec(secure: false))
            try channel.pipeline.syncOperations.addHandler(HTTPConnectionStateHandler(idleTimeout: nil, logger: logger))
            return try NIOAsyncChannel(
                wrappingChannelSynchronously: channel,
                configuration: .init(isOutboundHalfClosureEnabled: true)
            )
        }
    }

    func handle(value: Value, logger: Logger) async {
        await handleHTTP(asyncChannel: value, logger: logger)
    }
}
