import Foundation

let tool = BridgeTool(
    environment: ProcessInfo.processInfo.environment,
    output: { FileHandle.standardOutput.write(Data($0.utf8)) },
    errors: { FileHandle.standardError.write(Data($0.utf8)) }
)
exit(await tool.run(Array(CommandLine.arguments.dropFirst())).rawValue)
