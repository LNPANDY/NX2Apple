// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NextendoKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "NextendoKit", targets: ["NextendoKit"])],
    targets: [
        .target(name: "NextendoKit"),
        .testTarget(name: "NextendoKitTests", dependencies: ["NextendoKit"])
    ]
)
