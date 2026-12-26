// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TailRoveCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "TailRoveCore", targets: ["TailRoveCore"])],
    targets: [
        .target(name: "TailRoveCore"),
        .testTarget(name: "TailRoveCoreTests", dependencies: ["TailRoveCore"])
    ]
)
