// swift-tools-version: 6.0
import PackageDescription

// Kept inside the shell tree so the bundled Swift package also builds on its own.
let package = Package(
    name: "MotionInput",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "MotionInput", targets: ["MotionInput"])],
    targets: [.target(name: "MotionInput")]
)
