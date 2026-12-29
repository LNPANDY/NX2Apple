// swift-tools-version: 6.0
import PackageDescription

// Lives inside the shell so the launcher's bundled copy is self-contained.
let package = Package(
    name: "PadDiagram",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "PadDiagram", targets: ["PadDiagram"]),
        .library(name: "PadHardware", targets: ["PadHardware"])
    ],
    targets: [
        .target(name: "PadDiagram"),
        .target(name: "PadHardware", dependencies: ["PadDiagram"])
    ]
)
