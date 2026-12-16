// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The whole repository is one package: one build graph and one lockfile.
// Module rules (architecture §4.2): the Mac app, the CLI and every VeilKit
// module depend on VeilKit modules only; host modules carry no UI framework
// and no localized text. `Scripts/check-architecture.sh` verifies both, and
// `make build` turns on explicit target dependency import checking.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let kit = "Packages/VeilKit"
let hostKit = "Packages/VeilHostKit"

/// Embeds an Info.plist so an executable has a bundle identity (logging,
/// privacy prompts) and, for the CLI, follows the system language.
func embeddedInfoPlist(_ relativePath: String) -> [LinkerSetting] {
    let path = root.appendingPathComponent(relativePath).path
    return [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", path])]
}

let protobuf = Target.Dependency.product(name: "SwiftProtobuf", package: "swift-protobuf")
let grdb = Target.Dependency.product(name: "GRDB", package: "GRDB.swift")
let hashTrees = Target.Dependency.product(name: "HashTreeCollections", package: "swift-collections")

let package = Package(
    name: "Veil",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        // VeilKit: shared by the host and every client.
        .library(name: "VeilProtocol", targets: ["VeilProtocol"]),
        .library(name: "VeilTransport", targets: ["VeilTransport"]),
        .library(name: "VeilClientRuntime", targets: ["VeilClientRuntime"]),
        .library(name: "VeilMedia", targets: ["VeilMedia"]),
        .library(name: "VeilUI", targets: ["VeilUI"]),
        // VeilHostKit: host only. Clients must never depend on these.
        .library(name: "VeilSystem", targets: ["VeilSystem"]),
        .library(name: "VeilEngine", targets: ["VeilEngine"]),
        .library(name: "VeilProviders", targets: ["VeilProviders"]),
        .library(name: "VeilWorkspace", targets: ["VeilWorkspace"]),
        .library(name: "VeilToolchain", targets: ["VeilToolchain"]),
        .library(name: "VeilSurfaces", targets: ["VeilSurfaces"]),
        .library(name: "VeilHostServices", targets: ["VeilHostServices"]),
        .executable(name: "veild", targets: ["veild"]),
        .executable(name: "veil", targets: ["veil"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", .upToNextMinor(from: "1.41.0")),
        .package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMinor(from: "7.12.1")),
        .package(url: "https://github.com/apple/swift-argument-parser.git", .upToNextMinor(from: "1.8.2")),
        // Persistent hash maps for the engine's resident projections (§6.3).
        .package(url: "https://github.com/apple/swift-collections.git", .upToNextMinor(from: "1.7.7")),
    ],
    targets: [
        // MARK: VeilKit
        .target(name: "VeilProtocol", dependencies: [protobuf], path: "\(kit)/Sources/VeilProtocol"),
        .target(name: "VeilTransport", dependencies: ["VeilProtocol"], path: "\(kit)/Sources/VeilTransport"),
        .target(name: "VeilClientRuntime", dependencies: ["VeilProtocol", "VeilTransport", protobuf], path: "\(kit)/Sources/VeilClientRuntime"),
        // Live surface frames for display: H.264 to sample buffers (§10.2).
        .target(name: "VeilMedia", path: "\(kit)/Sources/VeilMedia"),
        // Shared SwiftUI components and labels for the Mac app.
        .target(name: "VeilUI", dependencies: ["VeilClientRuntime", "VeilProtocol", "VeilMedia"], path: "\(kit)/Sources/VeilUI",
                resources: [.process("Localizable.xcstrings"), .process("Assets.xcassets")]),

        // MARK: VeilHostKit
        // forkpty and window size for the visible terminal (§9.5); the only C in the host.
        .target(name: "CVeilPTY", path: "\(hostKit)/Sources/CVeilPTY"),
        .target(name: "VeilSystem", dependencies: ["CVeilPTY"], path: "\(hostKit)/Sources/VeilSystem"),
        .target(name: "VeilEngine", dependencies: ["VeilProtocol", grdb, hashTrees], path: "\(hostKit)/Sources/VeilEngine"),
        .target(name: "VeilProviders", dependencies: ["VeilEngine", "VeilSystem", "VeilProtocol"], path: "\(hostKit)/Sources/VeilProviders"),
        .target(name: "VeilWorkspace", dependencies: ["VeilSystem"], path: "\(hostKit)/Sources/VeilWorkspace"),
        .target(name: "VeilToolchain", dependencies: ["VeilSystem"], path: "\(hostKit)/Sources/VeilToolchain"),
        // The browser control layer over the CEF kernel (§10.4, design doc 03).
        .target(name: "CVeilFile", path: "\(hostKit)/Sources/CVeilFile"),
        .target(name: "VeilSurfaces", dependencies: ["CVeilFile", "VeilEngine", "VeilSystem", "VeilProtocol"], path: "\(hostKit)/Sources/VeilSurfaces"),
        .target(
            name: "VeilHostServices",
            dependencies: ["VeilEngine", "VeilProviders", "VeilWorkspace", "VeilToolchain", "VeilSystem", "VeilSurfaces",
                           "VeilProtocol", "VeilTransport", protobuf, grdb],
            path: "\(hostKit)/Sources/VeilHostServices"
        ),

        // MARK: Executables
        .executableTarget(name: "veild", dependencies: ["VeilEngine", "VeilHostServices", "VeilProviders"], path: "Apps/VeilHost/Sources/veild",
                          linkerSettings: embeddedInfoPlist("Apps/VeilHost/Info.plist")),
        .executableTarget(
            name: "veil",
            dependencies: ["VeilClientRuntime", "VeilProtocol", "VeilTransport", protobuf, .product(name: "ArgumentParser", package: "swift-argument-parser")],
            path: "Apps/VeilCLI/Sources/veil",
            resources: [.process("Localizable.xcstrings")],
            linkerSettings: embeddedInfoPlist("Apps/VeilCLI/Info.plist")
        ),

        // MARK: Tests
        // Shared by every test target: polling instead of fixed sleeps.
        .target(name: "VeilTestSupport", path: "Packages/VeilTestSupport"),
        .testTarget(name: "VeilProtocolTests", dependencies: ["VeilProtocol"], path: "\(kit)/Tests/VeilProtocolTests"),
        .testTarget(name: "VeilTransportTests", dependencies: ["VeilTransport", "VeilProtocol"], path: "\(kit)/Tests/VeilTransportTests"),
        .testTarget(name: "VeilClientRuntimeTests", dependencies: ["VeilTestSupport", "VeilClientRuntime", "VeilProtocol", "VeilTransport"],
                    path: "\(kit)/Tests/VeilClientRuntimeTests"),
        .testTarget(name: "VeilUITests", dependencies: ["VeilTestSupport", "VeilUI", "VeilClientRuntime", "VeilProtocol", "VeilTransport", "VeilMedia", protobuf], path: "\(kit)/Tests/VeilUITests"),
        .testTarget(name: "VeilSystemTests", dependencies: ["VeilSystem"], path: "\(hostKit)/Tests/VeilSystemTests"),
        .testTarget(name: "VeilEngineTests", dependencies: ["VeilEngine", "VeilProtocol"], path: "\(hostKit)/Tests/VeilEngineTests"),
        .testTarget(name: "VeilProvidersTests", dependencies: ["VeilProviders", "VeilToolchain", "VeilEngine", "VeilSystem", "VeilProtocol"],
                    path: "\(hostKit)/Tests/VeilProvidersTests", resources: [.copy("Fixtures")]),
        .testTarget(name: "VeilWorkspaceTests", dependencies: ["VeilWorkspace"], path: "\(hostKit)/Tests/VeilWorkspaceTests"),
        .testTarget(name: "VeilToolchainTests", dependencies: ["VeilToolchain", "VeilSystem"], path: "\(hostKit)/Tests/VeilToolchainTests"),
        .testTarget(name: "VeilSurfacesTests", dependencies: ["VeilSurfaces", "VeilEngine", "VeilSystem", "VeilProtocol"],
                    path: "\(hostKit)/Tests/VeilSurfacesTests"),
        .testTarget(
            name: "VeilHostServicesTests",
            dependencies: ["VeilTestSupport", "VeilHostServices", "VeilToolchain", "VeilEngine", "VeilProviders", "VeilWorkspace", "VeilSurfaces", "VeilSystem",
                           "VeilProtocol", "VeilTransport", "VeilClientRuntime", "VeilMedia", grdb],
            path: "\(hostKit)/Tests/VeilHostServicesTests"
        ),
        .testTarget(name: "VeilCLITests", dependencies: ["veil", "VeilProtocol"], path: "Apps/VeilCLI/Tests/VeilCLITests"),
    ]
)
