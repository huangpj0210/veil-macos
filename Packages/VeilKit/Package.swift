// swift-tools-version: 6.0
import PackageDescription

// Shared by the host and every client. UI code may depend on this package only (architecture §4.2).
let package = Package(
    name: "VeilKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "VeilProtocol", targets: ["VeilProtocol"]),
        .library(name: "VeilTransport", targets: ["VeilTransport"]),
        .library(name: "VeilClientRuntime", targets: ["VeilClientRuntime"]),
        .library(name: "VeilUI", targets: ["VeilUI"]),
        .library(name: "VeilMedia", targets: ["VeilMedia"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", .upToNextMinor(from: "1.41.0")),
    ],
    targets: [
        .target(
            name: "VeilProtocol",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        .target(name: "VeilTransport", dependencies: ["VeilProtocol"]),
        .target(name: "VeilClientRuntime", dependencies: ["VeilProtocol", "VeilTransport"]),
        // Live surface frames for display: H.264 to sample buffers (§10.2).
        .target(name: "VeilMedia"),
        // Shared SwiftUI components and labels for the Mac and iOS apps.
        .target(name: "VeilUI", dependencies: ["VeilClientRuntime", "VeilProtocol", "VeilMedia"],
                resources: [.process("Localizable.xcstrings"), .process("Assets.xcassets")]),
        .testTarget(name: "VeilProtocolTests", dependencies: ["VeilProtocol"]),
        .testTarget(name: "VeilTransportTests", dependencies: ["VeilTransport"]),
        .testTarget(name: "VeilClientRuntimeTests", dependencies: ["VeilClientRuntime"]),
        .testTarget(name: "VeilUITests", dependencies: ["VeilUI"]),
    ]
)
