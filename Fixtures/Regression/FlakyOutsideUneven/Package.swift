// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FlakyOutsideUneven",
    products: [.library(name: "Fares", targets: ["Fares"])],
    targets: [
        .target(name: "Fares"),
        .testTarget(name: "FaresTests", dependencies: ["Fares"]),
    ]
)
