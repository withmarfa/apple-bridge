import Foundation

let usage = "usage: apple-bridge\n"

if CommandLine.arguments.count > 1 {
    FileHandle.standardError.write(Data(usage.utf8))
    exit(2)
}
print(usage, terminator: "")
