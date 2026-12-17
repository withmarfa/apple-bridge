import AppleBridge
import SwiftUI

@main
struct AppleBridgeApp: App {
    @State private var bridge = BridgeModel()

    var body: some Scene {
        MenuBarExtra("Apple Bridge", systemImage: "point.3.connected.trianglepath.dotted") {
            BridgeMenu(bridge: bridge)
        }
        .menuBarExtraStyle(.menu)
    }
}

struct BridgeMenu: View {
    let bridge: BridgeModel

    var body: some View {
        Text(bridge.serverDescription)
        if bridge.canRestart {
            Button("Try Again") { bridge.restart() }
        }

        Divider()
        Section("Permissions") {
            Button("Full Disk Access: \(bridge.fullDiskAccessDescription)") {
                bridge.openPrivacyPane(.fullDiskAccess)
            }
            Button("Reminders: \(bridge.remindersDescription)") {
                bridge.openPrivacyPane(.reminders)
            }
            if bridge.remindersAccess == .notDetermined {
                Button("Request Reminders Access") { bridge.requestRemindersAccess() }
            }
        }

        Divider()
        Section("Reminders Data") {
            Text(bridge.storeDescription)
            Button("Check Again") { bridge.checkStores() }
        }

        Divider()
        Section("Notes Data") {
            Text(bridge.notesDescription)
            Button("Check Again") { bridge.checkStores() }
        }

        Divider()
        Section("Notes Writing") {
            Text("Shortcut: \(bridge.shortcutDescription)")
            if bridge.shortcutInstalled != true {
                Button("Add Notes Shortcut…") { bridge.addNotesShortcut() }
            }
            if let problem = bridge.shortcutProblem {
                Text(problem)
            }
            switch bridge.notesControl {
            case .granted:
                Text("Control of Notes: \(bridge.notesControlDescription)")
            case .denied:
                Button("Control of Notes: \(bridge.notesControlDescription)") { bridge.openPrivacyPane(.automation) }
            case .notDetermined, .unknown:
                Button("Allow Control of Notes…") { bridge.allowControlOfNotes() }
            }
        }

        Divider()
        Section("Music") {
            switch bridge.musicControl {
            case .granted:
                Text("Control of Music: \(bridge.musicControlDescription)")
            case .denied:
                Button("Control of Music: \(bridge.musicControlDescription)") { bridge.openPrivacyPane(.automation) }
            case .notDetermined, .unknown:
                Button("Allow Control of Music…") { bridge.allowControlOfMusic() }
            }
        }

        Divider()
        Section("Approved Plugins") {
            if bridge.approvedPlugins.isEmpty {
                Text("None")
            }
            ForEach(bridge.approvedPlugins, id: \.self) { plugin in
                Text(plugin.rawValue)
            }
        }

        Divider()
        Toggle("Open at Login", isOn: Binding(get: { bridge.opensAtLogin }, set: { bridge.setOpensAtLogin($0) }))
        Button("Quit Apple Bridge") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}
