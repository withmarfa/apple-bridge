// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "apple-bridge",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "AppleBridge", targets: ["AppleBridge"]),
        .executable(name: "apple-bridge", targets: ["AppleBridgeCLI"]),
    ],
    targets: [
        .target(name: "AppleBridge"),
        .executableTarget(name: "AppleBridgeCLI", dependencies: ["AppleBridge"]),
        .testTarget(name: "AppleBridgeTests", dependencies: ["AppleBridge"]),
    ],
    swiftLanguageModes: [.v6]
)
