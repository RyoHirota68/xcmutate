// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "xcmutate",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "xcmutate", targets: ["xcmutate"]),
        .library(name: "MutatorCore", targets: ["MutatorCore"]),
        .library(name: "MutatorRunner", targets: ["MutatorRunner"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2"),
    ],
    targets: [
        .target(
            name: "MutatorCore",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
                .product(name: "SwiftOperators", package: "swift-syntax"),
            ]
        ),
        .target(
            name: "MutatorRunner",
            dependencies: ["MutatorCore", .product(name: "Yams", package: "Yams")]
        ),
        .executableTarget(
            name: "xcmutate",
            dependencies: [
                "MutatorCore",
                "MutatorRunner",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "MutatorCoreTests",
            dependencies: ["MutatorCore", "MutatorRunner"]
        ),
        // The commands of the executable, parsed and validated in the test process: the code of Sources/xcmutate that
        // decides what a command line may say is reached here, where self-mutation can mutate it (#438), and not only
        // through the built executable (CommandLineTests, which self-mutation.sh leaves out)
        .testTarget(
            name: "CommandTests",
            dependencies: ["xcmutate"]
        ),
        // The tests of the repository's scripts. They depend on none of the tool's modules, so they cannot run its code,
        // and scripts/self-mutation.sh leaves them out (#404)
        .testTarget(
            name: "ScriptTests",
            dependencies: []
        ),
    ]
)
