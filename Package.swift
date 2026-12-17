// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "apple-bridge",
    platforms: [.macOS(.v27)],
    products: [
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
        .package(
            url: "https://github.com/withmarfa/TopoText.git", revision: "b5f7f08629b93894dbdfb0c8be6f84115a6a8843"),
        .package(
            url: "https://github.com/withmarfa/TSRP.git", revision: "13a72fffd8673f64a1b244b050a69d7f2ccc0543"),
    ],
    targets: [
        .target(name: "AppleBridgeObjC"),
        .target(
            name: "AppleBridge",
            dependencies: [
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
            ]
        ),
        .executableTarget(name: "AppleBridgeCLI", dependencies: ["AppleBridge"]),
        .testTarget(name: "AppleBridgeTests", dependencies: ["AppleBridge", "AppleBridgeCLI"]),
    ],
    swiftLanguageModes: [.v6]
)
