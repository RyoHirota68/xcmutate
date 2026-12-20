// swift-tools-version:5.9
import PackageDescription

// A library whose public code is @inlinable, a separate module that uses it (and has @inlinable code of its own),
// and tests that see the library only through that module.
let package = Package(
    name: "InlinableBodies",
    products: [.library(name: "Client", targets: ["Client"])],
    targets: [
        .target(name: "Ranges"),
        .target(name: "Client", dependencies: ["Ranges"]),
        .testTarget(name: "ClientTests", dependencies: ["Client"]),
    ]
)
