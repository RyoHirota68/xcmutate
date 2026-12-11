import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `test-scope` and `compare`: pull requests that change only tests.
@Suite("テストだけを変える変更（test-scope・compare）")
struct TestOnlyChangeTests {
    @Test func theTypesThatHoldTestsAreTheSuites() {
        let source = """
        import XCTest
        import Testing
        final class CartTests: XCTestCase { func testTotal() {} }
        extension CartTests { func testMore() {} }
        @Suite("Price") struct PriceSpec {}
        struct Shipping { @Test(arguments: [49, 50, 51]) func boundary(total: Int) {} }
        struct Fixture: Codable { var total = 0 }
        @Test func free() {}
        """
        let declarations = TestDeclarations.scan(source: source)
        #expect(declarations.testTypes == ["CartTests", "PriceSpec", "Shipping"])
        #expect(declarations.topLevelTests == ["free"])
    }

    @Test func aChangedTestFileNamesItsTestsAndTarget() {
        let swiftPM = TestScope.testFile(path: "Shop/Tests/ShopTests/ShippingTests.swift", source: "import Testing\n@Test func atFifty() {}\nstruct S { @Test func t() {} }", target: nil)
        #expect(swiftPM.target == "ShopTests")
        #expect(TestScope.identifiers(of: swiftPM) == ["ShopTests/S", "ShopTests/atFifty()"])
        let xcode = TestScope.testFile(path: "AppTests/Cart/CartTests.swift", source: "import XCTest\nfinal class CartTests: XCTestCase { func testA() {} }", target: nil)
        #expect(xcode.target == "AppTests")
        let helper = TestScope.testFile(path: "AppTests/Helpers.swift", source: "func make() -> Int { 1 }", target: nil)
        #expect(helper.helper && TestScope.identifiers(of: helper) == ["AppTests"])
        let removed = TestScope.testFile(path: "AppTests/OldTests.swift", source: nil, target: nil)
        #expect(removed.removed && TestScope.identifiers(of: removed).isEmpty)
        #expect(TestScope.testFile(path: "Specs/CartSpec.swift", source: "final class CartSpec: XCTestCase { func testA() {} }", target: nil).target == nil)
        #expect(TestScope.testFile(path: "Specs/CartSpec.swift", source: "", target: "AppSpecs").target == "AppSpecs")
    }

    static let map = ImpactMap(tool: "0", commit: "abc", dirty: false,
                               suites: ["AppTests/CartTests", "AppTests/PriceTests"],
                               files: ["App/Cart.swift": ["AppTests/CartTests"], "App/Price.swift": ["AppTests/CartTests", "AppTests/PriceTests"],
                                       "App/Launch.swift": [ImpactMap.everything], "App/Empty.swift": []])
    static let all = ["App/Cart.swift", "App/Price.swift", "App/Launch.swift", "App/Empty.swift", "App/New.swift"]

    static func file(_ path: String, _ source: String?) -> TestScope.TestFile { TestScope.testFile(path: path, source: source, target: nil) }

    @Test func theMapNamesTheFilesThatTheSelectedSuitesReached() {
        let plan = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                  changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
        #expect(plan.basis == .map)
        #expect(plan.tests == ["AppTests/PriceTests"])
        // Price.swift from the map; Launch.swift, which no suite can be named for, and New.swift, which the map does not know, always
        #expect(plan.files == ["App/Launch.swift", "App/New.swift", "App/Price.swift"])
        #expect(plan.addedFiles["App/New.swift"]?.contains("not in the map") == true)
        #expect(plan.omissions.contains { $0.contains("2 of 5 production files are left out") })
    }

    @Test func whatTheMapCannotAnswerFallsBackToEveryFile() {
        let cases: [(TestScope.TestFile, String)] = [
            (Self.file("AppTests/Helpers.swift", "func make() -> Int { 1 }"), "declares no tests"),
            (Self.file("AppTests/NewTests.swift", "final class NewTests: XCTestCase { func testA() {} }"), "not in the map"),
            (Self.file("AppTests/Free.swift", "import Testing\n@Test func free() {}"), "outside a type"),
            (Self.file("Specs/CartSpec.swift", "final class CartSpec: XCTestCase { func testA() {} }"), "test target cannot be told"),
        ]
        for (file, reason) in cases {
            let plan = TestScope.plan(changedTests: [file], changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
            #expect(plan.basis == .fallback && plan.files == Self.all.sorted(), "\(file.path)")
            #expect(plan.fallbackReasons.contains { $0.contains(reason) }, "\(plan.fallbackReasons)")
        }
        let noMap = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                   changedProduction: [], explicitTests: [], map: nil, mapProblem: "no impact map", changedSinceMap: [], allFiles: Self.all)
        #expect(noMap.basis == .fallback && noMap.fallbackReasons == ["no impact map"])
        // No changed test: run would use all tests, so the map's suites do not bound the files
        let noTests = TestScope.plan(changedTests: [], changedProduction: [], explicitTests: [], map: Self.map, mapProblem: nil, changedSinceMap: [], allFiles: Self.all)
        #expect(noTests.basis == .fallback && noTests.fallbackReasons.contains { $0.contains("no test was found") })
    }

    @Test func explicitTestsAreComparedWithTheChangedFiles() {
        let plan = TestScope.plan(changedTests: [Self.file("AppTests/PriceTests.swift", "final class PriceTests: XCTestCase { func testA() {} }")],
                                  changedProduction: ["App/Cart.swift"], explicitTests: ["AppTests/CartTests/testA()"], map: Self.map, mapProblem: nil,
                                  changedSinceMap: ["App/Empty.swift"], allFiles: Self.all)
        #expect(plan.tests == ["AppTests/CartTests/testA()"])
        #expect(plan.notGiven == ["AppTests/PriceTests"])
        #expect(plan.notChanged == ["AppTests/CartTests/testA()"])
        // CartTests reached Cart.swift and Price.swift; Empty.swift changed since the map
        #expect(plan.files == ["App/Cart.swift", "App/Empty.swift", "App/Launch.swift", "App/New.swift", "App/Price.swift"])
        #expect(plan.addedFiles["App/Empty.swift"]?.contains("changed since the map") == true)
    }

    static func report(_ entries: [(String, MutantStatus, [String])], commit: String, dirty: Bool = false, only: [String] = []) -> RunReport {
        var report = ConfigJournalAndReportTests.report(entries.map { ($0.1, "App/Cart.swift") })
        for (index, entry) in entries.enumerated() {
            report.results[index].mutant.key = entry.0
            report.results[index].killedBy = entry.2
        }
        report.commit = RunReport.Commit(sha: commit, dirty: dirty)
        report.testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: only, matches: [])
        return report
    }

    @Test func addedDetectionNeedsTheSameSourcesAndTheSameTests() {
        let before = Self.report([("k1", .survived, []), ("k2", .killed, ["CartTests/testA()"]), ("k3", .notReached, []), ("k4", .compileError, []),
                                  ("k5", .survived, []), ("k6", .killed, ["CartTests/testA()"])], commit: "a")
        let after = Self.report([("k1", .killed, ["CartTests/testNew()"]), ("k2", .killed, ["CartTests/testA()"]), ("k3", .timeout, []), ("k4", .compileError, []),
                                 ("k6", .survived, []), ("k7", .survived, [])], commit: "b")
        let same = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in nil }, selectedTests: ["AppTests/CartTests/testNew()"])
        let outcomes = Dictionary(uniqueKeysWithValues: same.entries.map { ($0.key, $0.outcome) })
        #expect(outcomes == ["k1": .added, "k2": .kept, "k3": .added, "k4": .skipped, "k5": .unmatched, "k6": .lost, "k7": .unmatched])
        // xcodebuild names the failing test without its target; a timeout names none
        let by = Dictionary(uniqueKeysWithValues: same.entries.map { ($0.key, $0.bySelectedTest) })
        #expect(by["k1"] == true && by["k2"] == false && by["k3"] == false && by["k6"] == .some(nil))
        #expect(same.detectedBySelectedTests == 1 && same.detectedOtherwise == 2)

        let differs = DetectionComparison.compare(before: before, after: after, sourceDifference: { _ in "differs" }, selectedTests: [])
        #expect(differs.counts["added"] == 0 && differs.counts["unavailable"] == 4 && differs.counts["skipped"] == 1)

        var narrowed = after
        narrowed.testSelection?.onlyTesting = ["AppTests/CartTests"]
        let selection = DetectionComparison.compare(before: before, after: narrowed, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(selection.counts["added"] == 0 && selection.counts["unavailable"] == 4 && selection.problems.count == 1)

        var resumed = after
        resumed.pendingKeys = ["k1"]
        resumed.results.removeFirst()
        let pending = DetectionComparison.compare(before: before, after: resumed, sourceDifference: { _ in nil }, selectedTests: [])
        #expect(pending.entries.first { $0.key == "k1" }?.outcome == .skipped)
    }

    @Test func aWholeTargetCannotBeMatchedWithAFailureNamedWithoutItsTarget() {
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/atFifty()"], selectedTests: ["ShopTests/atFifty()"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["atFifty()"], selectedTests: ["ShopTests/atFifty()"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests/PriceTests"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/PriceTests/testA()"], selectedTests: ["ShopTests"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests/CartTests"]) == false)
        #expect(!TestScope.covers("ShopTests/Price", "ShopTests/PriceTests"))
    }
}
