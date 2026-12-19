// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "apple-bridge",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "AppleBridgeControl", targets: ["AppleBridgeControl"]),
        .library(name: "AppleBridge", targets: ["AppleBridge"]),
        .executable(name: "apple-bridge", targets: ["AppleBridgeCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.29.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.3"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.35.4"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.8.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.17.2"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.13.0"),
        .package(url: "https://github.com/withmarfa/TopoText.git", exact: "0.4.2"),
        .package(url: "https://github.com/withmarfa/TSRP.git", exact: "0.1.2"),
    ],
    targets: [
        .target(name: "AppleBridgeObjC"),
        .target(name: "AppleBridgeControl"),
        .target(
            name: "AppleBridge",
            dependencies: [
                "AppleBridgeControl",
                "AppleBridgeObjC",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdCore", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
                .product(name: "NIOHTTPTypesHTTP1", package: "swift-nio-extras"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "TopoText", package: "TopoText"),
                .product(name: "TSRP", package: "TSRP"),
            ],
            resources: [.copy("Resources/Shortcuts")]
        ),
        .executableTarget(name: "AppleBridgeCLI", dependencies: ["AppleBridge"]),
        .testTarget(name: "AppleBridgeTests", dependencies: ["AppleBridge", "AppleBridgeControl"]),
    ],
    swiftLanguageModes: [.v6]
)
