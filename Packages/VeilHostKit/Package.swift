// swift-tools-version: 6.0
import PackageDescription

// Host-only modules. Must not depend on any UI framework or contain user-facing
// localized text (architecture §4.2, §19.1). Clients must never import this package.
let package = Package(
    name: "VeilHostKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "VeilSystem", targets: ["VeilSystem"]),
        .library(name: "VeilEngine", targets: ["VeilEngine"]),
        .library(name: "VeilProviders", targets: ["VeilProviders"]),
        .library(name: "VeilWorkspace", targets: ["VeilWorkspace"]),
        .library(name: "VeilToolchain", targets: ["VeilToolchain"]),
        .library(name: "VeilHostServices", targets: ["VeilHostServices"]),
        .library(name: "VeilSurfaces", targets: ["VeilSurfaces"]),
    ],
    dependencies: [
        .package(path: "../VeilKit"),
        .package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMinor(from: "7.12.1")),
    ],
    targets: [
        // forkpty and window size for the visible terminal (§9.5); the only C in the host.
        .target(name: "CVeilPTY"),
        .target(name: "VeilSystem", dependencies: ["CVeilPTY"]),
        .target(
            name: "VeilEngine",
            dependencies: [
                .product(name: "VeilProtocol", package: "VeilKit"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(name: "VeilProviders", dependencies: ["VeilEngine", "VeilSystem"]),
        .target(name: "VeilWorkspace", dependencies: ["VeilSystem"]),
        .target(name: "VeilToolchain", dependencies: ["VeilSystem"]),
        // The browser control layer over the CEF kernel (§10.4, design doc 03).
        .target(name: "VeilSurfaces", dependencies: ["VeilEngine", "VeilSystem"]),
        .target(
            name: "VeilHostServices",
            dependencies: [
                "VeilEngine", "VeilProviders", "VeilWorkspace", "VeilToolchain", "VeilSystem", "VeilSurfaces",
                .product(name: "VeilProtocol", package: "VeilKit"),
                .product(name: "VeilTransport", package: "VeilKit"),
            ]
        ),
        .testTarget(name: "VeilSystemTests", dependencies: ["VeilSystem"]),
        .testTarget(name: "VeilEngineTests", dependencies: ["VeilEngine"]),
        .testTarget(name: "VeilProvidersTests", dependencies: ["VeilProviders", "VeilToolchain"], resources: [.copy("Fixtures")]),
        .testTarget(name: "VeilWorkspaceTests", dependencies: ["VeilWorkspace"]),
        .testTarget(name: "VeilToolchainTests", dependencies: ["VeilToolchain"]),
        .testTarget(name: "VeilSurfacesTests", dependencies: ["VeilSurfaces", "VeilEngine", "VeilSystem"]),
        .testTarget(
            name: "VeilHostServicesTests",
            dependencies: [
                "VeilHostServices", "VeilToolchain",
                .product(name: "VeilClientRuntime", package: "VeilKit"),
                .product(name: "VeilMedia", package: "VeilKit"),
            ]
        ),
    ]
)
