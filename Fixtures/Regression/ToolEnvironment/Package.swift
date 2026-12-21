// swift-tools-version:5.9
import PackageDescription

// Tests that behave differently by an environment variable of the caller (a test that skips itself when CI is set),
// and a test that expects a failure with an issue matcher. Under xcodebuild a test gets only a few variables of the
// caller's environment; a test process that the tool starts itself must get the same.
let package = Package(
    name: "ToolEnvironment",
    platforms: [.macOS(.v13)],
    products: [.library(name: "ToolEnvironment", targets: ["Labels"])],
    targets: [
        .target(name: "Labels"),
        .testTarget(name: "LabelsTests", dependencies: ["Labels"]),
    ]
)
