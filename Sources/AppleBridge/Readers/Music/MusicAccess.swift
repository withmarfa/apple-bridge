import AppleBridgeControl
import CryptoKit
import Foundation
import Synchronization
import iTunesLibrary

struct MusicScript: Sendable, Equatable {
    let source: String
    var javaScript = false
}

/// How the bridge reaches Music's library and Music itself.
///
/// ``system`` is the real Mac. A bridge configured without it serves no Music routes.
public struct MusicAccess: Sendable {
    // `nil` when iTunesLibrary can't open the library. With `keepingArtwork`, `artwork` loads from this read until
    // `keepArtwork` narrows it.
    var catalog: @Sendable (_ keepingArtwork: Bool) -> MusicCatalog?
    var artwork: @Sendable (_ song: String) -> Data?
    var keepArtwork: @Sendable (_ songs: Set<String>) -> Void
    // Whether iTunesLibrary tells a playlist published to Apple Music apart on this macOS.
    var readsPublished: @Sendable () -> Bool
    // Stops the script, as if it had timed out, once `allowed` says no.
    var script:
        @Sendable (
            _ script: MusicScript, _ arguments: [String], _ timeout: Duration, _ allowed: @Sendable () -> Bool
        ) -> ScriptOutcome
    var isRunning: @Sendable () -> Bool
    var launch: @Sendable () -> Void
    var automation: @Sendable (_ ask: Bool) -> AutomationAccess
    // The signed-in Apple Account's identifier, never served; `nil` when Music has none.
    var account: @Sendable () -> String?
    // Calls `changed` after each change to the library until the returned stop is called.
    var observe: @Sendable (_ changed: @escaping @Sendable () -> Void) -> @Sendable () -> Void

    var allowed: @Sendable () -> Bool = { true }

    static let bundleIdentifier = "com.apple.Music"

    /// The iTunesLibrary framework, Apple events and Music on this Mac.
    public static let system = MusicAccess(
        catalog: { SystemMusicCatalog.shared.read(keepingArtwork: $0) },
        artwork: { SystemMusicCatalog.shared.artwork(song: $0) },
        keepArtwork: { SystemMusicCatalog.shared.keepArtwork(of: $0) },
        readsPublished: { SystemMusicCatalog.readsPublished },
        script: { script, arguments, timeout, allowed in
            AppleEvents.runScript(
                source: script.source, arguments: arguments, timeout: timeout, javaScript: script.javaScript,
                while: allowed)
        },
        isRunning: { AppleEvents.isRunning(bundleIdentifier) },
        launch: { AppleEvents.launch(bundleIdentifier) },
        automation: { AppleEvents.automation(of: bundleIdentifier, ask: $0) },
        account: systemAccount,
        observe: systemObserve)

    // Opens, reads or changes nothing in Music unless `allowed`.
    func limited(to allowed: @escaping @Sendable () -> Bool) -> MusicAccess {
        var limited = self
        limited.allowed = allowed
        limited.catalog = { allowed() ? catalog($0) : nil }
        limited.artwork = { allowed() ? artwork($0) : nil }
        limited.launch = { if allowed() { launch() } }
        limited.account = { allowed() ? account() : nil }
        return limited
    }

    func runScript(_ script: MusicScript, _ arguments: [String], _ timeout: Duration) -> ScriptOutcome {
        guard allowed() else { return .failed(AppleEvents.notPermitted) }
        return self.script(script, arguments, timeout, allowed)
    }

    /// Whether the bridge may control Music.
    ///
    /// With `ask`, macOS shows its prompt when it hasn't asked yet, and this waits for the answer. It opens Music in
    /// the background first, since macOS can't tell while Music is closed.
    public func control(ask: Bool) -> AutomationAccess {
        if ask, !isRunning() {
            launch()
            for _ in 0..<40 where !isRunning() { Thread.sleep(forTimeInterval: 0.25) }
        }
        return automation(ask)
    }

    static func accountKey(_ account: String) -> String {
        SHA256.hash(data: Data(account.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func systemAccount() -> String? {
        let status = CFPreferencesCopyAppValue(
            "ICDefaultsCachedSubscriptionStatus" as CFString, "com.apple.itunescloud" as CFString)
        guard let fields = status as? [String: Any] else { return nil }
        let text =
            switch fields["lastKnownActiveDSID"] {
            case let number as NSNumber: number.stringValue
            case let string as String: string
            default: ""
            }
        return text.isEmpty || text == "0" ? nil : text
    }

    private final class Observer: @unchecked Sendable {
        let token: any NSObjectProtocol

        init(_ token: any NSObjectProtocol) {
            self.token = token
        }
    }

    // A queue of its own: with `nil`, nothing arrives in a process whose main thread runs no run loop (macOS 27).
    private static func systemObserve(_ changed: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let observer = Observer(
            DistributedNotificationCenter.default().addObserver(
                forName: .ITLibraryDidChange, object: nil, queue: OperationQueue()
            ) { _ in changed() })
        return { DistributedNotificationCenter.default().removeObserver(observer.token) }
    }
}
