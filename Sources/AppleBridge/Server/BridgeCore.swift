import Foundation

struct BridgeAnswer: Sendable, Equatable {
    let status: Int
    let body: Data
    // The `MarfaBridge-Signature` value; every answer after a request's signature verifies has one.
    let signature: String?
}

enum Route: CaseIterable {
    case status
    case remindersLists

    var path: String {
        switch self {
        case .status: "/v1/status"
        case .remindersLists: "/v1/reminders/lists"
        }
    }

    var method: String { "GET" }

    // `nil`: any approved plugin, answered for its own app.
    var app: BridgedApp? {
        switch self {
        case .status: nil
        case .remindersLists: .reminders
        }
    }

    static func matching(path: String) -> Route? {
        allCases.first { $0.path == path }
    }
}

// Authenticates, routes and answers one request whose head `RequestGuard` already accepted.
final class BridgeCore: Sendable {
    let approvals: ApprovalsCache
    let nonces: NonceCache
    let reminders: RemindersReader
    let messages: AvailabilityMessages
    let now: @Sendable () -> Date

    init(
        approvals: Approvals, reminders: RemindersReader, messages: AvailabilityMessages,
        nonces: NonceCache = NonceCache(), now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.approvals = ApprovalsCache(approvals: approvals)
        self.nonces = nonces
        self.reminders = reminders
        self.messages = messages
        self.now = now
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
            switch await readReminders() {
            case .success(let lists): return caller.sign(200, Answer.encode(lists))
            case .failure(let unavailable): return caller.sign(503, Answer.unavailableBody(unavailable))
            }
        }
    }

    func status(for app: BridgedApp) async -> AppStatus {
        switch app {
        case .reminders:
            let failure: Unavailable? =
                switch await readReminders() {
                case .success: nil
                case .failure(let unavailable): unavailable
                }
            let folderAccess: FolderAccess =
                failure?.reason == .fullDiskAccess ? .denied : Access.folder(reminders.storesFolder)
            return AppStatus(
                app: app, available: failure == nil, reason: failure?.reason, message: failure?.message,
                permissions: .init(fullDiskAccess: folderAccess, reminders: Access.reminders()),
                capabilities: [:])
        case .notes, .voiceMemos:
            let unavailable = messages.notSupported(app)
            return AppStatus(
                app: app, available: false, reason: unavailable.reason, message: unavailable.message,
                permissions: .init(fullDiskAccess: .unknown, reminders: nil), capabilities: [:])
        }
    }

    // SQLite may wait on its busy timeout, so the read runs off the cooperative pool.
    private func readReminders() async -> Result<RemindersLists, Unavailable> {
        let reader = reminders
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(Unavailable) {
                    continuation.resume(returning: .success(try reader.lists()))
                } catch {
                    Log.reminders.notice("Reminders unavailable: \(error.reason.rawValue, privacy: .public)")
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }

    private struct Caller {
        let plugin: BridgePlugin
        let key: BridgeKey
        let nonce: String

        func sign(_ status: Int, _ body: Data) -> BridgeAnswer {
            BridgeAnswer(
                status: status, body: body,
                signature: BridgeSignature.responseHeader(nonce: nonce, status: status, body: body, key: key))
        }
    }

    private enum Authentication {
        case refused(BridgeAnswer)
        case verified(Caller)
    }

    // A malformed header, an unknown or unapproved plugin, an unreadable approvals file and a bad
    // signature all get the same unsigned answer, so a caller learns nothing about which it was.
    private func authenticate(method: String, target: String, authorization: [String], body: Data) -> Authentication {
        let notApproved = Authentication.refused(
            unsigned(401, "not_approved", "This plugin is not approved. Approve it with apple-bridge approve."))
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

    private func unsigned(_ status: Int, _ code: String, _ message: String) -> BridgeAnswer {
        BridgeAnswer(status: status, body: Answer.errorBody(code: code, message: message), signature: nil)
    }
}
