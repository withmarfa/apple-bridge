import AppKit
import CoreServices
import Foundation
import Synchronization

/// Whether the bridge may send Apple events to Notes.
public enum NotesAutomation: String, Sendable, Codable {
    case granted
    case denied
    case notDetermined
    /// Notes isn't running, so macOS can't tell.
    case unknown
}

enum ShortcutStart: Sendable, Equatable {
    case started
    // macOS didn't open the shortcut's URL, so the shortcut never ran.
    case refused
    // `open` didn't finish in time, so the shortcut may have run.
    case unknown
}

enum ScriptOutcome: Sendable, Equatable {
    case finished(String)
    // The script's error number, when it gave one, such as -1743 when macOS refuses the Apple event.
    case failed(Int?)
    case timedOut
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
    var automation: @Sendable (_ ask: Bool) -> NotesAutomation

    /// Shortcuts, AppleScript and Notes on this Mac.
    public static let system = NotesWriting(
        runShortcut: SystemNotes.runShortcut, runScript: SystemNotes.runScript,
        installedShortcuts: SystemNotes.installedShortcuts, notesIsRunning: SystemNotes.notesIsRunning,
        notesStartedAt: SystemNotes.notesStartedAt, launchNotes: SystemNotes.launchNotes,
        automation: SystemNotes.automation)

    /// Whether Shortcuts holds the bridge's shortcut, or `nil` when Shortcuts doesn't answer.
    public func shortcutInstalled() -> Bool? {
        installedShortcuts().map { $0.contains(NotesShortcut.name) }
    }

    /// Whether the bridge may control Notes.
    ///
    /// With `ask`, macOS shows its prompt when it hasn't asked yet, and this waits for the answer. It opens Notes in
    /// the background first, since macOS can't tell while Notes is closed.
    public func control(ask: Bool) -> NotesAutomation {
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
        let result = run("/usr/bin/open", ["-g", url], input: nil, timeout: .seconds(10))
        guard let status = result.status else { return .unknown }
        return status == 0 ? .started : .refused
    }

    static func runScript(source: String, arguments: [String], timeout: Duration) -> ScriptOutcome {
        let result = run("/usr/bin/osascript", ["-"] + arguments, input: Data(source.utf8), timeout: timeout)
        guard let status = result.status else { return .timedOut }
        guard status == 0 else { return .failed(errorNumber(in: result.errors)) }
        return .finished(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func installedShortcuts() -> Set<String>? {
        let result = run("/usr/bin/shortcuts", ["list"], input: nil, timeout: .seconds(10))
        guard result.status == 0 else { return nil }
        return Set(result.output.split(whereSeparator: \.isNewline).map(String.init))
    }

    static func notesIsRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    private static let launchedByBridge = Mutex<Date?>(nil)

    static func notesStartedAt() -> Date? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        guard !running.isEmpty else { return nil }
        return latest(running.compactMap(\.launchDate).max(), launchedByBridge.withLock { $0 })
    }

    static func latest(_ launchDate: Date?, _ launchedByBridge: Date?) -> Date? {
        [launchDate, launchedByBridge].compactMap(\.self).max()
    }

    static func launchNotes() {
        launchedByBridge.withLock { $0 = Date() }
        _ = run("/usr/bin/open", ["-g", "-j", "-b", bundleIdentifier], input: nil, timeout: .seconds(10))
    }

    // With `ask`, macOS shows its Automation prompt and this waits for the answer.
    static func automation(ask: Bool) -> NotesAutomation {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        let status = withExtendedLifetime(target) { () -> OSStatus in
            guard let descriptor = target.aeDesc else { return OSStatus(procNotFound) }
            return AEDeterminePermissionToAutomateTarget(
                descriptor, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
        }
        switch status {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        default: return .unknown
        }
    }

    static func errorNumber(in errors: String) -> Int? {
        guard let close = errors.lastIndex(of: ")"), let open = errors[..<close].lastIndex(of: "(") else {
            return nil
        }
        return Int(errors[errors.index(after: open)..<close])
    }

    private static func escape(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<"\u{80}"))
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private struct Result {
        // `nil` when the program didn't finish in time and was stopped.
        let status: Int32?
        let output: String
        let errors: String
    }

    private static func run(_ path: String, _ arguments: [String], input: Data?, timeout: Duration) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        let errors = Pipe()
        let feed = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input == nil ? FileHandle.nullDevice : feed
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            Log.writes.error("The bridge couldn't start \(path, privacy: .public)")
            return Result(status: -1, output: "", errors: "")
        }
        if let input {
            try? feed.fileHandleForWriting.write(contentsOf: input)
            try? feed.fileHandleForWriting.close()
        }
        let collected = Mutex((Data(), Data()))
        let reading = DispatchGroup()
        for (index, pipe) in [output, errors].enumerated() {
            reading.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                collected.withLock { if index == 0 { $0.0 = data } else { $0.1 = data } }
                reading.leave()
            }
        }
        guard finished.wait(timeout: .now() + timeout / .seconds(1)) == .success else {
            process.terminate()
            finished.wait()
            reading.wait()
            return Result(status: nil, output: "", errors: "")
        }
        reading.wait()
        let (out, err) = collected.withLock { $0 }
        return Result(
            status: process.terminationStatus, output: String(decoding: out, as: UTF8.self),
            errors: String(decoding: err, as: UTF8.self))
    }
}
