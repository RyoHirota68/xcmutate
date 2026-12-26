import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The test target of a failing test, recorded next to `killedBy` (#519): `killedBy` names a test without its target,
/// and two targets can hold a suite of the same name.
@Suite struct FailingTestTargetTests {
    @Test func aResultBundleNamesTheTargetOfEachFailure() {
        let summary = TestSummary.summary(resultBundle: [
            "result": "Failed", "totalTestCount": 3, "passedTests": 0, "failedTests": 3,
            "testFailures": [
                ["testIdentifierString": "PricingTests/testShipsFree()", "targetName": "AppUnitATests", "failureText": "XCTAssertTrue failed"],
                ["testIdentifierString": "PricingTests/discounted(price:)", "targetName": "", "failureText": "Expectation failed"],
                ["testName": "fee()", "failureText": "failed"],
            ],
        ])
        #expect(summary.failures == [
            .init(test: "PricingTests/testShipsFree()", message: "XCTAssertTrue failed", target: "AppUnitATests"),
            .init(test: "PricingTests/discounted(price:)", message: "Expectation failed"),
            .init(test: "fee()", message: "failed"),
        ])
        #expect(summary.failedTests == 3 && summary.totalTestCount == 3)
    }

    @Test func aSwiftTestingFunctionOutsideASuiteHasItsModuleInItsIdentifierAlready() {
        let suite = SwiftPMResults.Case(classname: "LogicKitTests.DiscountTests", name: "steps()", failure: "f", skipped: false)
        let function = SwiftPMResults.Case(classname: "LogicKitTests", name: "fee()", failure: "f", skipped: false)
        #expect(suite.identifier == "DiscountTests/steps()" && suite.target == "LogicKitTests")
        #expect(function.identifier == "LogicKitTests/fee()" && function.target == nil)
    }

    @Test func aFailingFunctionOutsideASuiteIsMarkedAsNamedWithItsModule() throws {
        let testing = SwiftPMRunnerTests.passingTesting.replacingOccurrences(
            of: "</testsuite>", with: "  <testcase classname=\"LogicKitTests\" name=\"fee()\" time=\"0.1\"><failure message=\"Expectation failed\" /></testcase>\n  </testsuite>")
        let xunit = try SwiftPMRunnerTests.write(SwiftPMRunnerTests.passingXCTest, testing)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: ""))
        let fee = try #require(summary.failures.first { $0.test == "LogicKitTests/fee()" })
        #expect(fee.target == "LogicKitTests" && fee.targetInTest == true)
    }

    @Test func anXCTestClassNamedWithoutItsModuleHasNoTarget() throws {
        // XCTest's console on Linux: `Test Case 'PricingTests.testA'`, read as the class PricingTests without a module
        let failing = SwiftPMResults.Case(classname: "PricingTests", name: "testA", failure: "failed", skipped: false)
        try withTemporaryDirectory { directory in
            let summary = try #require(SwiftPMResults.summary(xctest: [failing], crashedXCTests: [], testing: directory.appendingPathComponent("none.xml"), log: ""))
            #expect(summary.failures.map(\.test) == ["PricingTests/testA()"])
            #expect(summary.failures.map(\.target) == [nil] && summary.failures.map(\.targetInTest) == [nil])
        }
    }

    @Test func aCrashedTestHasTheModuleThatNamesItNotThatOfATestOfTheSameNameElsewhere() throws {
        let line = { (name: String) in "error: Process '/Xcode/usr/bin/xctest -XCTest \(name) /work/All.xctest' exited with unexpected signal code 5" }
        #expect(SwiftPMResults.crashedXCTestModules(inLog: line("BTests.PricingTests/testA")) == ["PricingTests/testA()": "BTests"])
        #expect(SwiftPMResults.crashedXCTestModules(inLog: line("ATests.PricingTests/testA") + "\n" + line("BTests.PricingTests/testA")) == [:])
        // ATests' test of that name passed; BTests' crashed
        let passed = SwiftPMResults.Case(classname: "ATests.PricingTests", name: "testA", failure: nil, skipped: false)
        try withTemporaryDirectory { directory in
            let testing = directory.appendingPathComponent("testing.xml")
            let summary = try #require(SwiftPMResults.summary(xctest: [passed], crashedXCTests: ["PricingTests/testA()"], testing: testing,
                                                              log: line("BTests.PricingTests/testA")))
            #expect(summary.failures.map(\.target) == ["BTests"])
            // A serial run names the test that started and did not end, with its class name
            let serial = try #require(SwiftPMResults.summary(xctest: [passed], crashedXCTests: ["PricingTests/testA()"], testing: testing, log: "",
                                                             crashedTargets: ["PricingTests/testA()": "BTests"]))
            #expect(serial.failures.map(\.target) == ["BTests"])
            let unknown = try #require(SwiftPMResults.summary(xctest: [passed], crashedXCTests: ["PricingTests/testA()"], testing: testing, log: ""))
            #expect(unknown.failures.map(\.target) == [nil])
            // ATests' test of that name failed while BTests' crashed: the crash names no single target
            let failedA = SwiftPMResults.Case(classname: "ATests.PricingTests", name: "testA", failure: "failed", skipped: false)
            let both = try #require(SwiftPMResults.summary(xctest: [failedA], crashedXCTests: ["PricingTests/testA()"], testing: testing,
                                                           log: line("BTests.PricingTests/testA")))
            #expect(both.failures.map(\.target) == [nil])
            // BTests' own failure of the crashed test is no other target
            let failedB = SwiftPMResults.Case(classname: "BTests.PricingTests", name: "testA", failure: "failed", skipped: false)
            let same = try #require(SwiftPMResults.summary(xctest: [failedB], crashedXCTests: ["PricingTests/testA()"], testing: testing,
                                                           log: line("BTests.PricingTests/testA")))
            #expect(same.failures.map(\.target) == ["BTests"])
        }
    }

    /// SwiftPM's line for a process that died by a signal: the test after `-XCTest`, or else the last word that reads
    /// as `Module.Suite/test` (not a path from the root, not a word without a `/` or a `.`); a Swift Testing process and
    /// a line of another kind name no XCTest test.
    @Test func aCrashedXCTestIsReadFromTheLineOfItsProcessOnly() {
        let crash = { (command: String) in "error: Process '\(command)' exited with unexpected signal code 5" }
        // After -XCTest, even when a later word reads as a test too
        #expect(SwiftPMResults.crashedXCTestModules(inLog: crash("xctest -XCTest ATests.Suite/testA .build/debug/All.xctest")) == ["Suite/testA()": "ATests"])
        // -XCTest as the last word: the other words are read
        #expect(SwiftPMResults.crashedXCTestModules(inLog: crash("xctest ATests.Suite/testA -XCTest")) == ["Suite/testA()": "ATests"])
        // Without -XCTest: the last word that reads as a test, past a path from the root and words without a / or a .
        #expect(SwiftPMResults.crashedXCTestModules(inLog: crash("xctest ATests.Suite/testA /work/All.xctest a/b x.y")) == ["Suite/testA()": "ATests"])
        // A line without a signal, a Swift Testing process, and a process without a test name none, and do not stop the
        // lines after them
        let log = ["error: Process 'xctest -XCTest BTests.Suite/testB' exited with code 1",
                   crash("xctest --testing-library swift-testing CTests.Suite/testC"),
                   crash("xctest"),
                   crash("xctest -XCTest ATests.Suite/testA")].joined(separator: "\n")
        #expect(SwiftPMResults.crashedXCTestModules(inLog: log) == ["Suite/testA()": "ATests"])
    }

    @Test func aModuleNameReplacesEveryCharacterOutsideASCIILettersDigitsAndTheUnderscore() {
        #expect(SwiftPMResults.moduleName("Shöp_Tests") == "Sh_p_Tests")
    }

    @Test func aCrashKeepsItsTargetWhenAnotherTestFailedInAnotherModule() throws {
        let line = "error: Process 'xctest -XCTest BTests.PricingTests/testA /work/All.xctest' exited with unexpected signal code 5"
        let other = SwiftPMResults.Case(classname: "ATests.CartTests", name: "testB", failure: "failed", skipped: false)
        try withTemporaryDirectory { directory in
            let summary = try #require(SwiftPMResults.summary(xctest: [other], crashedXCTests: ["PricingTests/testA()"],
                                                              testing: directory.appendingPathComponent("testing.xml"), log: line))
            #expect(summary.failures.first { $0.test == "PricingTests/testA()" }?.target == "BTests")
        }
    }

    @Test func aSwiftTestingCaseWithoutAClassNameIsNoFunctionNamedWithItsModule() throws {
        let testing = SwiftPMRunnerTests.passingTesting.replacingOccurrences(
            of: "</testsuite>", with: "  <testcase classname=\"\" name=\"fee()\" time=\"0.1\"><failure message=\"Expectation failed\" /></testcase>\n  </testsuite>")
        let xunit = try SwiftPMRunnerTests.write(SwiftPMRunnerTests.passingXCTest, testing)
        let summary = try #require(SwiftPMResults.summary(xunit: xunit, log: ""))
        let fee = try #require(summary.failures.first { $0.test.hasSuffix("fee()") })
        #expect(fee.target == nil && fee.targetInTest == nil)
    }

    /// Each selected identifier and each failing test is tried in turn: one that does not settle it leaves the next
    /// one to.
    @Test func everySelectedTestAndEveryFailureIsTriedInTurn() {
        // The first selection does not name the suite
        #expect(DetectionComparison.attribution(killedBy: ["Suite/t()"], selectedTests: ["T/Other", "T/Suite"], ranIn: ["T/Suite"]) == true)
        // The first selection is in a target that did not run the suite
        #expect(DetectionComparison.attribution(killedBy: ["Suite/t()"], selectedTests: ["A/Suite", "T/Suite"], ranIn: ["T/Suite"]) == true)
        // The first selection matches the target that ran only as a module name
        #expect(DetectionComparison.attribution(killedBy: ["Suite/t()"], selectedTests: ["My_Tests/Suite", "My-Tests/Suite"], ranIn: ["My-Tests/Suite"]) == true)
        // The first failure cannot be placed by the tests that ran; the second can
        #expect(DetectionComparison.attribution(killedBy: ["Other/a()", "Suite/t()"], selectedTests: ["T"], ranIn: ["T/Suite"]) == true)
    }

    @Test func aReusedResultTellsNothingOfTheTestsThatRanNow() {
        var result = MutantResult(mutant: ConfigJournalAndReportTests.mutant(0, file: "App/A.swift", op: .boundary, line: 1), status: .killed,
                                  killedBy: ["PricingTests/a()"], durationSeconds: nil, attempts: 0, detail: nil)
        result.reused = true
        let selection = RunReport.TestSelection(mode: "auto", fallback: false, onlyTesting: ["AppUnitBTests"], matches: [])
        #expect(DetectionComparison.testsThatRan(result, selection) == nil)
        // The narrowed tests of the run it comes from still tell
        result.selectedTests = ["AppUnitATests/PricingTests"]
        result.narrowedOnly = true
        #expect(DetectionComparison.testsThatRan(result, selection) == ["AppUnitATests/PricingTests"])
    }

    @Test func aSelectionOfOnePartIsAWholeTargetAlsoWhenTheTargetsAreKnown() {
        // PricingTests is a test target; LegacyTests has a class of that name
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests"],
                                                inTarget: ["LegacyTests/PricingTests/testX()"]) == false)
        // A function testX() of the target PricingTests: the target named first, not the class of LegacyTests
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests/testX()"],
                                                inTarget: ["LegacyTests/PricingTests/testX()"]) == false)
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests/testX()"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests/testX()"], ranIn: ["LegacyTests"]) == false)
        // Without the targets: only the tests that ran tell
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests"], ranIn: ["LegacyTests"]) == false)
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/testX()"], selectedTests: ["PricingTests"], ranIn: ["PricingTests"]) == true)
    }

    @Test func targetsAreComparedByTheirModuleNames() {
        #expect(SwiftPMResults.moduleName("Shop.Tests") == "Shop_Tests" && SwiftPMResults.moduleName("1Tests") == "_1Tests")
        #expect(DetectionComparison.module(of: "My-Tests/Suite/a-b()") == "My_Tests/Suite/a-b()")
        // swift test's module of the target Shop.Tests, or a target Shop_Tests of an Xcode project: cannot be told,
        // unless the tests that ran name the target itself
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Shop.Tests/PriceTests"],
                                                inTarget: ["Shop_Tests/PriceTests/testA()"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Shop.Tests/PriceTests"],
                                                inTarget: ["Shop_Tests/PriceTests/testA()"], ranIn: ["Shop.Tests"]) == true)
        // The narrowed tests of swift test name the module: a match of module names alone
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Shop.Tests/PriceTests"],
                                                ranIn: ["Shop_Tests/PriceTests"]) == nil)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Shop.Tests/PriceTests"],
                                                ranIn: ["Other/PriceTests"]) == false)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Shop_Tests/PriceTests"],
                                                inTarget: ["Shop_Tests/PriceTests/testA()"]) == true)
        #expect(DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["Other/PriceTests"],
                                                inTarget: ["Shop_Tests/PriceTests/testA()"]) == false)
    }

    @Test func aSelectedWholeTargetIsMatchedWhenTheTestsThatRanHoldTheTestInItAlone() {
        func credit(_ ranIn: [String]?) -> Bool? {
            DetectionComparison.attribution(killedBy: ["PriceTests/testA()"], selectedTests: ["ShopTests"], ranIn: ranIn)
        }
        #expect(credit(["ShopTests"]) == true)
        #expect(credit(["ShopTests/PriceTests"]) == true)
        #expect(credit(["OtherTests/PriceTests"]) == false)
        #expect(credit(["ShopTests", "OtherTests"]) == nil)
        #expect(credit(nil) == nil)
    }

    @Test func aFunctionNamedWithItsModuleIsPlacedByTheWholeIdentifierThatRan() {
        #expect(DetectionComparison.targets(of: "ShopTests/atFifty()", in: ["ShopTests/atFifty()"]) == ["ShopTests"])
        #expect(DetectionComparison.attribution(killedBy: ["ShopTests/atFifty()"], selectedTests: ["ShopTests/atFifty()"], ranIn: ["ShopTests/atFifty()"]) == true)
    }

    @Test func aSummaryWrittenBeforeTheTargetDecodesWithoutIt() throws {
        let failure = try JSONDecoder().decode(TestSummary.Failure.self, from: Data(#"{"test": "A/b()", "message": "m"}"#.utf8))
        #expect(failure.target == nil && failure.test == "A/b()")
    }

    static func observation(_ failures: [TestSummary.Failure]) -> MutantObservation {
        let summary = TestSummary(result: "Failed", totalTestCount: 2, passedTests: 0, failedTests: failures.count, skippedTests: 0, expectedFailures: 0, failures: failures)
        return MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                 runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)
    }

    @Test func killedByIsNamedInItsTargetsOnlyWhenEveryFailureOfEachTestNamesOne() {
        // A suite of that name failed in both targets: the selected one detected it
        #expect(DetectionComparison.attribution(killedBy: ["PricingTests/a()"], selectedTests: ["AppUnitATests/PricingTests"],
                                                inTarget: ["AppUnitATests/PricingTests/a()", "AppUnitBTests/PricingTests/a()"]) == true)
        let a = TestSummary.Failure(test: "PricingTests/a()", message: "m", target: "AppUnitATests")
        let b = TestSummary.Failure(test: "PricingTests/b()", message: "m", target: "AppUnitBTests")
        #expect(MutantExecutor.inTargets(["PricingTests/a()", "PricingTests/b()"], [Self.observation([a, b])])
                == ["AppUnitATests/PricingTests/a()", "AppUnitBTests/PricingTests/b()"])
        // The same test named by two runs of the mutant, in one target
        #expect(MutantExecutor.inTargets(["PricingTests/a()"], [Self.observation([a]), Self.observation([a])]) == ["AppUnitATests/PricingTests/a()"])
        // A failure of that name without a target, or in another target, in another run: not known
        #expect(MutantExecutor.inTargets(["PricingTests/a()"], [Self.observation([a]), Self.observation([.init(test: "PricingTests/a()", message: "m")])]) == nil)
        // Failed in two targets: listed with each
        #expect(MutantExecutor.inTargets(["PricingTests/a()"], [Self.observation([a, .init(test: "PricingTests/a()", message: "m", target: "AppUnitBTests")])])
                == ["AppUnitATests/PricingTests/a()", "AppUnitBTests/PricingTests/a()"])
        // After a crash, only the crash's failures: a test of that name that failed in another target after the host
        // started again is not the detection
        let crashA = TestSummary.Failure(test: "PricingTests/a()", message: "Crash: the test host crashed", target: "AppUnitATests")
        let laterB = TestSummary.Failure(test: "PricingTests/a()", message: "XCTAssertEqual failed", target: "AppUnitBTests")
        #expect(MutantExecutor.inTargets(["PricingTests/a()"], [Self.observation([crashA, laterB])]) == ["AppUnitATests/PricingTests/a()"])
        // A test of killedBy that no failure names (a crash that the log named), and an empty killedBy
        #expect(MutantExecutor.inTargets(["PricingTests/a()", "PricingTests/c()"], [Self.observation([a])]) == nil)
        #expect(MutantExecutor.inTargets([], [Self.observation([a])]) == nil)
        // swift test's function outside a suite, whose name already holds its module, keeps the others' targets
        let fee = TestSummary.Failure(test: "LogicKitTests/fee()", message: "m", target: "LogicKitTests", targetInTest: true)
        #expect(MutantExecutor.inTargets(["PricingTests/a()", "LogicKitTests/fee()"], [Self.observation([a, fee])])
                == ["AppUnitATests/PricingTests/a()", "LogicKitTests/fee()"])
    }
}
