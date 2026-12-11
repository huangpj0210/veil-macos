// swift-tools-version: 6.0
import Foundation
import PackageDescription

// The embedded Info.plist lets the tool follow the system language
// (CFBundleAllowMixedLocalizations); all user-facing text is in the catalog.
let infoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Info.plist").path

let package = Package(
    name: "VeilCLI",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "veil", targets: ["veil"])],
    dependencies: [
        .package(path: "../../Packages/VeilKit"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", .upToNextMinor(from: "1.8.2")),
    ],
    targets: [
        .executableTarget(
            name: "veil",
            dependencies: [
                .product(name: "VeilClientRuntime", package: "VeilKit"),
                .product(name: "VeilProtocol", package: "VeilKit"),
                .product(name: "VeilTransport", package: "VeilKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            resources: [.process("Localizable.xcstrings")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", infoPlist])]
        ),
    ]
)
