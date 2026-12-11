// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Embeds Info.plist so the daemon has a bundle identity (logging, privacy prompts).
let infoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Info.plist").path

let package = Package(
    name: "VeilHost",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "veild", targets: ["veild"])],
    dependencies: [.package(path: "../../Packages/VeilHostKit")],
    targets: [
        .executableTarget(
            name: "veild",
            dependencies: [
                .product(name: "VeilHostServices", package: "VeilHostKit"),
                .product(name: "VeilProviders", package: "VeilHostKit"),
            ],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", infoPlist])]
        ),
    ]
)
