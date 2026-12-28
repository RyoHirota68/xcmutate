import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// `run --shard k/n` and `merge`: the split, and the checks that keep missing work from passing a gate.
@Suite("--shard and merge")
struct ShardTests {
    static let keys = (0..<40).map { "App/Cart.swift::Cart.total()::boundary::\(String($0, radix: 16))" }

    /// The report of shard `index` of `count` over `keys`, with every mutant Killed except those given.
    static func shard(_ index: Int, of count: Int, keys: [String] = keys, survived: Set<String> = [], pending: Set<String> = []) -> RunReport {
        let mine = keys.filter { ShardAssignment.share(of: $0, count: count) == index - 1 }
        var report = ConfigJournalAndReportTests.report([])
        report.results = mine.filter { !pending.contains($0) }.enumerated().map { i, key in
            var m = ConfigJournalAndReportTests.mutant(i)
            m.key = key
            return MutantResult(mutant: m, status: survived.contains(key) ? .survived : .killed, killedBy: [], durationSeconds: 1, attempts: 1, detail: nil)
        }
        report.pendingKeys = mine.filter { pending.contains($0) }
        report.interrupted = !report.pendingKeys.isEmpty
        report.shard = RunReport.Shard(index: index, count: count, candidates: keys.count, candidatesDigest: ShardAssignment.digest(keys))
        return report
    }

    static func named(_ reports: [RunReport]) -> [(name: String, report: RunReport)] {
        reports.map { ("shard-\($0.shard?.index ?? 0).json", $0) }
    }

    @Test func theSplitDependsOnTheKeyAlone() {
        // SHA-256 of "a" starts with ca978112ca1bbdca: 0xca978112ca1bbdca % 4 == 2
        #expect(ShardAssignment.share(of: "a", count: 4) == 2)
        #expect(ShardAssignment.share(of: "a", count: 1) == 0)
        let shares = Self.keys.map { ShardAssignment.share(of: $0, count: 4) }
        #expect(Set(shares) == [0, 1, 2, 3])
        // The digest does not depend on the order of the keys
        #expect(ShardAssignment.digest(Self.keys) == ShardAssignment.digest(Self.keys.reversed()))
        #expect(ShardAssignment.parse("2/4")! == (2, 4))
        for bad in ["0/4", "5/4", "4", "a/b", "1/0", "1/4/2", ""] { #expect(ShardAssignment.parse(bad) == nil, "\(bad)") }
    }

    /// Merged shards hold what one run holds: the same keys, counts and score.
    @Test func mergedShardsMatchOneRun() throws {
        let survived: Set<String> = [Self.keys[3], Self.keys[17], Self.keys[30]]
        let merged = try ShardMerge.merge(Self.named((1...4).map { Self.shard($0, of: 4, survived: survived) }))
        #expect(Set(merged.results.map(\.mutant.key)) == Set(Self.keys))
        #expect(merged.counts["Survived"] == 3)
        #expect(merged.counts["Killed"] == 37)
        #expect(merged.score == 37.0 / 40.0)
        #expect(merged.mergedShards == 4)
        #expect(merged.shard == nil)
        // Numeric ids repeat across shards; the merged report numbers its mutants again
        #expect(Set(merged.results.map(\.mutant.id)).count == 40)
        // One shard: the same as the run
        #expect(try ShardMerge.merge(Self.named([Self.shard(1, of: 1)])).results.count == 40)
        // A shard stopped in its last check, or resumed after one, keeps the merge from counting as a whole run (#474)
        var checked = (1...2).map { Self.shard($0, of: 2) }
        #expect(try ShardMerge.merge(Self.named(checked)).checksNotRepeated == nil)
        checked[1].stoppedCheck = "finalBaseline"
        checked[1].checksNotRepeated = ["worker 2"]
        let unfinished = try ShardMerge.merge(Self.named(checked))
        #expect(unfinished.stoppedCheck == "finalBaseline" && unfinished.checksNotRepeated == ["worker 2 (shard 2/2)"])
        // The marker of @inlinable bodies stays only when every shard has it
        var shards = (1...2).map { Self.shard($0, of: 2) }
        shards[0].inlinableBodies = true
        #expect(try ShardMerge.merge(Self.named(shards)).inlinableBodies == nil)
        shards[1].inlinableBodies = true
        #expect(try ShardMerge.merge(Self.named(shards)).inlinableBodies == true)
    }

    /// A shard that read options changed in the working tree marks the merged report so; shards that did not leave
    /// it unmarked.
    @Test func optionsChangedInOneShardMarkTheMerge() throws {
        var shards = (1...2).map { Self.shard($0, of: 2) }
        #expect(shards.allSatisfy { $0.commit != nil && $0.commit?.configChanged == nil })
        #expect(try ShardMerge.merge(Self.named(shards)).commit?.configChanged == nil)
        shards[1].commit?.configChanged = true
        #expect(try ShardMerge.merge(Self.named(shards)).commit?.configChanged == true)
    }

    /// A split into more shards than mutants leaves shards empty; they still count.
    @Test func emptyShardsAreFine() throws {
        let three = Array(Self.keys.prefix(3))
        let reports = (1...8).map { Self.shard($0, of: 8, keys: three) }
        #expect(reports.contains { $0.results.isEmpty })
        #expect(try ShardMerge.merge(Self.named(reports)).results.count == 3)
        // Without the empty ones, shards are missing
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(reports.filter { !$0.results.isEmpty })) }
    }

    @Test func missingOrRepeatedShardsAreRefused() {
        let all = (1...4).map { Self.shard($0, of: 4) }
        #expect(throws: ShardMerge.MergeError.missingShards([3], total: 1)) { try ShardMerge.merge(Self.named([all[0], all[1], all[3]])) }
        #expect(throws: ShardMerge.MergeError.duplicateShard(2)) { try ShardMerge.merge(Self.named([all[0], all[1], all[1], all[2], all[3]])) }
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named([all[0], Self.shard(2, of: 3)])) }
        var noShard = all[0]
        noShard.shard = nil
        #expect(throws: ShardMerge.MergeError.notAShard("shard-0.json")) { try ShardMerge.merge(Self.named([noShard])) }
        #expect(throws: ShardMerge.MergeError.noReports) { try ShardMerge.merge([]) }
    }

    /// The fields of a JSON report are checked before they size anything: a count, an index or a number of
    /// candidates that no `run --shard` writes is an error of its own, and a huge count does not make a list as long.
    @Test func malformedDimensionsAreRefused() throws {
        func refusal(_ change: (inout RunReport) -> Void) -> ShardMerge.MergeError? {
            var report = Self.shard(1, of: 1)
            change(&report)
            return Self.refusal([report])
        }
        for (count, index) in [(0, 1), (-3, 1), (4, 0), (4, 5), (4, -1), (Int.min, 1)] {
            let error = refusal { $0.shard?.count = count; $0.shard?.index = index }
            guard case .invalidShard? = error else { Issue.record("\(index)/\(count): \(String(describing: error))"); continue }
        }
        guard case .invalidShard? = refusal({ $0.shard?.candidates = -1 }) else { Issue.record("negative candidates"); return }
        // Each check says what is wrong with the field it checks (a count of 0 fails the index's check too, with another message)
        guard case let .invalidShard(_, message)? = refusal({ $0.shard?.count = 0 }) else { Issue.record("count 0"); return }
        #expect(message.contains("its shard count is 0"), "\(message)")
        // A split of no mutants is a split: its only shard merges
        let empty = try ShardMerge.merge(Self.named([Self.shard(1, of: 1, keys: [])]))
        #expect(empty.results.isEmpty)
        guard case .invalidShard? = refusal({ $0.retry = RetryUnresolved.Summary(report: "r.json", gaps: 0, counts: [:], duplicateKeys: 0, acceptedThen: 0,
                                                                                    notExaminedThen: [], entries: []) }) else {
            Issue.record("a shard of --retry-unresolved"); return
        }
        // Counts that add up to more than Int.max: an error, not a trap
        var huge2 = (1...2).map { Self.shard($0, of: 2) }
        for i in huge2.indices {
            huge2[i].testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: Int.max, fallback: false, onlyTesting: [], matches: [])
        }
        #expect(Self.refusal(huge2) == .countOverflow("narrowed mutants"))
        huge2 = (1...2).map { Self.shard($0, of: 2) }
        for i in huge2.indices {
            huge2[i].baseline = RunReport.Baseline(durationSeconds: 1, testCount: 5, reachedCount: Int.max, timeoutSeconds: 10)
        }
        #expect(Self.refusal(huge2) == .countOverflow("switches reached in the baselines"))
        huge2 = (1...2).map { Self.shard($0, of: 2) }
        for i in huge2.indices { huge2[i].durations.executedMutants = Int.max }
        #expect(Self.refusal(huge2) == .countOverflow("executed mutants"))
        // The missing ones of a split into Int.max shards: counted, and at most `shownMissing` of them named
        let huge = refusal { $0.shard?.count = Int.max }
        #expect(huge == .missingShards(Array(2...(ShardMerge.shownMissing + 1)), total: Int.max - 1))
        #expect(huge?.description.hasPrefix("\(Int.max - 1) shards are missing (the first: 2, 3, ") == true)
        // Extra shards beyond the count, given in any order
        let all = (1...3).map { Self.shard($0, of: 3) }
        guard case .invalidShard? = Self.refusal([all[2], Self.shard(4, of: 3), all[0], all[1]]) else { Issue.record("shard 4 of 3"); return }
    }

    static func refusal(_ reports: [RunReport]) -> ShardMerge.MergeError? {
        do {
            _ = try ShardMerge.merge(named(reports))
            return nil
        } catch {
            return error as? ShardMerge.MergeError
        }
    }

    /// A split of four keys into four shards (one of them empty), run as a real run would write them: each shard
    /// with mutants has a baseline, a test selection and the acceptance of its own share; the empty one has none.
    static func evidenceShards() -> [RunReport] {
        let few = Array(keys.prefix(4))
        let count = 4
        let killedAccepted = Set(few.filter { ShardAssignment.share(of: $0, count: count) != ShardAssignment.share(of: few[0], count: count) }.prefix(1) + [few[0]])
        return (1...count).map { index in
            var report = shard(index, of: count, keys: few)
            report.skippedFiles = ["App/Broken.swift": "it does not parse"]
            report.warnings = [RunWarning(kind: "skippedFile", message: "App/Broken.swift was not mutated", file: "App/Broken.swift")]
            report.ignored = [ConfigJournalAndReportTests.ignored(.disabledByComment)]
            guard !report.results.isEmpty else { return report }
            report.baseline = RunReport.Baseline(durationSeconds: Double(10 + index), testCount: 120, passedTests: 118, skippedTests: 2,
                                                 reachedCount: report.results.count, timeoutSeconds: Double(30 + index))
            report.testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: report.results.count, unnarrowedMutants: 0, allSuitesMutants: 0,
                                                           recheckSurvivors: true, survivedNarrowedOnly: 0, detectedNarrowedOnly: 1, detectedNarrowedOnlyShared: 0,
                                                           fallback: false, onlyTesting: [], matches: [])
            let killed = report.results.map(\.mutant.key).filter { killedAccepted.contains($0) }
            report.acceptance = RunReport.Acceptance(killed: killed, stale: ["App/Gone.swift::f()::boundary::1"])
            report.warnings += killed.map { RunWarning(kind: "acceptedButKilled", message: "accepted mutant is detected now", key: $0) }
            return report
        }
    }

    static func permutations<T>(_ items: [T]) -> [[T]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { i -> [[T]] in
            var rest = items
            let item = rest.remove(at: i)
            return permutations(rest).map { [item] + $0 }
        }
    }

    static func encoded(_ report: RunReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(JSONReport(report: report)), as: UTF8.self)
    }

    /// The merged report is the same whatever order the reports are given in, an empty shard first included: the
    /// accepted mutants found Killed on different shards are all there, the baseline is one run's tests, and the
    /// counts of the test selection are added up.
    @Test func theMergeDoesNotDependOnTheOrderOfTheReports() throws {
        let shards = Self.evidenceShards()
        let withMutants = shards.filter { !$0.results.isEmpty }
        let killedAccepted = Set(withMutants.flatMap { $0.acceptance?.killed ?? [] })
        #expect(Set(withMutants.compactMap { $0.acceptance?.killed.first }).count >= 2, "accepted Killed keys on at least two shards")
        let canonical = try ShardMerge.merge(Self.named(shards))
        let expected = try Self.encoded(canonical)
        let orders = Self.permutations(shards)
        #expect(orders.count == 24)
        #expect(orders.contains { $0[0].results.isEmpty })
        for order in orders {
            let merged = try ShardMerge.merge(Self.named(order))
            #expect(try Self.encoded(merged) == expected, "order \(order.map { $0.shard?.index ?? 0 })")
        }
        #expect(canonical.acceptance?.killed == killedAccepted.sorted())
        #expect(canonical.acceptance?.stale == ["App/Gone.swift::f()::boundary::1"])
        #expect(canonical.warnings.filter { $0.kind == "acceptedButKilled" }.count == killedAccepted.count)
        #expect(canonical.baseline?.testCount == 120)
        #expect(canonical.baseline?.passedTests == 118)
        #expect(canonical.baseline?.reachedCount == 4)
        #expect(canonical.baseline?.durationSeconds == withMutants.compactMap { $0.baseline?.durationSeconds }.max())
        #expect(canonical.testSelection?.mode == "reach")
        #expect(canonical.testSelection?.narrowedMutants == 4)
        #expect(canonical.testSelection?.detectedNarrowedOnly == withMutants.count)
        #expect(canonical.skippedFiles == ["App/Broken.swift": "it does not parse"])
        #expect(canonical.ignored.count == 1)
        #expect(canonical.warnings.filter { $0.kind == "skippedFile" }.count == 1)
        // The skipped file keeps every gate from passing, in every order
        #expect(!canonical.unexamined.isEmpty)
    }

    /// A shard that names a skipped file that another does not still keeps the gate from passing, whichever comes
    /// first; one file with two reasons is refused.
    @Test func aSkippedFileStaysInEveryOrder() throws {
        var shards = (1...2).map { Self.shard($0, of: 2) }
        shards[1].skippedFiles = ["App/Broken.swift": "it does not parse"]
        for order in [shards, shards.reversed()] {
            let merged = try ShardMerge.merge(Self.named(order))
            #expect(merged.skippedFiles == ["App/Broken.swift": "it does not parse"])
            #expect(merged.unexamined.contains { $0.contains("App/Broken.swift") })
        }
        shards[0].skippedFiles = ["App/Broken.swift": "it is not UTF-8"]
        for order in [shards, shards.reversed()] {
            #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(order)) }
        }
    }

    /// Shards that ran their mutants against different tests are not one run; shards whose baselines ran different
    /// numbers of tests (other destinations) merge without a baseline, and a warning says so.
    @Test func testSelectionsMustAgreeAndBaselinesAreNotAddedUp() throws {
        var shards = (1...2).map { Self.shard($0, of: 2) }
        for i in shards.indices {
            shards[i].testSelection = RunReport.TestSelection(mode: "manual", fallback: false, onlyTesting: ["AppTests"], matches: [])
            shards[i].baseline = RunReport.Baseline(durationSeconds: 5, testCount: 50, passedTests: 50, skippedTests: 0, reachedCount: 10, timeoutSeconds: 20)
        }
        let merged = try ShardMerge.merge(Self.named(shards))
        #expect(merged.baseline?.testCount == 50)
        #expect(merged.baseline?.reachedCount == 20)
        #expect(!merged.warnings.contains { $0.kind == "shardBaselinesDiffer" })
        var differentTests = shards
        differentTests[1].baseline?.testCount = 48
        differentTests[1].baseline?.passedTests = 48
        for order in [differentTests, differentTests.reversed()] {
            let m = try ShardMerge.merge(Self.named(order))
            #expect(m.baseline == nil)
            #expect(m.warnings.filter { $0.kind == "shardBaselinesDiffer" }.map(\.message)
                == ["The shards' runs without mutants did not run the same tests (shard 1: 50 tests, 50 passed, 0 skipped; shard 2: 48 tests, 48 passed, 0 skipped), so the merged report has no baseline. The verdicts of each shard rest on that shard's own baseline; destinations that run different tests (another OS version) are a usual cause"])
        }
        var differentSelection = shards
        differentSelection[1].testSelection?.onlyTesting = ["OtherTests"]
        for order in [differentSelection, differentSelection.reversed()] {
            #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(order)) }
        }
        // --select-tests auto chooses the tests for each shard's own files: they are joined, in every order, and a
        // shard that ran all tests makes the merged report say all tests
        var auto = shards
        auto[0].testSelection = RunReport.TestSelection(mode: "auto", fallback: false, onlyTesting: ["AppTests/CartTests"],
                                                        matches: [TestSelector.Match(sourceFile: "App/Cart.swift", testFile: "AppTests/CartTests.swift", typeName: "CartTests")])
        auto[1].testSelection = RunReport.TestSelection(mode: "auto", fallback: false, onlyTesting: ["AppTests/PriceTests"],
                                                        matches: [TestSelector.Match(sourceFile: "App/Price.swift", testFile: "AppTests/PriceTests.swift", typeName: "PriceTests")])
        // The reports say that each mutant was run against the tests of its shard, not that the joined tests (or all
        // tests) ran for it
        let perShard = try ShardMerge.merge(Self.named(auto))
        #expect(perShard.testSelection?.chosenPerShard == true)
        #expect(ReportText.restricted(perShard))
        // compare does not take the joined tests for those of a run that ran every mutant against all of them
        var oneRun = perShard
        oneRun.testSelection?.chosenPerShard = nil
        #expect(DetectionComparison.compare(before: oneRun, after: perShard, sourceDifference: { _ in nil }, selectedTests: []).problems
            .contains { $0.hasPrefix("the runs selected tests differently") })
        #expect(ReproductionText.selection(perShard.testSelection) == "the tests that --select-tests auto chose in this mutant's shard")
        auto[1].baseline?.testCount = 30
        auto[1].baseline?.passedTests = 30
        for order in [auto, auto.reversed()] {
            let m = try ShardMerge.merge(Self.named(order))
            #expect(m.testSelection?.onlyTesting == ["AppTests/CartTests", "AppTests/PriceTests"])
            #expect(m.testSelection?.matches.count == 2)
            #expect(m.testSelection?.fallback == false)
            // Each shard's baseline ran the tests chosen for it: not one population, and the warning says why
            #expect(m.baseline == nil)
            #expect(m.warnings.filter { $0.kind == "shardBaselinesDiffer" }.map(\.message)
                == ["--select-tests auto chose the tests of each shard for the files of its own mutants, and each shard's run without mutants ran those tests (shard 1: 50 tests, 50 passed, 0 skipped; shard 2: 30 tests, 30 passed, 0 skipped), so the merged report has no baseline. The verdicts of each shard rest on that shard's own baseline"])
        }
        // Equal counts do not make them one population
        auto[1].baseline?.testCount = 50
        auto[1].baseline?.passedTests = 50
        #expect(try ShardMerge.merge(Self.named(auto)).baseline == nil)
        // The same tests chosen in every shard: one baseline
        var sameAuto = auto
        sameAuto[1].testSelection?.onlyTesting = ["AppTests/CartTests"]
        #expect(try ShardMerge.merge(Self.named(sameAuto)).baseline?.testCount == 50)
        auto[1].testSelection?.onlyTesting = []
        auto[1].testSelection?.fallback = true
        for order in [auto, auto.reversed()] {
            let m = try ShardMerge.merge(Self.named(order))
            #expect(m.testSelection?.chosenPerShard == true)
            #expect(m.testSelection?.fallback == true)
            #expect(ReportText.restricted(m))
        }
        // A shard of --select-tests reach that could not use its record of reach ran the whole selection: accepted,
        // its mutants not narrowed
        var reach = (1...3).map { Self.shard($0, of: 3) }
        for i in reach.indices {
            reach[i].testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: 3, unnarrowedMutants: 1, recheckSurvivors: true,
                                                             fallback: false, onlyTesting: [], matches: [])
        }
        reach[1].testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], matches: [])
        reach[1].durations.executedMutants = 7
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(reach)) }
        reach[1].warnings.append(RunWarning(kind: "reachSelectionUnavailable", message: "--select-tests reach: the tests that reach each mutant could not be attributed reliably"))
        for order in Self.permutations(reach) {
            let m = try ShardMerge.merge(Self.named(order))
            #expect(m.testSelection?.mode == "reach")
            #expect(m.testSelection?.narrowedMutants == 6)
            #expect(m.testSelection?.unnarrowedMutants == 2 + 7)
            #expect(m.testSelection?.recheckSurvivors == true)
        }
        // Shards that ran with and without --no-recheck-survivors, a fallen-back shard among them, in every order
        reach[2].testSelection?.recheckSurvivors = false
        for order in Self.permutations(reach) {
            #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(order)) }
        }
        reach[2].testSelection?.recheckSurvivors = true
        reach[1].testSelection?.mode = "impact"
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(reach)) }
        auto[1].testSelection?.skipTesting = ["AppTests/SlowTests"]
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(auto)) }
    }

    /// The messages of `merge` name the shards and what differs between them.
    @Test func refusalsSayWhatDiffers() throws {
        #expect(ShardMerge.MergeError.missingShards([3], total: 1).description == "shard 3 is missing")
        #expect(ShardMerge.MergeError.missingShards([2, 3], total: 2).description == "shards 2, 3 are missing")
        #expect(ShardMerge.MergeError.missingShards([2, 3], total: 5).description == "5 shards are missing (the first: 2, 3)")
        var shards = (1...2).map { Self.shard($0, of: 2) }
        for i in shards.indices {
            shards[i].testSelection = RunReport.TestSelection(mode: "manual", fallback: false, onlyTesting: ["AppTests"], matches: [])
        }
        shards[1].testSelection?.onlyTesting = ["OtherTests"]
        #expect(Self.refusal(shards) == .different("shard-1.json ran its mutants against --select-tests manual, only AppTests, shard-2.json against --select-tests manual, only OtherTests"))
        shards[1].testSelection?.onlyTesting = []
        shards[1].testSelection?.skipTesting = ["AppTests/SlowTests"]
        shards[0].testSelection?.recheckSurvivors = true
        #expect(Self.refusal(shards) == .different("shard-1.json ran its mutants against --select-tests manual, only AppTests, survivors rechecked, shard-2.json against --select-tests manual, except AppTests/SlowTests"))
        // Survivors rechecked in one shard and not in another; a fallen-back shard (no value) in between
        var reach = (1...3).map { Self.shard($0, of: 3) }
        for i in reach.indices {
            reach[i].testSelection = RunReport.TestSelection(mode: "reach", recheckSurvivors: true, fallback: false, onlyTesting: [], matches: [])
        }
        reach[1].testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], matches: [])
        reach[1].warnings.append(RunWarning(kind: "reachSelectionUnavailable", message: "reach could not be used"))
        reach[2].testSelection?.recheckSurvivors = false
        #expect(Self.refusal(reach) == .different("shard-1.json rechecked its survivors against all tests, shard-3.json ran with --no-recheck-survivors"))
        reach[0].testSelection?.recheckSurvivors = false
        reach[2].testSelection?.recheckSurvivors = true
        #expect(Self.refusal(reach) == .different("shard-1.json ran with --no-recheck-survivors, shard-3.json rechecked its survivors against all tests"))
        // A shard that fell back from reach is accepted only beside a shard of reach: without one, its `all` is
        // another selection than `manual`
        var noReach = (1...2).map { Self.shard($0, of: 2) }
        noReach[0].testSelection = RunReport.TestSelection(mode: "manual", fallback: false, onlyTesting: [], matches: [])
        noReach[1].testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], matches: [])
        noReach[1].warnings.append(RunWarning(kind: "reachSelectionUnavailable", message: "reach could not be used"))
        #expect(Self.refusal(noReach) == .different("shard-1.json ran its mutants against --select-tests manual, shard-2.json against --select-tests all"))
    }

    /// The fields that the shards each hold a part of, or that hold in the merged report only when every shard agrees.
    @Test func mergedFieldsComeFromEveryShard() throws {
        var shards = (1...2).map { Self.shard($0, of: 2) }
        for i in shards.indices {
            shards[i].testSelection = RunReport.TestSelection(mode: "reach", recheckSurvivors: true, fallback: false, onlyTesting: [], matches: [])
            shards[i].baseline = RunReport.Baseline(durationSeconds: 5, testCount: 50, passedTests: 48, skippedTests: 2, reachedCount: 10, timeoutSeconds: 20)
        }
        let plain = try ShardMerge.merge(Self.named(shards))
        // Nothing ran against the whole selection: no count of mutants that were not narrowed is made up
        #expect(plain.testSelection?.unnarrowedMutants == nil)
        #expect(plain.testSelection?.unmatchedFiles == nil)
        #expect(plain.testSelection?.reachUnavailable == nil)
        #expect(plain.reuse == nil)
        #expect(plain.reproduction == nil)
        #expect(plain.baseline?.testCount == 50)
        // A baseline that differs in any one of its counts is not that of the other shard
        for change in [{ (b: inout RunReport.Baseline) in b.testCount = 49 }, { $0.passedTests = 47 }, { $0.skippedTests = 3 }] {
            var other = shards
            change(&other[1].baseline!)
            #expect(try ShardMerge.merge(Self.named(other)).baseline == nil)
        }
        var rich = shards
        let command = RunReport.Reproduction(mutantArguments: [], projectArguments: ["--scheme", "App"], directory: "")
        for i in rich.indices {
            rich[i].reproduction = command
            rich[i].reuse = RunReport.ReuseSummary(reusedCount: 3 + i, refusal: nil, storedCount: 10)
            rich[i].testSelection?.unmatchedFiles = ["App/F\(i).swift"]
        }
        rich[1].testSelection?.reachUnavailable = true
        let merged = try ShardMerge.merge(Self.named(rich))
        #expect(merged.reproduction == command)
        #expect(merged.reuse?.reusedCount == 7)
        #expect(merged.reuse?.storedCount == 20)
        #expect(merged.testSelection?.unmatchedFiles == ["App/F0.swift", "App/F1.swift"])
        #expect(merged.testSelection?.reachUnavailable == true)
        rich[1].reproduction = RunReport.Reproduction(mutantArguments: [], projectArguments: ["--scheme", "Other"], directory: "")
        #expect(try ShardMerge.merge(Self.named(rich)).reproduction == nil)
    }

    /// How the reports name the tests of a selection, the tests chosen per shard included.
    @Test func theTestsOfASelectionAreNamed() throws {
        var selection = RunReport.TestSelection(mode: "manual", fallback: false, onlyTesting: ["AppTests"], matches: [])
        #expect(selection.testsDescription == "AppTests")
        selection.skipTesting = ["AppTests/SlowTests"]
        #expect(selection.testsDescription == "AppTests except AppTests/SlowTests")
        selection.onlyTesting = []
        #expect(selection.testsDescription == "all tests except AppTests/SlowTests")
        selection.skipTesting = nil
        #expect(selection.testsDescription == "all tests")
        selection.chosenPerShard = true
        #expect(selection.testsDescription == "the tests that --select-tests auto chose in each mutant's shard")
        #expect(DetectionComparison.describe(selection) == "manual, chosen per shard")

        var report = Self.shard(1, of: 1, survived: [Self.keys[0]])
        report.testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], matches: [])
        #expect(!ReportText.restricted(report))
        #expect(AgentReport(report: report).fixes["notDetected"]?.hasPrefix("tests run this code, but none fails") == true)
        report.testSelection?.onlyTesting = ["AppTests"]
        #expect(ReportText.restricted(report))
        #expect(AgentReport(report: report).fixes["notDetected"]?.hasPrefix("Among the selected tests (AppTests), tests run this code") == true)
        report.testSelection?.onlyTesting = []
        report.testSelection?.chosenPerShard = true
        #expect(ReportText.restricted(report))

        // compare: tests chosen per shard on either side are not the tests of one run, and the modes must agree
        var perShard = Self.shard(1, of: 1)
        perShard.testSelection = RunReport.TestSelection(mode: "auto", fallback: false, onlyTesting: ["AppTests/CartTests"], matches: [])
        perShard.testSelection?.chosenPerShard = true
        var oneRun = perShard
        oneRun.testSelection?.chosenPerShard = nil
        let problems = DetectionComparison.compare(before: perShard, after: oneRun, sourceDifference: { _ in nil }, selectedTests: []).problems
        #expect(problems.contains { $0.hasPrefix("the runs selected tests differently (before: auto, chosen per shard, only AppTests/CartTests; after: auto, only AppTests/CartTests)") })
        var otherMode = oneRun
        otherMode.testSelection?.mode = "manual"
        #expect(DetectionComparison.compare(before: oneRun, after: otherMode, sourceDifference: { _ in nil }, selectedTests: []).problems
            .contains { $0.hasPrefix("the runs selected tests differently") })
        #expect(!DetectionComparison.compare(before: oneRun, after: oneRun, sourceDifference: { _ in nil }, selectedTests: []).problems
            .contains { $0.hasPrefix("the runs selected tests differently") })
    }

    /// Reports of other sources, a key in the wrong shard, or a shard that lost mutants cannot make a complete report.
    @Test func reportsOfOtherSourcesAreRefused() {
        var all = (1...4).map { Self.shard($0, of: 4) }
        // Another selection: other candidates
        let other = (1...4).map { Self.shard($0, of: 4, keys: Self.keys + ["App/New.swift::f()::boundary::1"]) }
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named([all[0], all[1], all[2], other[3]])) }
        // A shard that lost a mutant
        var lost = all
        lost[0].results.removeLast()
        #expect(throws: ShardMerge.MergeError.incomplete(found: 39, expected: 40)) { try ShardMerge.merge(Self.named(lost)) }
        // A key that belongs to another shard
        let stray = all[1].results[0]
        all[0].results.append(stray)
        #expect(throws: ShardMerge.MergeError.wrongShare(key: stray.mutant.key, report: "shard-1.json")) { try ShardMerge.merge(Self.named(all)) }
        // Another commit
        var commit = (1...4).map { Self.shard($0, of: 4) }
        commit[2].commit = RunReport.Commit(sha: "fedcba", dirty: false)
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(commit)) }
    }

    /// Mutants that a shard did not run stay pending: the merged report is interrupted and does not pass as complete,
    /// whether the shard was interrupted or reached its time limit, and whichever shard the other one is.
    @Test func pendingMutantsStayPending() throws {
        let pending = Self.keys.filter { ShardAssignment.share(of: $0, count: 2) == 1 }.prefix(2)
        let merged = try ShardMerge.merge(Self.named([Self.shard(1, of: 2), Self.shard(2, of: 2, pending: Set(pending))]))
        #expect(merged.interrupted)
        #expect(merged.pendingKeys == pending.sorted())
        #expect(merged.results.count == 38)
        let other = Self.keys.filter { ShardAssignment.share(of: $0, count: 2) == 0 }.prefix(1)
        for (first, second) in [(End.signal, End.timeLimit), (.timeLimit, .signal), (.timeLimit, .timeLimit), (.signal, .signal)] {
            let merged = try ShardMerge.merge(Self.named([Self.shard(1, of: 2, pending: Set(other), end: first),
                                                          Self.shard(2, of: 2, pending: Set(pending), end: second)]))
            #expect(merged.pendingKeys == (other + pending).sorted(), "\(first), \(second)")
            #expect(merged.results.count == 37, "\(first), \(second)")
        }
    }

    typealias End = ShardMerge.End

    /// The report of a shard that ended as `end`: a signal sets `interrupted` alone, a time limit both flags.
    static func shard(_ index: Int, of count: Int, keys: [String] = keys, pending: Set<String> = [], end: End) -> RunReport {
        var report = shard(index, of: count, keys: keys, pending: pending)
        report.interrupted = end != .completed
        report.timeLimitReached = end == .timeLimit ? true : nil
        if end == .timeLimit { report.warnings.append(RunWarning(kind: "timeLimit", message: "The time limit (--time-limit 1h) was reached")) }
        if end == .signal { report.warnings.append(RunWarning(kind: "interrupted", message: "The run was interrupted")) }
        return report
    }

    /// The merged run ends as the shard that ended first in the order signal, time limit, finished (#475): a user's
    /// interrupt on one shard is not lost when another shard reached its time limit, in any order of the reports, and
    /// the text, the agent report and the exit decision say the same. A shard that stopped for another cause than the
    /// merged run's keeps a warning that names it. An empty shard, finished or stopped with nothing left to run, counts
    /// like any other.
    @Test func theMergedRunEndsAsItsShardsByPrecedence() throws {
        // Three shards, the third without mutants
        let keys = Self.keys.filter { ShardAssignment.share(of: $0, count: 3) != 2 }
        let first = keys.filter { ShardAssignment.share(of: $0, count: 3) == 0 }.prefix(1)
        let second = keys.filter { ShardAssignment.share(of: $0, count: 3) == 1 }.prefix(1)
        let cases: [(ends: [End], merged: End, warned: [Int])] = [
            ([.completed, .completed, .completed], .completed, []),
            ([.completed, .timeLimit, .completed], .timeLimit, []),
            ([.signal, .completed, .completed], .signal, []),
            ([.signal, .timeLimit, .completed], .signal, [2]),
            ([.timeLimit, .timeLimit, .completed], .timeLimit, []),
            // The empty shard was stopped in its final run without mutants: nothing pending, and still a stop
            ([.completed, .completed, .signal], .signal, []),
            ([.timeLimit, .completed, .signal], .signal, [1]),
            ([.completed, .completed, .timeLimit], .timeLimit, []),
        ]
        for (ends, expected, warned) in cases {
            let reports = ends.enumerated().map { i, end in
                Self.shard(i + 1, of: 3, keys: keys, pending: end == .completed || i == 2 ? [] : Set(i == 0 ? first : second), end: end)
            }
            #expect(reports[2].results.isEmpty)
            var encodings: Set<String> = []
            for order in Self.permutations(reports) {
                let merged = try ShardMerge.merge(Self.named(order))
                encodings.insert(try Self.encoded(merged))
                #expect(merged.interrupted == (expected != .completed), "\(ends)")
                #expect(merged.timeLimitReached == (expected == .timeLimit ? true : nil), "\(ends)")
                #expect(merged.endsAsInterrupted == (expected == .signal), "\(ends)")
                #expect(Set(merged.pendingKeys) == Set(reports.flatMap(\.pendingKeys)), "\(ends)")
                #expect(merged.results.count == keys.count - merged.pendingKeys.count, "\(ends)")
                let stopped = merged.warnings.filter { $0.kind == "shardStopped" }
                #expect(stopped.map(\.message).map { $0.components(separatedBy: " ")[1] } == warned.map(String.init), "\(ends): \(stopped)")
                // The cause is named by the first shard (by index) that ended as the merged run did
                let cause = (ends.firstIndex(of: expected) ?? 0) + 1
                for warning in stopped {
                    #expect(warning.message.hasSuffix("reached its time limit (--time-limit) with 1 mutant not run; the merged run counts as interrupted because shard \(cause) was interrupted"), "\(warning.message)")
                }
                // The text, the agent report and the time limit's line of the gate say the same cause
                let header = TextReport.render(merged).split(separator: "\n").first.map(String.init) ?? ""
                let agent = AgentReport(report: merged)
                switch expected {
                case .completed:
                    #expect(!header.contains("—"), "\(ends): \(header)")
                    #expect(agent.incompleteReasons?.contains("interrupted") != true && agent.incompleteReasons?.contains("timeLimit") != true, "\(ends)")
                case .timeLimit:
                    #expect(header.contains("TIME LIMIT REACHED"), "\(ends): \(header)")
                    #expect(agent.incompleteReasons?.contains("timeLimit") == true, "\(ends)")
                    #expect(merged.unexamined.contains { $0.contains("before the time limit") } == !merged.pendingKeys.isEmpty, "\(ends)")
                case .signal:
                    #expect(header.contains("INTERRUPTED"), "\(ends): \(header)")
                    #expect(agent.incompleteReasons?.contains("interrupted") == true && agent.incompleteReasons?.contains("timeLimit") != true, "\(ends)")
                }
            }
            #expect(encodings.count == 1, "\(ends): the merged report depends on the order of the reports")
        }
    }

    /// A shard report whose flags no run writes is refused, with the report's name: a shard takes no gate, a time limit
    /// is a way of being cut short, and a shard that was not cut short ran every mutant of its share. A report of an
    /// earlier version, without the optional flags, is read as before.
    @Test func contradictoryStopsAreRefused() throws {
        let pending = Self.keys.filter { ShardAssignment.share(of: $0, count: 2) == 1 }.prefix(1)
        var gate = Self.shard(2, of: 2, pending: Set(pending))
        gate.gateDecidedEarly = true
        gate.gateDecision = "fails: a mutant survived"
        var decisionOnly = Self.shard(2, of: 2)
        decisionOnly.gateDecision = "passes"
        var decidedOnly = Self.shard(2, of: 2, pending: Set(pending))
        decidedOnly.gateDecidedEarly = true
        var limitOnly = Self.shard(2, of: 2)
        limitOnly.timeLimitReached = true
        var pendingButComplete = Self.shard(2, of: 2, pending: Set(pending))
        pendingButComplete.interrupted = false
        for (report, detail) in [(gate, "--stop-when-gate-decided"), (decisionOnly, "--stop-when-gate-decided"), (decidedOnly, "--stop-when-gate-decided"),
                                 (limitOnly, "the time limit was reached and that the run was not cut short"),
                                 (pendingButComplete, "lists 1 mutant as not run and says that the run was not cut short")] {
            for order in Self.permutations([Self.shard(1, of: 2), report]) {
                do {
                    _ = try ShardMerge.merge(Self.named(order))
                    Issue.record("merged: \(detail)")
                } catch let ShardMerge.MergeError.invalidShard(name, message) {
                    #expect(name == "shard-2.json")
                    #expect(message.contains(detail), "\(message)")
                }
            }
        }
        // Checked before the rest of the merge: the report is named even when a shard is also missing
        do {
            _ = try ShardMerge.merge(Self.named([limitOnly]))
            Issue.record("merged without shard 1")
        } catch let ShardMerge.MergeError.invalidShard(name, message) {
            #expect(name == "shard-2.json")
            #expect(message.contains("the time limit was reached"), "\(message)")
        }
        // An earlier version wrote no timeLimitReached: a stop with pending keys is an interrupt
        var older = Self.shard(2, of: 2, pending: Set(pending))
        older.timeLimitReached = nil
        let merged = try ShardMerge.merge(Self.named([Self.shard(1, of: 2), older]))
        #expect(merged.endsAsInterrupted)
    }

    /// The JSON report keeps the shard, and `merge` reads it back.
    @Test func theShardRoundTripsThroughTheJSONReport() throws {
        let report = Self.shard(2, of: 4)
        let data = try JSONEncoder().encode(JSONReport(report: report))
        let decoded = try JSONDecoder().decode(RunReport.self, from: data)
        #expect(decoded.shard == report.shard)
        #expect(TextReport.render(report).contains("shard 2 of 4: \(report.results.count) of 40 mutants"))
    }
}
