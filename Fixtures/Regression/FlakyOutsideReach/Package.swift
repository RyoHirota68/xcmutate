// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FlakyOutsideReach",
    products: [.library(name: "FlakyOutsideReach", targets: ["FlakyOutsideReach"])],
    targets: [
        .target(name: "FlakyOutsideReach"),
        .testTarget(name: "FlakyOutsideReachTests", dependencies: ["FlakyOutsideReach"]),
    ]
)
