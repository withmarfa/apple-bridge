import AppleBridgeControl
import Foundation
import Synchronization

struct BridgeAnswer: Sendable, Equatable {
    let status: Int
    let body: Data
    // The `MarfaBridge-Signature` value; every answer after a request's signature verifies has one.
    let signature: String?
    var contentType = "application/json"
}

enum Route: CaseIterable {
    case status
    case remindersLists
    case remindersLibrary
    case remindersRevision
    case notesAccounts
    case notesLibrary
    case notesRevision
    case notesFile
    case voiceMemosLibrary
    case voiceMemosRevision

    static let notesFilesPrefix = "/v1/notes/files/"

    var path: String {
        switch self {
        case .status: "/v1/status"
        case .remindersLists: "/v1/reminders/lists"
        case .remindersLibrary: "/v1/reminders/library"
        case .remindersRevision: "/v1/reminders/revision"
        case .notesAccounts: "/v1/notes/accounts"
        case .notesLibrary: "/v1/notes/library"
        case .notesRevision: "/v1/notes/revision"
        case .notesFile: Self.notesFilesPrefix + "{id}"
        case .voiceMemosLibrary: "/v1/voice-memos/library"
        case .voiceMemosRevision: "/v1/voice-memos/revision"
        }
    }

    var method: String { "GET" }

    // `nil`: any approved plugin, answered for its own app.
    var app: BridgedApp? {
        switch self {
        case .status: nil
        case .remindersLists, .remindersLibrary, .remindersRevision: .reminders
        case .notesAccounts, .notesLibrary, .notesRevision, .notesFile: .notes
        case .voiceMemosLibrary, .voiceMemosRevision: .voiceMemos
        }
    }

    static func matching(path: String) -> Route? {
        attachment(in: path) == nil ? allCases.first { $0.path == path } : .notesFile
    }

    static func attachment(in path: String) -> String? {
        guard path.hasPrefix(notesFilesPrefix) else { return nil }
        let id = path.dropFirst(notesFilesPrefix.count)
        guard (1...64).contains(id.count), id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else {
            return nil
        }
        return String(id)
    }
}

// Authenticates, routes and answers one request whose head `RequestGuard` already accepted.
final class BridgeCore: Sendable {
    let approvals: ApprovalsCache
    let nonces: NonceCache
    let reminders: RemindersReader
    let notes: NotesReader
    let voiceMemos: VoiceMemosReader
    let library: LibraryService
    let notesLibrary: NotesService
    let voiceMemosLibrary: VoiceMemosService
    let writes: WriteDoor?
    let notesWrites: NotesWriteDoor?
    let music: MusicDoor?
    let messages: AvailabilityMessages
    let now: @Sendable () -> Date
    private let lastUsed = Mutex<[BridgePlugin: Date]>([:])

    init(
        approvals: ApprovalsCache, reminders: RemindersReader, notes: NotesReader, voiceMemos: VoiceMemosReader,
        messages: AvailabilityMessages, nonces: NonceCache = NonceCache(), writes: WriteDoor? = nil,
        notesWrites: NotesWriteDoor? = nil, music: MusicDoor? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        defaultRemindersList: @escaping @Sendable () -> String? = Access.defaultRemindersList,
        timeZone: @escaping @Sendable () -> String = Access.timeZone,
        libraryLimits: LibraryService.Limits = LibraryService.Limits()
    ) {
        self.approvals = approvals
        self.nonces = nonces
        self.reminders = reminders
        self.notes = notes
        self.voiceMemos = voiceMemos
        self.writes = writes
        self.notesWrites = notesWrites
        self.music = music
        self.library = LibraryService(
            reader: reminders, defaultList: { approvals.allows(.reminders) ? defaultRemindersList() : nil },
            timeZone: timeZone, now: now, limits: libraryLimits)
        self.notesLibrary = NotesService(reader: notes, now: now, limits: libraryLimits)
        self.voiceMemosLibrary = VoiceMemosService(reader: voiceMemos, now: now, limits: libraryLimits)
        self.messages = messages
        self.now = now
    }

    static let appOpenAfterUse: TimeInterval = 24 * 60 * 60

    func keepsAppOpen(for plugin: BridgePlugin) -> Bool {
        guard case .success(let approved) = approvals.current(), approved[plugin] != nil,
            let used = lastUsed.withLock({ $0[plugin] })
        else { return false }
        return now().timeIntervalSince(used) < Self.appOpenAfterUse
    }

    static let approvalsInterval: Duration = .seconds(1)

    // Starts what an approved app needs, and forgets what was read of an app whose approval is taken back or replaced.
    // An app with no approval is forgotten on every pass, since a read that was under way can keep something after
    // the first.
    func followApprovals() async {
        var followed: [BridgePlugin: Approval] = [:]
        var stopObserving: (@Sendable () -> Void)?
        while !Task.isCancelled {
            let approved = (try? approvals.current().get()) ?? [:]
            for plugin in BridgePlugin.allCases {
                let changed = approved[plugin] != followed[plugin]
                if approved[plugin] == nil || (changed && followed[plugin] != nil) { forget(plugin) }
                guard changed else { continue }
                switch plugin.app {
                case .notes where approved[plugin] != nil: notesLibrary.warm()
                case .music:
                    stopObserving?()
                    stopObserving = nil
                    if approved[plugin] != nil, let music {
                        music.recover()
                        stopObserving = music.access.observe { music.service.libraryChanged() }
                    }
                case .reminders, .notes, .voiceMemos: break
                }
            }
            followed = approved
            try? await Task.sleep(for: Self.approvalsInterval)
        }
        stopObserving?()
    }

    private func forget(_ plugin: BridgePlugin) {
        lastUsed.withLock { $0[plugin] = nil }
        switch plugin.app {
        case .reminders: library.forget()
        case .notes:
            // A write reads its note back only once every attachment of the note has its hash.
            notesLibrary.forget(hashes: notesWrites?.engine.approval.isWriting != true)
            notesWrites?.engine.answers.forget()
        case .voiceMemos: voiceMemosLibrary.forget()
        case .music: music?.service.forget()
        }
    }

    func answer(method: String, target: String, authorization: [String], body: Data) async -> BridgeAnswer {
        let path = String(target.prefix { $0 != "?" })
        if path == "/v1/hello" {
            guard method == "GET" else {
                return unsigned(405, "method_not_allowed", "Use GET for this route.")
            }
            return BridgeAnswer(
                status: 200, body: Answer.encode(Hello(bridge: "apple-bridge", protocol: BridgeProtocol.version)),
                signature: nil)
        }

        let caller: Caller
        switch authenticate(method: method, target: target, authorization: authorization, body: body) {
        case .refused(let answer): return answer
        case .verified(let verified): caller = verified
        }
        if Route.matching(path: path) != .status { lastUsed.withLock { $0[caller.plugin] = now() } }
        let answer = await answer(method: method, path: path, target: target, body: body, caller: caller)
        // The approval may have ended meanwhile. A write that was made, or may have been, is answered all the same.
        let tellsOfAWrite = method == WriteRoute.method && [200, 504].contains(answer.status)
        guard tellsOfAWrite || isApproved(caller) else { return notApproved }
        return answer
    }

    private func isApproved(_ caller: Caller) -> Bool {
        guard case .success(let approved) = approvals.current() else { return false }
        return approved[caller.plugin]?.key == caller.key
    }

    private func answer(
        method: String, path: String, target: String, body: Data, caller: Caller
    ) async -> BridgeAnswer {
        // `/v1/reminders/lists` is a read with GET and a write with POST.
        if let write = WriteRoute.matching(path: path), method == WriteRoute.method || Route.matching(path: path) == nil
        {
            return await answer(write, method: method, body: body, caller: caller)
        }
        if let write = NotesWriteRoute.matching(path: path) {
            return await answer(write, method: method, body: body, caller: caller)
        }
        if let route = MusicRoute.matching(path: path) {
            guard caller.plugin.app == .music else {
                Log.auth.notice("Refused \(caller.plugin.rawValue, privacy: .public) on another app's route")
                return caller.sign(
                    403,
                    Answer.errorBody(
                        code: "wrong_app", message: "This plugin may reach \(caller.plugin.app.displayName) only."))
            }
            guard let music else { return caller.sign(503, Answer.unavailableBody(messages.notWriting(.music))) }
            let reply = await music.answer(route, method: method, target: target, body: body, plugin: caller.plugin)
            return caller.sign(reply.status, reply.body, contentType: reply.contentType)
        }
        guard let route = Route.matching(path: path) else {
            return caller.sign(404, Answer.errorBody(code: "not_found", message: "The bridge has no such route."))
        }
        guard method == route.method else {
            return caller.sign(
                405, Answer.errorBody(code: "method_not_allowed", message: "Use \(route.method) for this route."))
        }
        if let app = route.app, app != caller.plugin.app {
            Log.auth.notice("Refused \(caller.plugin.rawValue, privacy: .public) on another app's route")
            return caller.sign(
                403,
                Answer.errorBody(
                    code: "wrong_app", message: "This plugin may reach \(caller.plugin.app.displayName) only."))
        }

        switch route {
        case .status:
            return caller.sign(200, Answer.encode(await status(for: caller.plugin.app)))
        case .remindersLists:
            let reader = reminders
            return caller.sign(await Self.read { () throws(Unavailable) in Answer.encode(try reader.lists()) })
        case .remindersLibrary:
            let library = library
            let plugin = caller.plugin
            guard let token = Self.query("page", in: target) else {
                return caller.sign(await Self.read { () throws(Unavailable) in try library.firstPage(for: plugin) })
            }
            guard let page = library.page(token, for: plugin) else {
                return caller.sign(
                    409,
                    Answer.errorBody(
                        code: "snapshot_expired",
                        message: "The bridge no longer holds that read of the library. Read it again from the start."))
            }
            return caller.sign(200, page)
        case .remindersRevision:
            let library = library
            return caller.sign(
                await Self.read { () throws(Unavailable) in
                    Answer.encode(LibraryRevision(revision: try library.revision()))
                })
        case .notesAccounts, .notesLibrary, .notesRevision, .notesFile:
            return await answerNotes(route, path: path, target: target, caller: caller)
        case .voiceMemosLibrary, .voiceMemosRevision:
            return await answerVoiceMemos(route, target: target, caller: caller)
        }
    }

    private func answerNotes(_ route: Route, path: String, target: String, caller: Caller) async -> BridgeAnswer {
        do throws(Unavailable) {
            switch route {
            case .notesAccounts:
                return caller.sign(200, Answer.encode(NotesAccounts(accounts: try await notes.accounts())))
            case .notesRevision:
                return caller.sign(200, Answer.encode(LibraryRevision(revision: try await notesLibrary.revision())))
            case .notesLibrary:
                guard let token = Self.query("page", in: target) else {
                    return caller.sign(200, try await notesLibrary.firstPage(for: caller.plugin))
                }
                guard let page = notesLibrary.page(token, for: caller.plugin) else {
                    return caller.sign(
                        409,
                        Answer.errorBody(
                            code: "snapshot_expired",
                            message:
                                "The bridge no longer holds that read of the library. Read it again from the start."))
                }
                return caller.sign(200, page)
            case .notesFile:
                guard let id = Route.attachment(in: path) else {
                    return caller.sign(
                        404, Answer.errorBody(code: "not_found", message: "The bridge has no such route."))
                }
                let notes = notes
                let answer = try await NotesFiles.answer(to: target) { offset, length throws(Unavailable) in
                    try await notes.file(id: id, offset: offset, length: length)
                }
                return caller.sign(answer.status, answer.body, contentType: answer.contentType)
            default:
                return caller.sign(404, Answer.errorBody(code: "not_found", message: "The bridge has no such route."))
            }
        } catch {
            Log.notes.notice("Notes unavailable: \(error.reason.rawValue, privacy: .public)")
            return caller.sign(503, Answer.unavailableBody(error))
        }
    }

    private func answerVoiceMemos(_ route: Route, target: String, caller: Caller) async -> BridgeAnswer {
        do throws(Unavailable) {
            if route == .voiceMemosRevision {
                return caller.sign(
                    200, Answer.encode(LibraryRevision(revision: try await voiceMemosLibrary.revision())))
            }
            guard let token = Self.query("page", in: target) else {
                return caller.sign(200, try await voiceMemosLibrary.firstPage(for: caller.plugin))
            }
            guard let page = voiceMemosLibrary.page(token, for: caller.plugin) else {
                return caller.sign(
                    409,
                    Answer.errorBody(
                        code: "snapshot_expired",
                        message: "The bridge no longer holds that read of the library. Read it again from the start."))
            }
            return caller.sign(200, page)
        } catch {
            Log.voiceMemos.notice("Voice Memos unavailable: \(error.reason.rawValue, privacy: .public)")
            return caller.sign(503, Answer.unavailableBody(error))
        }
    }

    private func answer(_ route: WriteRoute, method: String, body: Data, caller: Caller) async -> BridgeAnswer {
        guard method == WriteRoute.method else {
            return caller.sign(
                405, Answer.errorBody(code: "method_not_allowed", message: "Use \(WriteRoute.method) for this route."))
        }
        guard caller.plugin.app == .reminders else {
            Log.auth.notice("Refused \(caller.plugin.rawValue, privacy: .public) on another app's route")
            return caller.sign(
                403,
                Answer.errorBody(
                    code: "wrong_app", message: "This plugin may reach \(caller.plugin.app.displayName) only."))
        }
        guard let writes else {
            return caller.sign(503, Answer.unavailableBody(messages.notWriting(.reminders)))
        }
        let answer = await writes.answer(route, body: body)
        return caller.sign(answer.status, Answer.encode(answer.body))
    }

    private func answer(_ route: NotesWriteRoute, method: String, body: Data, caller: Caller) async -> BridgeAnswer {
        guard method == NotesWriteRoute.method else {
            return caller.sign(
                405,
                Answer.errorBody(code: "method_not_allowed", message: "Use \(NotesWriteRoute.method) for this route."))
        }
        guard caller.plugin.app == .notes else {
            Log.auth.notice("Refused \(caller.plugin.rawValue, privacy: .public) on another app's route")
            return caller.sign(
                403,
                Answer.errorBody(
                    code: "wrong_app", message: "This plugin may reach \(caller.plugin.app.displayName) only."))
        }
        guard let notesWrites else {
            return caller.sign(503, Answer.unavailableBody(messages.notWriting(.notes)))
        }
        let answer = await notesWrites.answer(route, body: body)
        return caller.sign(answer.status, Answer.encode(answer.body))
    }

    func status(for app: BridgedApp) async -> AppStatus {
        switch app {
        case .reminders:
            let reader = reminders
            let failure: Unavailable? =
                switch await Self.read({ () throws(Unavailable) in _ = try reader.library() }) {
                case .success: nil
                case .failure(let unavailable): unavailable
                }
            let folderAccess: FolderAccess =
                failure?.reason == .fullDiskAccess ? .denied : Access.folder(reminders.storesFolder)
            return AppStatus(
                app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                permissions: .init(fullDiskAccess: folderAccess, reminders: Access.reminders()),
                capabilities: writes?.capabilities() ?? .none, writeLimit: writes?.writeLimit())
        case .notes:
            let failure: Unavailable?
            do throws(Unavailable) {
                _ = try await notesLibrary.revision()
                failure = nil
            } catch {
                failure = error
            }
            let folderAccess: FolderAccess = failure?.reason == .fullDiskAccess ? .denied : Access.folder(notes.folder)
            guard let notesWrites else {
                return AppStatus(
                    app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                    permissions: .init(fullDiskAccess: folderAccess, reminders: nil), capabilities: .none,
                    writeLimit: nil)
            }
            let system = notesWrites.engine.system
            let (installed, automation) = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: (system.installedShortcuts(), system.automation(false)))
                }
            }
            return AppStatus(
                app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                permissions: .init(fullDiskAccess: folderAccess, reminders: nil, automation: automation),
                capabilities: notesWrites.capabilities(installed: installed, automation: automation),
                writeLimit: notesWrites.writeLimit(), shortcut: notesWrites.shortcut(installed: installed))
        case .voiceMemos:
            let failure: Unavailable?
            do throws(Unavailable) {
                _ = try await voiceMemosLibrary.revision()
                failure = nil
            } catch {
                failure = error
            }
            let folderAccess: FolderAccess =
                failure?.reason == .fullDiskAccess ? .denied : Access.folder(voiceMemos.folder)
            return AppStatus(
                app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                permissions: .init(fullDiskAccess: folderAccess, reminders: nil), capabilities: .none, writeLimit: nil)
        case .music:
            guard let music else {
                let unavailable = messages.notWriting(.music)
                return AppStatus(
                    app: app, available: false, reason: unavailable.reason, message: unavailable.message,
                    permissions: .init(fullDiskAccess: nil, reminders: nil), capabilities: .none, writeLimit: nil)
            }
            let failure: Unavailable?
            do throws(Unavailable) {
                _ = try await music.revision()
                failure = nil
            } catch {
                failure = error
            }
            let access = music.access
            let automation = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: access.isRunning() ? access.automation(false) : .unknown)
                }
            }
            return AppStatus(
                app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                permissions: .init(fullDiskAccess: nil, reminders: nil, automation: automation),
                capabilities: music.capabilities(automation: automation), writeLimit: music.writeLimit(),
                droppedChanges: music.engine.dropped.value)
        }
    }

    // SQLite may wait on its busy timeout, so the read runs off the cooperative pool.
    private static func read<Value: Sendable>(
        _ body: @escaping @Sendable () throws(Unavailable) -> Value
    ) async -> Result<Value, Unavailable> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(Unavailable) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    Log.reminders.notice("Reminders unavailable: \(error.reason.rawValue, privacy: .public)")
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }

    static func number(_ name: String, in target: String) -> Int64? {
        guard let text = query(name, in: target), !text.isEmpty, text.count <= 18,
            text.allSatisfy({ $0.isASCII && $0.isNumber })
        else { return nil }
        return Int64(text)
    }

    static func query(_ name: String, in target: String) -> String? {
        guard let start = target.firstIndex(of: "?") else { return nil }
        for item in target[target.index(after: start)...].split(separator: "&") {
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == name { return String(parts[1]) }
        }
        return nil
    }

    private struct Caller {
        let plugin: BridgePlugin
        let key: BridgeKey
        let nonce: String

        func sign(_ status: Int, _ body: Data, contentType: String = "application/json") -> BridgeAnswer {
            BridgeAnswer(
                status: status, body: body,
                signature: BridgeSignature.responseHeader(nonce: nonce, status: status, body: body, key: key),
                contentType: contentType)
        }

        func sign(_ read: Result<Data, Unavailable>) -> BridgeAnswer {
            switch read {
            case .success(let body): sign(200, body)
            case .failure(let unavailable): sign(503, Answer.unavailableBody(unavailable))
            }
        }
    }

    private enum Authentication {
        case refused(BridgeAnswer)
        case verified(Caller)
    }

    // A malformed header, an unknown or unapproved plugin, an unreadable approvals file and a bad
    // signature all get the same unsigned answer, so a caller learns nothing about which it was.
    private func authenticate(method: String, target: String, authorization: [String], body: Data) -> Authentication {
        let notApproved = Authentication.refused(notApproved)
        guard authorization.count == 1, let header = AuthorizationHeader(authorization[0]),
            let plugin = BridgePlugin(rawValue: header.plugin)
        else { return notApproved }
        guard case .success(let approved) = approvals.current(), let approval = approved[plugin] else {
            Log.auth.notice("Refused \(plugin.rawValue, privacy: .public): not approved")
            return notApproved
        }
        let canonical = BridgeSignature.canonicalRequest(
            method: method, target: target, timestamp: header.timestamp, nonce: header.nonce, body: body)
        guard BridgeSignature.isValid(header.signature, for: canonical, key: approval.key) else {
            Log.auth.notice("Refused \(plugin.rawValue, privacy: .public): bad signature")
            return notApproved
        }

        let caller = Caller(plugin: plugin, key: approval.key, nonce: header.nonce)
        let seconds = Int64(now().timeIntervalSince1970.rounded(.down))
        guard abs(seconds - header.timestamp) <= BridgeProtocol.timestampWindow else {
            Log.auth.notice("Refused \(plugin.rawValue, privacy: .public): stale timestamp")
            return .refused(caller.sign(401, Answer.errorBody(code: "replay", message: "The request is stale.")))
        }
        switch nonces.record(plugin: plugin.rawValue, nonce: header.nonce, timestamp: header.timestamp, now: seconds) {
        case .recorded:
            return .verified(caller)
        case .reused:
            Log.auth.notice("Refused \(plugin.rawValue, privacy: .public): reused nonce")
            return .refused(caller.sign(401, Answer.errorBody(code: "replay", message: "The nonce was already used.")))
        case .full:
            Log.auth.error("Refused \(plugin.rawValue, privacy: .public): too many requests")
            return .refused(
                caller.sign(429, Answer.errorBody(code: "rate_limited", message: "Too many requests. Try again soon.")))
        }
    }

    private var notApproved: BridgeAnswer {
        unsigned(401, "not_approved", "This plugin is not approved. Approve it with apple-bridge approve.")
    }

    private func unsigned(_ status: Int, _ code: String, _ message: String) -> BridgeAnswer {
        BridgeAnswer(status: status, body: Answer.errorBody(code: code, message: message), signature: nil)
    }
}
