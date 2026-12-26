import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The first stage of a run: which mutants it examines, decided from the sources alone (`SelectedMutants.make`).
@Suite struct SelectedMutantsTests {
    private static let first = """
    func add(_ a: Int, _ b: Int) -> Int { a + b }
    func isPositive(_ x: Int) -> Bool { x > 0 }
    func both(_ a: Bool, _ b: Bool) -> Bool { a && b }
    """
    private static let second = """
    func scale(_ x: Int) -> Int { x * 2 - 1 }
    func less(_ a: Int, _ b: Int) -> Bool { a < b }
    """

    private func withSources(_ files: [String: String], _ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SelectedMutantsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, text) in files {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        try body(root)
    }

    private func configuration(_ root: URL, files: [String] = ["A.swift", "B.swift"],
                               _ change: (inout RunConfiguration) -> Void = { _ in }) -> RunConfiguration {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: root, files: files, changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: root.appendingPathComponent(".xcmutate-work"))
        change(&config)
        return config
    }

    /// The selection, without its lines.
    private func quietly(_ config: RunConfiguration) throws -> SelectedMutants {
        try SelectedMutants.make(config) { _ in }
    }

    private func everything(_ root: URL) throws -> SelectedMutants {
        try quietly(configuration(root))
    }

    /// The selection and the lines that it wrote (on standard error in a run).
    private func make(_ config: RunConfiguration) throws -> (SelectedMutants, [String]) {
        var lines: [String] = []
        let selection = try SelectedMutants.make(config) { lines.append($0) }
        return (selection, lines)
    }

    @Test func selectsEveryMutantInTheOrderOfTheFilesWithConsecutiveIDs() throws {
        try withSources(["A.swift": Self.first, "B.swift": Self.second]) { root in
            let (selection, lines) = try make(configuration(root))
            #expect(lines.isEmpty)
            #expect(selection.selected.count > 4)
            #expect(selection.selected.map(\.id) == Array(0..<selection.selected.count))
            #expect(selection.switchCount == selection.selected.count)
            let files = selection.selected.map(\.file)
            #expect(files == files.filter { $0 == "A.swift" } + files.filter { $0 == "B.swift" })
            #expect(selection.allKeys == Set(selection.selected.map(\.key)))
            #expect(selection.sources == ["A.swift": Self.first, "B.swift": Self.second])
            #expect(selection.sampling == nil && selection.sampleRanks == nil && selection.shard == nil)
            #expect(selection.warnings.isEmpty && selection.skipped.isEmpty)
        }
    }

    @Test func anEmptyDiffSelectsNothingButKnowsEveryKeyOfTheFiles() throws {
        try withSources(["A.swift": Self.first, "B.swift": Self.second]) { root in
            let all = try everything(root)
            let selection = try quietly(configuration(root) { $0.changedLines = [:] })
            #expect(selection.selected.isEmpty)
            #expect(selection.switchCount == 0)
            // Stale accepted keys are those outside every file's mutants, not only outside the diff
            #expect(selection.allKeys == all.allKeys)
            // Only the second line of B.swift changed
            let part = try quietly(configuration(root) { $0.changedLines = ["B.swift": [2...2]] })
            #expect(!part.selected.isEmpty)
            #expect(part.selected.allSatisfy { $0.file == "B.swift" && $0.start.line == 2 })
            #expect(part.selected.map(\.id) == Array(0..<part.selected.count))
            #expect(part.allKeys == all.allKeys)
        }
    }

    @Test func onlyKeepsTheOrderOfTheSourcesAndWarnsOfUnknownKeys() throws {
        try withSources(["A.swift": Self.first, "B.swift": Self.second]) { root in
            let all = try everything(root)
            let wanted = [all.selected[4].key, all.selected[1].key, "A.swift::x::arith::0", all.selected[1].key]
            let (selection, lines) = try make(configuration(root) { $0.onlyKeys = wanted })
            #expect(selection.selected.map(\.key) == [all.selected[1].key, all.selected[4].key])
            // A key given twice is counted once among the different ones, so that a list cut short shows in the numbers
            #expect(lines == ["warning: --only: no mutant with key \(RetryUnresolved.shown(key: "A.swift::x::arith::0"))",
                              "--only: 4 keys given (3 different ones), 2 mutants selected"])
            let (_, distinct) = try make(configuration(root) { $0.onlyKeys = [all.selected[4].key, all.selected[1].key] })
            #expect(distinct == ["--only: 2 keys given, 2 mutants selected"])
            // The ids stay those of the whole file: the embedding has a switch for every mutant of the files
            #expect(selection.selected.map(\.id) == [1, 4])
            #expect(selection.switchCount == all.switchCount)
            #expect(selection.warnings.map(\.kind) == ["unknownKey"])
            #expect(selection.warnings.first?.key == "A.swift::x::arith::0")
        }
    }

    @Test func onlyWithNoKnownKeyStopsAndRetryWithNoKnownKeySelectsNothing() throws {
        try withSources(["A.swift": Self.first, "B.swift": Self.second]) { root in
            #expect(throws: RunError.self) {
                try quietly(configuration(root) { $0.onlyKeys = ["A.swift::x::arith::0"] })
            }
            let (retry, retryLines) = try make(configuration(root) { $0.onlyKeys = ["A.swift::x::arith::0"]; $0.retryingGaps = true })
            #expect(retry.selected.isEmpty)
            #expect(retry.warnings.map(\.kind) == ["unknownKey"])
            #expect(retryLines == ["warning: --retry-unresolved: no mutant with key \(RetryUnresolved.shown(key: "A.swift::x::arith::0"))",
                                   "--retry-unresolved: 1 keys given, 0 mutants selected"])
            let (noGaps, noGapLines) = try make(configuration(root) { $0.retryingGaps = true })
            #expect(noGaps.selected.isEmpty && noGaps.warnings.isEmpty)
            #expect(noGapLines == ["--retry-unresolved: 0 keys given, 0 mutants selected"])
        }
    }

    @Test func samplesBeforeShardingSoThatTheShardsTogetherHoldTheSample() throws {
        try withSources(["A.swift": Self.first, "B.swift": Self.second]) { root in
            let all = try everything(root)
            let limit = all.selected.count - 2
            let (sample, sampleLines) = try make(configuration(root) { $0.maxMutants = limit })
            #expect(sample.selected.count == limit)
            let sampling = try #require(sample.sampling)
            #expect(sampleLines == [MutantSelection.samplingMessage(sampling)])
            #expect(sample.warnings.map(\.message) == sampleLines)
            #expect(sample.sampling?.candidates == all.selected.count)
            #expect(Set(sample.sampling?.omittedKeys ?? []) == all.allKeys.subtracting(sample.selected.map(\.key)))
            #expect(Set(sample.sampleRanks?.keys.map { $0 } ?? []) == Set(sample.selected.map(\.key)))
            #expect(sample.warnings.map(\.kind) == ["sampled"])
            // Report order is that of the sources, not that of the sample
            #expect(sample.selected.map(\.id) == sample.selected.map(\.id).sorted())

            var union: [String] = []
            for index in 1...3 {
                let (shard, shardLines) = try make(configuration(root) { $0.maxMutants = limit; $0.shard = (index, 3) })
                #expect(shard.shard?.candidates == limit)
                #expect(shardLines == [MutantSelection.samplingMessage(sampling), "--shard \(index)/3: \(shard.selected.count) of \(limit) mutants"])
                #expect(shard.shard?.candidatesDigest == ShardAssignment.digest(sample.selected.map(\.key)))
                #expect(shard.sampleRanks == sample.sampleRanks)
                union += shard.selected.map(\.key)
            }
            #expect(union.sorted() == sample.selected.map(\.key).sorted())
        }
    }

    @Test func anEmptyShardSelectsNothingAndStillDescribesTheCandidates() throws {
        try withSources(["A.swift": "func one(_ x: Int) -> Bool { x > 0 }\n"]) { root in
            let all = try quietly(configuration(root, files: ["A.swift"]))
            let count = all.selected.count + 3
            let shards = try (1...count).map { index in try quietly(configuration(root, files: ["A.swift"]) { $0.shard = (index, count) }) }
            let empty = try #require(shards.first { $0.selected.isEmpty })
            #expect(empty.shard?.candidates == all.selected.count)
            #expect(empty.shard?.count == count)
            #expect(shards.map(\.selected.count).reduce(0, +) == all.selected.count)
        }
    }

    @Test func aFileThatDoesNotParseIsSkippedWithAWarningAndTheOthersAreRead() throws {
        try withSources(["A.swift": "func broken( {\n", "B.swift": Self.second]) { root in
            let (selection, lines) = try make(configuration(root))
            #expect(selection.skipped["A.swift"] != nil)
            #expect(lines == selection.warnings.map { "warning: " + $0.message })
            #expect(selection.warnings.map(\.kind) == ["skippedFile"])
            #expect(selection.warnings.first?.file == "A.swift")
            #expect(!selection.selected.isEmpty && selection.selected.allSatisfy { $0.file == "B.swift" })
        }
    }

    @Test func mutantsInFilesOfMacroTargetsAreCountedInAWarning() throws {
        let manifest = "let package = Package(name: \"Kit\", targets: [.macro(name: \"KitMacros\"), .target(name: \"Kit\")])\n"
        let macroFile = "Sources/KitMacros/A.swift", plainFile = "Sources/Kit/B.swift"
        try withSources(["Package.swift": manifest, macroFile: Self.first, plainFile: Self.second]) { root in
            let (selection, lines) = try make(configuration(root, files: [macroFile, plainFile]))
            #expect(selection.macroTargetFiles == [macroFile: "KitMacros"])
            // Only the mutants of the macro target's file are counted
            let inMacroTarget = selection.selected.filter { $0.file == macroFile }.count
            #expect(inMacroTarget > 0 && inMacroTarget < selection.selected.count)
            // and the two files have different numbers of mutants, so that counting the other file would show
            #expect(inMacroTarget * 2 != selection.selected.count)
            let warning = try #require(MacroTargets.warning(mutantCount: inMacroTarget, files: [macroFile: "KitMacros"]))
            #expect(selection.warnings == [warning])
            #expect(lines == ["warning: " + warning.message])
            // Without a mutant in the macro target, no warning
            let (plain, plainLines) = try make(configuration(root, files: [plainFile]))
            #expect(plain.macroTargetFiles.isEmpty && plain.warnings.isEmpty && plainLines.isEmpty)
        }
    }

    @Test func aFileThatCannotBeReadStopsTheRun() throws {
        try withSources(["B.swift": Self.second]) { root in
            #expect(throws: RunError.self) { try everything(root) }
        }
    }
}
