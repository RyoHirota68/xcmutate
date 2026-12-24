// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Checkout",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "Checkout", targets: ["Checkout"])],
    targets: [
        .target(name: "Checkout"),
        .testTarget(name: "CheckoutTests", dependencies: ["Checkout"]),
    ]
)
