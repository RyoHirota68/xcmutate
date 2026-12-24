import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// Files of macro targets: their mutants take effect only in macro-expansion tests, and every report says so.
@Suite("Macro targets")
struct MacroTargetTests {
    static let manifest = """
    // swift-tools-version: 6.0
    import CompilerPluginSupport
    import PackageDescription

    let package = Package(
        name: "Kit",
        targets: [
            .target(name: "Kit", dependencies: ["KitMacros"]),
            .macro(
                name: "KitMacros",
                dependencies: [.product(name: "SwiftCompilerPlugin", package: "swift-syntax")]
            ),
            Target.macro(name: "OtherMacros", path: "./Plugins/Other/"),
            .macro(name: "Hidden", path: hiddenPath),
            .testTarget(name: "KitMacrosTests", dependencies: ["KitMacros"]),
        ]
    )
    """

    @Test func theManifestNamesItsMacroTargets() {
        #expect(PackageManifest.macroTargets(inManifest: Self.manifest) == [
            PackageManifest.MacroTarget(name: "KitMacros", path: nil),
            PackageManifest.MacroTarget(name: "OtherMacros", path: "./Plugins/Other/"),
        ])
        // Not a macro target: a member named `macro` of something else, a name that is not a literal
        #expect(PackageManifest.macroTargets(inManifest: "let a = Foo.macro(name: \"X\"); let b = .macro(name: n)").isEmpty)
        // `sources:` and `exclude:`; left out when one of them is not made of literals
        #expect(PackageManifest.macroTargets(inManifest: """
            .macro(name: "M", path: "Sources", sources: ["Macros", "Shared/Names.swift"], exclude: ["Macros/Old"])
            .macro(name: "N", sources: names)
            .macro(name: "O", exclude: ["a", other])
            """) == [PackageManifest.MacroTarget(name: "M", path: "Sources", sources: ["Macros", "Shared/Names.swift"], exclude: ["Macros/Old"])])
    }

    @Test func filesAreMatchedToTheNearestPackage() throws {
        try withTemporaryDirectory { root in
            let fm = FileManager.default
            func write(_ path: String, _ text: String = "") throws {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            try write("Packages/Kit/Package.swift", Self.manifest)
            try write("Packages/Kit/Package@swift-5.9.swift", ".macro(name: \"OldMacros\")")
            // A nested package with a target of the same name: its own manifest decides
            try write("Packages/Kit/Nested/Package.swift", ".target(name: \"KitMacros\")")
            // Other Swift files and other files beside the manifest are not manifests
            try write("Packages/Kit/Helpers.swift", ".macro(name: \"StrayMacros\")")
            try write("Packages/Kit/Package@swift-6.0.swift.orig", ".macro(name: \"BackupMacros\")")
            let files = [
                // A file outside any package does not end the search
                "App/View.swift",
                "Packages/Kit/Sources/KitMacros/Plugin.swift",
                "Packages/Kit/Sources/KitMacros/Helpers/Names.swift",
                "Packages/Kit/Sources/Kit/Kit.swift",
                "Packages/Kit/Sources/KitMacrosExtra/X.swift",
                "Packages/Kit/Plugins/Other/Other.swift",
                "Packages/Kit/Source/OldMacros/Old.swift",
                "Packages/Kit/Nested/Sources/KitMacros/N.swift",
                "Packages/Kit/Sources/StrayMacros/S.swift",
                "Packages/Kit/Sources/BackupMacros/B.swift",
            ]
            #expect(MacroTargets.locate(files: files, root: root) == [
                "Packages/Kit/Sources/KitMacros/Plugin.swift": "KitMacros",
                "Packages/Kit/Sources/KitMacros/Helpers/Names.swift": "KitMacros",
                "Packages/Kit/Plugins/Other/Other.swift": "OtherMacros",
                "Packages/Kit/Source/OldMacros/Old.swift": "OldMacros",
            ])
            // Another target in the same directory, told apart by `sources:`
            try write("Shared/Package.swift", """
                let targets: [Target] = [
                    .macro(name: "M", path: "Sources", sources: ["Macros"], exclude: ["Macros/Old"]),
                    .target(name: "Lib", path: "Sources", sources: ["Lib"]),
                    .macro(name: "M2", path: "Sources", sources: ["Macros2"]),
                ]
                """)
            #expect(MacroTargets.locate(files: ["Shared/Sources/Macros/M.swift", "Shared/Sources/Macros/Old/O.swift", "Shared/Sources/Lib/L.swift", "Shared/Sources/MacrosX/X.swift", "Shared/Sources/Macros2/N.swift"], root: root)
                    == ["Shared/Sources/Macros/M.swift": "M", "Shared/Sources/Macros2/N.swift": "M2"])
            // A package at the root
            try write("Package.swift", ".macro(name: \"RootMacros\")")
            #expect(MacroTargets.locate(files: ["Sources/RootMacros/M.swift", "Sources/Root/R.swift"], root: root) == ["Sources/RootMacros/M.swift": "RootMacros"])
            // A target whose directory is the package's own, at the root, with a file among its sources
            try write("Package.swift", ".macro(name: \"RootMacros\", path: \".\", sources: [\"Macros\", \"Names.swift\"])")
            #expect(MacroTargets.locate(files: ["Macros/A.swift", "Names.swift", "NamesX.swift", "Other/B.swift"], root: root)
                    == ["Macros/A.swift": "RootMacros", "Names.swift": "RootMacros"])
        }
    }

    static func report() -> RunReport {
        let macroFile = "Sources/KitMacros/Plugin.swift"
        var report = ConfigJournalAndReportTests.report([(.killed, macroFile), (.survived, macroFile), (.notReached, macroFile), (.survived, "Sources/Kit/Kit.swift")])
        report.macroTargetFiles = [macroFile: "KitMacros"]
        report.warnings = [MacroTargets.warning(mutantCount: 3, files: report.macroTargetFiles!)!]
        return report
    }

    @Test func everyReportMarksTheFilesOfMacroTargets() throws {
        let report = Self.report()
        #expect(report.warnings[0].kind == "macroTarget")
        #expect(report.warnings[0].message.hasPrefix("3 mutants are in files of macro targets (KitMacros: Sources/KitMacros/Plugin.swift). The compiler expands"))
        #expect(MacroTargets.warning(mutantCount: 0, files: report.macroTargetFiles!) == nil)
        #expect(MacroTargets.warning(mutantCount: 2, files: [:]) == nil)

        let text = TextReport.render(report)
        #expect(text.contains("Sources/KitMacros/Plugin.swift (detected 1, survived 1, not reached 1; macro target KitMacros: expansion tests only)"))
        #expect(text.contains("Sources/Kit/Kit.swift (detected 0, survived 1, not reached 0)\n"))
        #expect(text.contains("    " + MacroTargets.nextStep(.survived)))
        #expect(text.contains("    " + MacroTargets.nextStep(.notReached)))
        #expect(MacroTargets.nextStep(.notReached).contains("usually only on the host platform"))
        #expect(text.contains("[macroTarget] 3 mutants are in files of macro targets"))

        let markdown = MarkdownReport.render(report)
        #expect(markdown.contains("| `Sources/KitMacros/Plugin.swift` (macro target `KitMacros`: expansion tests only) |"))
        #expect(markdown.contains("| `Sources/Kit/Kit.swift` |"))
        #expect(markdown.contains("- `macroTarget`: 3 mutants"))

        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as! [String: Any]
        #expect(json["macroTargetFiles"] as? [String: String] == ["Sources/KitMacros/Plugin.swift": "KitMacros"])
        let scores = json["fileScores"] as! [[String: Any]]
        #expect(scores.first { $0["file"] as? String == "Sources/KitMacros/Plugin.swift" }?["macroTarget"] as? String == "KitMacros")
        #expect(scores.first { $0["file"] as? String == "Sources/Kit/Kit.swift" }?["macroTarget"] == nil)
        // A report without macro targets has no such field
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: ConfigJournalAndReportTests.report([(.killed, "A.swift")])))) as! [String: Any]
        #expect(plain["macroTargetFiles"] == nil)
        // A report read back keeps the files
        let decoded = try JSONDecoder().decode(RunReport.self, from: JSONEncoder().encode(report))
        #expect(decoded.macroTargetFiles == report.macroTargetFiles)

        let stryker = StrykerReport(report: report, readSource: { _ in "" })
        let reasons = stryker.files["Sources/KitMacros/Plugin.swift"]!.mutants.map { $0.statusReason ?? "" }
        #expect(reasons.count == 3 && reasons.allSatisfy { $0.contains("macro target KitMacros: judged by the tests that run the macro implementation in the test process") })
        #expect(stryker.files["Sources/Kit/Kit.swift"]!.mutants.allSatisfy { $0.statusReason?.contains("macro target") != true })

        let agent = AgentReport(report: report)
        #expect(agent.scopes.first { $0.file == "Sources/KitMacros/Plugin.swift" }?.macroTarget == "KitMacros")
        #expect(agent.scopes.first { $0.file == "Sources/Kit/Kit.swift" }?.macroTarget == nil)
        #expect(agent.fixes["macroTarget"] == ReportText.macroTargetHint)
        #expect(AgentReport(report: ConfigJournalAndReportTests.report([(.survived, "A.swift")])).fixes["macroTarget"] == nil)

        // The selection and infection still count
        var narrowed = report
        narrowed.testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], skipTesting: ["KitMacrosTests"], matches: [])
        narrowed.results[1].infection = .infected
        let narrowedText = TextReport.render(narrowed)
        #expect(narrowedText.contains("    Check the test selection (it may leave out the macro-expansion tests), or add a macro-expansion test"))
        #expect(narrowedText.contains("    A test input changes this value and no test fails: in the macro-expansion test that runs it, assert on the expansion"))
        #expect(MacroTargets.nextStep(.survived, infection: .notInfected).hasPrefix("No test input changes this value. Add a macro-expansion test"))
        // A survivor that ran only against the narrowed tests is run again before anything else, in a macro target too
        var onlyNarrowed = report
        onlyNarrowed.results[1].narrowedOnly = true
        #expect(ReportText.nextStep(onlyNarrowed.results[1], onlyNarrowed) == "Run again without --no-recheck-survivors before writing a test.")

        // The reports that give a next step per gap
        #expect(GitHubReport.render(report, workspace: nil).contains(MacroTargets.nextStep(.survived)))
        #expect(XcodeReport.render(report).contains(MacroTargets.nextStep(.notReached)))
    }

    /// Shards: one warning, with the mutants of all shards counted, and the files of all shards.
    @Test func mergedShardsCountTheMutantsOfEveryShard() throws {
        let keys = ShardTests.keys
        let shards = (1...2).map { index -> RunReport in
            var report = ShardTests.shard(index, of: 2, pending: [keys[0]])
            report.macroTargetFiles = ["App/Cart.swift": "CartMacros"]
            let mine = report.results.count + report.pendingKeys.count
            report.warnings = [MacroTargets.warning(mutantCount: mine, files: report.macroTargetFiles!)!]
            return report
        }
        let merged = try ShardMerge.merge(ShardTests.named(shards))
        #expect(merged.macroTargetFiles == ["App/Cart.swift": "CartMacros"])
        let warnings = merged.warnings.filter { $0.kind == "macroTarget" }
        #expect(warnings.count == 1)
        #expect(warnings.first?.message.hasPrefix("\(keys.count) mutants are in files of macro targets (CartMacros: App/Cart.swift)") == true)
    }
}
