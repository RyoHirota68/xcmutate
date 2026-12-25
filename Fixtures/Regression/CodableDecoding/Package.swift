// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CodableDecoding",
    products: [.library(name: "Inventory", targets: ["Inventory"])],
    targets: [
        .target(name: "Inventory"),
        .testTarget(name: "InventoryTests", dependencies: ["Inventory"]),
    ]
)
