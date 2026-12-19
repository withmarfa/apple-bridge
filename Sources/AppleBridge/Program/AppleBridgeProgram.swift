import AppKit
import Foundation

/// The `apple-bridge` program, in a helper app or on its own.
public enum AppleBridgeProgram {
    /// Runs the command in the process's arguments and exits with its status.
    ///
    /// Call it from the program's `main.swift`, on the main thread, and nothing after it.
    @MainActor public static func main() -> Never {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let tool = BridgeTool(
            environment: ProcessInfo.processInfo.environment,
            output: { FileHandle.standardOutput.write(Data($0.utf8)) },
            errors: { FileHandle.standardError.write(Data($0.utf8)) })
        Task.detached { exit(await tool.run(arguments).rawValue) }
        // The served bridge is an app with no window, so macOS can show its permission requests.
        if arguments.first == "serve" {
            NSApplication.shared.setActivationPolicy(.accessory)
            NSApplication.shared.run()
        }
        dispatchMain()
    }
}
