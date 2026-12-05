// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "P2PKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "P2PKit", targets: ["P2PKit"])],
    targets: [
        .binaryTarget(name: "NXP2PFFI", path: "NXP2PFFI.xcframework"),
        .target(name: "P2PKit", dependencies: ["NXP2PFFI"],
                linkerSettings: [.linkedFramework("Network"), .linkedFramework("SystemConfiguration")]),
        .testTarget(name: "P2PKitTests", dependencies: ["P2PKit"])
    ]
)
