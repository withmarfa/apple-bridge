import AppKit
import AppleBridge
import EventKit
import Observation
import ServiceManagement
import os

@MainActor @Observable
final class BridgeModel {
    enum PrivacyPane: String {
        case fullDiskAccess = "Privacy_AllFiles"
        case reminders = "Privacy_Reminders"
    }

    private(set) var serverState: BridgeServer.State = .starting
    private(set) var port = BridgeProtocol.defaultPort
    private(set) var fullDiskAccess: FolderAccess = .unknown
    private(set) var remindersAccess: RemindersAuthorization = .notDetermined
    private(set) var notesAccess: FolderAccess = .unknown
    private(set) var storeDescription = "Checking…"
    private(set) var notesDescription = "Checking…"
    private(set) var approvedPlugins: [BridgePlugin] = []
    private(set) var opensAtLogin = false

    @ObservationIgnored private let home = BridgeHome.resolve()
    @ObservationIgnored private let programName =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Apple Bridge WithMarfa"
    @ObservationIgnored private lazy var notesReader = NotesReader(
        messages: AvailabilityMessages(programName: programName))
    @ObservationIgnored private var serverTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "so.marfa.apple-bridge", category: "app")

    init() {
        start()
        refresh(checkingStoresOnChange: false)
        checkStores()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                refresh(checkingStoresOnChange: true)
            }
        }
    }

    var serverDescription: String {
        switch serverState {
        case .starting: "Starting on port \(port)…"
        case .running(let port): "Running on port \(port)"
        case .portInUse(let port): "Port \(port) is in use by another program"
        case .failed: "The bridge stopped because of an error"
        case .stopped: "Stopped"
        }
    }

    var canRestart: Bool {
        switch serverState {
        case .portInUse, .failed, .stopped: true
        case .starting, .running: false
        }
    }

    var fullDiskAccessDescription: String {
        switch fullDiskAccess {
        case .granted: "On"
        case .denied: "Off"
        case .unknown: "Unknown"
        }
    }

    var remindersDescription: String {
        switch remindersAccess {
        case .fullAccess: "Full Access"
        case .writeOnly: "Add Only"
        case .denied: "Off"
        case .restricted: "Restricted"
        case .notDetermined: "Not Requested"
        }
    }

    func restart() {
        serverTask?.cancel()
        start()
    }

    func checkStores() {
        storeDescription = "Checking…"
        let reader = RemindersReader(messages: AvailabilityMessages(programName: programName))
        Task {
            let description = await Task.detached { Self.describe(reader) }.value
            storeDescription = description
        }
        notesDescription = "Checking…"
        let notes = notesReader
        Task {
            notesDescription = await Self.describe(notes)
        }
    }

    func requestRemindersAccess() {
        Task {
            do {
                _ = try await EKEventStore().requestFullAccessToReminders()
            } catch {
                log.error("The Reminders access request failed: \(String(describing: error), privacy: .public)")
            }
            refresh()
            checkStores()
        }
    }

    func openPrivacyPane(_ pane: PrivacyPane) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)")
        else { return }
        NSWorkspace.shared.open(url)
    }

    func setOpensAtLogin(_ opens: Bool) {
        do {
            if opens {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            log.error("Open at Login could not change: \(String(describing: error), privacy: .public)")
        }
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        refresh()
    }

    private func start() {
        do {
            port = try BridgeSettings.load(from: home).port
        } catch {
            log.error("The bridge settings could not be read: \(String(describing: error), privacy: .public)")
            serverState = .failed(String(describing: error))
            return
        }
        serverState = .starting
        let server = BridgeServer(
            configuration: BridgeConfiguration(home: home, port: port, programName: programName),
            onStateChange: { [weak self] state in
                Task { @MainActor in self?.serverState = state }
            })
        serverTask = Task {
            try? await server.run()
        }
    }

    private func refresh(checkingStoresOnChange: Bool = true) {
        let previous = (fullDiskAccess, remindersAccess, notesAccess)
        fullDiskAccess = Access.folder(RemindersReader.defaultStoresFolder)
        remindersAccess = Access.reminders()
        notesAccess = Access.folder(NotesReader.defaultFolder)
        approvedPlugins = ((try? Approvals(home: home).load()) ?? [:]).keys.sorted { $0.rawValue < $1.rawValue }
        opensAtLogin = SMAppService.mainApp.status == .enabled
        if checkingStoresOnChange, previous != (fullDiskAccess, remindersAccess, notesAccess) { checkStores() }
    }

    nonisolated private static func describe(_ reader: NotesReader) async -> String {
        do {
            let library = try await reader.library()
            return "\(library.notes.count) notes in \(library.folders.count) folders"
        } catch {
            return error.message
        }
    }

    nonisolated private static func describe(_ reader: RemindersReader) -> String {
        do {
            let answer = try reader.lists()
            return "\(answer.lists.count) lists in \(answer.accounts.count) accounts"
        } catch {
            return error.message
        }
    }
}
