import AppKit
import AppleBridgeControl
import CoreServices
import Foundation
import Synchronization

enum ScriptOutcome: Sendable, Equatable {
    case finished(String)
    // The script's error number, when it gave one, such as -1743 when macOS refuses the Apple event.
    case failed(Int?)
    case timedOut
}

// Scripts, apps and their Automation permission on this Mac.
enum AppleEvents {
    static let notPermitted = -1743
    static let timedOut = -1712
    static let noSuchObject = -1728

    // A script's values always come as arguments, never inside its source.
    static func runScript(
        source: String, arguments: [String], timeout: Duration, javaScript: Bool = false,
        while allowed: () -> Bool = { true }
    ) -> ScriptOutcome {
        let language = javaScript ? ["-l", "JavaScript"] : []
        let result = run(
            "/usr/bin/osascript", language + ["-"] + arguments, input: Data(source.utf8), timeout: timeout,
            while: allowed)
        guard let status = result.status else { return .timedOut }
        guard status == 0 else { return .failed(errorNumber(in: result.errors)) }
        return .finished(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isRunning(_ bundleIdentifier: String) -> Bool {
        !processes(of: bundleIdentifier).isEmpty
    }

    // When each copy of the app this user runs started, by process ID. Read from the process table: on macOS 27,
    // NSRunningApplication's list goes empty in a process whose main run loop doesn't run, once it has started a
    // child process.
    static func processes(of bundleIdentifier: String) -> [pid_t: Date] {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
            let executable = Bundle(url: app)?.executableURL?.resolvingSymlinksInPath().path
        else { return [:] }
        return processes(running: executable)
    }

    static func processes(running executable: String) -> [pid_t: Date] {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        let user = getuid()
        var found: [pid_t: Date] = [:]
        for pid in pids.prefix(max(Int(count), 0)) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == user else { continue }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
                String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self) == executable
            else { continue }
            found[pid] = Date(
                timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1e6)
        }
        return found
    }

    static func launch(_ bundleIdentifier: String) {
        _ = run("/usr/bin/open", ["-g", "-j", "-b", bundleIdentifier], input: nil, timeout: .seconds(10))
    }

    // With `ask`, macOS shows its Automation prompt and this waits for the answer.
    static func automation(of bundleIdentifier: String, ask: Bool) -> AutomationAccess {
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

    struct Result {
        // `nil` when the program was stopped, because its time was up or it was no longer allowed.
        let status: Int32?
        let output: String
        let errors: String
    }

    static func run(
        _ path: String, _ arguments: [String], input: Data?, timeout: Duration, while allowed: () -> Bool = { true }
    ) -> Result {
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
        let end = DispatchTime.now() + timeout / .seconds(1)
        while finished.wait(timeout: min(end, .now() + 0.25)) == .timedOut {
            guard DispatchTime.now() < end, allowed() else {
                process.terminate()
                finished.wait()
                reading.wait()
                return Result(status: nil, output: "", errors: "")
            }
        }
        reading.wait()
        let (out, err) = collected.withLock { $0 }
        return Result(
            status: process.terminationStatus, output: String(decoding: out, as: UTF8.self),
            errors: String(decoding: err, as: UTF8.self))
    }
}
