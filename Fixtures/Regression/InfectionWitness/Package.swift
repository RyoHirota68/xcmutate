// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "InfectionWitness",
    products: [.library(name: "Ages", targets: ["Ages"])],
    targets: [
        .target(name: "Ages"),
        .testTarget(name: "AgeTests", dependencies: ["Ages"]),
    ]
)
