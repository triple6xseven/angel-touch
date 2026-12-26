// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZXCEditing",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "EditingCore", targets: ["EditingCore"])],
    targets: [
        .target(name: "EditingCore"),
        .testTarget(name: "EditingCoreTests", dependencies: ["EditingCore"])
    ]
)
