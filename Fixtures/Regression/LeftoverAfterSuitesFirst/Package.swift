// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LeftoverAfterSuitesFirst",
    products: [.library(name: "Drafts", targets: ["Drafts"])],
    targets: [
        .target(name: "Drafts"),
        .testTarget(name: "DraftsTests", dependencies: ["Drafts"]),
    ]
)
