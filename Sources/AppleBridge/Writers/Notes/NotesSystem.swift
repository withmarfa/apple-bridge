import AppleBridgeControl
import Foundation
import Synchronization

enum ShortcutStart: Sendable, Equatable {
    case started
    // macOS didn't open the shortcut's URL, so the shortcut never ran.
    case refused
    // `open` didn't finish in time, so the shortcut may have run.
    case unknown
}

/// How the bridge reaches Notes' own writers and Notes itself.
///
/// ``system`` is the real Mac. A bridge configured without it never writes to Notes.
public struct NotesWriting: Sendable {
    var runShortcut: @Sendable (_ name: String, _ input: String) -> ShortcutStart
    var runScript: @Sendable (_ source: String, _ arguments: [String], _ timeout: Duration) -> ScriptOutcome
    var installedShortcuts: @Sendable () -> Set<String>?
    var notesIsRunning: @Sendable () -> Bool
    // When the running Notes started, or `nil` when it isn't running or the time isn't known.
    var notesStartedAt: @Sendable () -> Date?
    var launchNotes: @Sendable () -> Void
    var automation: @Sendable (_ ask: Bool) -> AutomationAccess

    /// Shortcuts, AppleScript and Notes on this Mac.
    public static let system = NotesWriting(
        runShortcut: SystemNotes.runShortcut, runScript: SystemNotes.runScript,
        installedShortcuts: SystemNotes.installedShortcuts, notesIsRunning: SystemNotes.notesIsRunning,
        notesStartedAt: SystemNotes.notesStartedAt, launchNotes: SystemNotes.launchNotes,
        automation: SystemNotes.automation)

    // Opens or changes nothing in Notes unless `allowed`.
    func limited(to allowed: @escaping @Sendable () -> Bool) -> NotesWriting {
        var limited = self
        limited.runShortcut = { allowed() ? runShortcut($0, $1) : .refused }
        limited.runScript = { allowed() ? runScript($0, $1, $2) : .failed(AppleEvents.notPermitted) }
        limited.launchNotes = { if allowed() { launchNotes() } }
        return limited
    }

    /// Whether Shortcuts holds the bridge's shortcut, or `nil` when Shortcuts doesn't answer.
    public func shortcutInstalled() -> Bool? {
        installedShortcuts().map { $0.contains(BridgePermission.notesShortcutName) }
    }

    /// Whether the bridge may control Notes.
    ///
    /// With `ask`, macOS shows its prompt when it hasn't asked yet, and this waits for the answer. It opens Notes in
    /// the background first, since macOS can't tell while Notes is closed.
    public func control(ask: Bool) -> AutomationAccess {
        if ask, !notesIsRunning() {
            launchNotes()
            for _ in 0..<40 where !notesIsRunning() { Thread.sleep(forTimeInterval: 0.25) }
        }
        return automation(ask)
    }
}

enum SystemNotes {
    static let bundleIdentifier = "com.apple.Notes"

    // `shortcuts run` waits forever at the first Notes action, for a consent it can't show from a command line
    // (macOS 27.0.1). A shortcuts:// URL runs through the Shortcuts app instead and returns nothing.
    static func runShortcut(name: String, input: String) -> ShortcutStart {
        let url = "shortcuts://run-shortcut?name=\(escape(name))&input=text&text=\(escape(input))"
        let result = AppleEvents.run("/usr/bin/open", ["-g", url], input: nil, timeout: .seconds(10))
        guard let status = result.status else { return .unknown }
        return status == 0 ? .started : .refused
    }

    static func runScript(source: String, arguments: [String], timeout: Duration) -> ScriptOutcome {
        AppleEvents.runScript(source: source, arguments: arguments, timeout: timeout)
    }

    static func installedShortcuts() -> Set<String>? {
        let result = AppleEvents.run("/usr/bin/shortcuts", ["list"], input: nil, timeout: .seconds(10))
        guard result.status == 0 else { return nil }
        return Set(result.output.split(whereSeparator: \.isNewline).map(String.init))
    }

    static func notesIsRunning() -> Bool {
        AppleEvents.isRunning(bundleIdentifier)
    }

    private static let launchedByBridge = Mutex<Date?>(nil)

    static func notesStartedAt() -> Date? {
        let running = AppleEvents.processes(of: bundleIdentifier)
        guard !running.isEmpty else { return nil }
        return latest(running.values.max(), launchedByBridge.withLock { $0 })
    }

    static func latest(_ launchDate: Date?, _ launchedByBridge: Date?) -> Date? {
        [launchDate, launchedByBridge].compactMap(\.self).max()
    }

    static func launchNotes() {
        launchedByBridge.withLock { $0 = Date() }
        AppleEvents.launch(bundleIdentifier)
    }

    static func automation(ask: Bool) -> AutomationAccess {
        AppleEvents.automation(of: bundleIdentifier, ask: ask)
    }

    private static func escape(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<"\u{80}"))
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}
