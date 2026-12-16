// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UnevenInOneTarget",
    products: [.library(name: "Fares", targets: ["Fares"])],
    targets: [
        .target(name: "Fares"),
        .testTarget(name: "AFareTests", dependencies: ["Fares"]),
        .testTarget(name: "BFareTests", dependencies: ["Fares"]),
    ]
)
