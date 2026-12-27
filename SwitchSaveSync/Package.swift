// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwitchSaveSync",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
    ],
    products: [
        .library(name: "SwitchSaveSync", targets: ["SwitchSaveSync"]),
    ],
    targets: [
        .target(
            name: "SwitchSaveSync",
            path: "Sources/SwitchSaveSync"
        ),
        .testTarget(
            name: "SwitchSaveSyncTests",
            dependencies: ["SwitchSaveSync"],
            path: "Tests/SwitchSaveSyncTests"
        ),
    ]
)
