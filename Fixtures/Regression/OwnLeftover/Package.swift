// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OwnLeftover",
    products: [.library(name: "OwnLeftover", targets: ["OwnLeftover"])],
    targets: [
        .target(name: "OwnLeftover"),
        .testTarget(name: "OwnLeftoverTests", dependencies: ["OwnLeftover"]),
    ]
)
