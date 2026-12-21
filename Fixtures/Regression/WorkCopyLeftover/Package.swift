// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WorkCopyLeftover",
    products: [.library(name: "WorkCopyLeftover", targets: ["WorkCopyLeftover"])],
    targets: [
        .target(name: "WorkCopyLeftover"),
        .testTarget(name: "WorkCopyLeftoverTests", dependencies: ["WorkCopyLeftover"]),
    ]
)
