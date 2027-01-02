import AppleBridgeControl
import Foundation

// Sends Music a script only while it's open and the bridge may control it, so no read or write raises a prompt.
struct MusicReader: Sendable {
    let access: MusicAccess
    let messages: AvailabilityMessages

    init(access: MusicAccess, messages: AvailabilityMessages, allowed: @escaping @Sendable () -> Bool = { true }) {
        self.access = access.limited(to: allowed)
        self.messages = messages
    }

    // Music's "application isn't running" error, when it quits between the check and the script.
    static let notRunning = -600

    func ready() throws(Unavailable) {
        guard access.isRunning() else {
            access.launch()
            throw messages.musicStarting()
        }
        switch access.automation(false) {
        case .granted: return
        // macOS can't tell while Music is still opening.
        case .unknown: throw messages.musicStarting()
        case let state: throw messages.musicAutomation(state)
        }
    }

    func read(_ script: MusicScript, _ arguments: [String] = []) throws(Unavailable) -> String {
        try ready()
        let outcome = access.runScript(script, arguments, MusicScripts.readTimeout)
        if let unavailable = unavailable(outcome) { throw unavailable }
        guard case .finished(let text) = outcome else { throw messages.musicBusy() }
        return text
    }

    // Why a script that didn't finish failed, as an answer; `nil` when it finished.
    func unavailable(_ outcome: ScriptOutcome) -> Unavailable? {
        switch outcome {
        case .finished: return nil
        case .failed(AppleEvents.notPermitted?): return messages.musicAutomation(.denied)
        case .failed(Self.notRunning?):
            access.launch()
            return messages.musicStarting()
        case .failed, .timedOut: return messages.musicBusy()
        }
    }

    func library(
        artwork: (MusicCatalog.Item) -> NotesFiles.Description?
    ) throws(Unavailable) -> (MusicLibrary, MusicCatalog) {
        guard let account = access.account() else { throw messages.musicSignedOut() }
        guard let columns = MusicColumns.parse(try read(MusicScripts.columns)) else { throw messages.musicBusy() }
        guard let catalog = access.catalog(true) else { throw messages.musicLoading() }
        return (
            try MusicLibrary.build(
                catalog: catalog, columns: columns, account: account, messages: messages, artwork: artwork), catalog
        )
    }
}

extension AvailabilityMessages {
    func musicSignedOut() -> Unavailable {
        Unavailable(
            .musicSignedOut,
            message: "Music isn't signed in to an Apple Account on this Mac. Sign in to Music, then try again.")
    }

    func musicStarting() -> Unavailable {
        Unavailable(
            .musicStarting,
            message: "Music wasn't open, so the bridge opened it in the background. Try again in a moment.")
    }

    func musicAutomation(_ state: AutomationAccess) -> Unavailable {
        let how =
            state == .denied
            ? "Turn on Music under \(programName) in System Settings > Privacy & Security > Automation."
            : "Allow it in the app that runs the bridge, or run apple-bridge allow music."
        return Unavailable(.musicAutomation, message: "The bridge needs permission to control Music. \(how)")
    }

    func musicBusy() -> Unavailable {
        Unavailable(.musicBusy, message: "Music didn't answer in time. Try again in a moment.")
    }

    func musicLoading() -> Unavailable {
        Unavailable(
            .storeBusy,
            message: "Music is still loading its library, or its library couldn't be read. Try again in a moment.")
    }

    func musicLibraryShrank() -> Unavailable {
        Unavailable(
            .musicLibraryShrank,
            message: "Music holds far fewer songs than the bridge has read before, as when Music is signed out of "
                + "iCloud Music Library, so the bridge serves and writes nothing until they are back. If the songs "
                + "were removed on purpose, run apple-bridge accept music.")
    }

    func musicWriting() -> Unavailable {
        Unavailable(
            .musicWriting,
            message: "The bridge is finishing a change to a playlist in Music. Try again in a moment.")
    }
}
