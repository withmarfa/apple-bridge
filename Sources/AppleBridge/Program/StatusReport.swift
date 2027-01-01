import AppleBridgeControl
import Foundation

// What `apple-bridge status --json` prints, as `docs/command-line.md` describes it.
struct StatusReport: Encodable {
    struct Copy: Encodable {
        let version: String?
        let build: String?
        let path: String
    }

    enum Service: String, Encodable {
        case on
        case off
        case turnedOffInLoginItems
        case anotherProgram
    }

    struct Server: Encodable {
        enum State: String, Encodable {
            case starting
            case running
            case portInUse
            case failed
            case unknown
        }

        let state: State
        var port: Int?
        var byBridge: Bool?
        var reason: String?
    }

    struct Permission: Encodable {
        let name: BridgePermission
        let state: PermissionState
        let allowURL: URL?
    }

    struct Plugin: Encodable {
        let name: BridgePlugin
        let app: String
        // `nil` when the approvals can't be read.
        let approved: Bool?
        let approvedAt: Date?
        let readNeeds: [BridgePermission]
        let changeNeeds: [BridgePermission]
    }

    let installed: Copy?
    let service: Service
    let running: Bool
    let server: Server?
    let port: Int?
    let permissions: [Permission]
    let musicSignedIn: Bool?
    let plugins: [Plugin]
    let problems: [String]

    init(home: BridgeHome, state: BridgeService.State, installed: BridgeProgram?, status: BridgeStatus?) {
        self.installed = installed.map {
            Copy(version: $0.version, build: $0.build, path: home.installedProgram.path)
        }
        service =
            switch state {
            case .off: .off
            case .on, .newerInstalled: .on
            case .turnedOffInLoginItems: .turnedOffInLoginItems
            case .carriedByAnother: .anotherProgram
            }
        running = status != nil
        server = status.map { status in
            switch status.server {
            case .starting: Server(state: .starting)
            case .running(let port): Server(state: .running, port: port)
            case .portInUse(let port, let byBridge): Server(state: .portInUse, port: port, byBridge: byBridge)
            case .failed(let reason): Server(state: .failed, reason: reason)
            case .unknown: Server(state: .unknown)
            }
        }
        permissions = BridgePermission.allCases.map { permission in
            Permission(
                name: permission, state: status?.permissions[permission] ?? .unknown,
                allowURL: permission == .notesShortcut
                    ? NotesShortcut.bundledFiles()?.signed.absoluteURL : permission.settingsURL)
        }
        musicSignedIn = status?.musicSignedIn
        var problems: [String] = []
        var port: Int?
        var approvals: [BridgePlugin: Approval]?
        do { port = try BridgeSettings.load(from: home).port } catch { problems.append("\(error)") }
        do { approvals = try Approvals(home: home).load() } catch { problems.append("\(error)") }
        self.port = port
        plugins = BridgePlugin.allCases.map { plugin in
            Plugin(
                name: plugin, app: plugin.app.displayName, approved: approvals.map { $0[plugin] != nil },
                approvedAt: approvals?[plugin]?.approvedAt, readNeeds: plugin.app.readNeeds,
                changeNeeds: plugin.app.changeNeeds)
        }
        self.problems = problems
    }

    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(self), as: UTF8.self) + "\n"
    }
}
