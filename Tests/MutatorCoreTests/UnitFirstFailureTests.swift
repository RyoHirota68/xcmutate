import Foundation
import Testing
@testable import MutatorRunner

/// A mutant run alone against all selected tests, one test target (unit) after another: which runs give a verdict, and
/// which go to `xcodebuild`.
@Suite struct UnitFirstFailureTests {
    typealias Run = UnitFirstFailure.UnitRun

    static func pass(_ tests: Int, activated: Bool = true, seconds: Double = 1) -> Run {
        Run(finished: true, status: "pass", tests: tests, failed: [], activated: activated, seconds: seconds)
    }
    static func fail(_ tests: Int, _ failed: [String], activated: Bool = true, seconds: Double = 1) -> Run {
        Run(finished: true, status: "fail", tests: tests, failed: failed, activated: activated, seconds: seconds)
    }

    @Test func aUnitStepsOnOnlyOnAFullPassAndStopsOnlyOnANamedFailureWithItsOwnActivation() {
        #expect(UnitFirstFailure.step(Self.pass(4), expected: 4) == .next)
        // A pass without the record of the switch in this unit still steps on: another unit may evaluate it
        #expect(UnitFirstFailure.step(Self.pass(4, activated: false), expected: 4) == .next)
        #expect(UnitFirstFailure.step(Self.pass(3), expected: 4) == .fallback("test count"))
        #expect(UnitFirstFailure.step(Self.pass(5), expected: 4) == .fallback("test count"))
        #expect(UnitFirstFailure.step(Self.fail(2, ["A/testOne()"]), expected: 4) == .killed)
        #expect(UnitFirstFailure.step(Self.fail(2, ["A/testOne()"], activated: false), expected: 4) == .fallback("not activated"))
        #expect(UnitFirstFailure.step(Self.fail(2, []), expected: 4) == .fallback("unclear failure"))
        #expect(UnitFirstFailure.step(Run(finished: true, status: "error", tests: 2, failed: [], activated: true, seconds: 1), expected: 4) == .fallback("unclear failure"))
        #expect(UnitFirstFailure.step(Run(finished: true, status: nil, tests: 0, failed: [], activated: true, seconds: 1), expected: 4) == .fallback("unclear failure"))
        // A crash, a hang or a launch that failed: whatever the driver said before
        #expect(UnitFirstFailure.step(Run(finished: false, status: "fail", tests: 2, failed: ["A/testOne()"], activated: true, seconds: 1), expected: 4) == .fallback("no result"))
        #expect(UnitFirstFailure.step(Run(finished: false, status: "pass", tests: 4, failed: [], activated: true, seconds: 1), expected: 4) == .fallback("no result"))
    }

    @Test func theFirstOrTheLastUnitDetects() {
        // The first unit detects: the second is not launched
        #expect(UnitFirstFailure.result([Self.fail(2, ["A/testOne()"], seconds: 3)], expected: [4, 3], total: 7)
                == .killed(unit: 0, tests: 2, failed: ["A/testOne()"], seconds: 3))
        // The last unit detects, after the first passed without evaluating the switch: the tests that ran in both count
        #expect(UnitFirstFailure.result([Self.pass(4, activated: false, seconds: 2), Self.fail(1, ["B/u2()"], seconds: 1.5)], expected: [4, 3], total: 7)
                == .killed(unit: 1, tests: 5, failed: ["B/u2()"], seconds: 3.5))
        // The same suite name in two targets: the failing names are those of the unit that failed
        #expect(UnitFirstFailure.result([Self.pass(4), Self.fail(3, ["Shared/testValue()"])], expected: [4, 3], total: 7)
                == .killed(unit: 1, tests: 7, failed: ["Shared/testValue()"], seconds: 2))
    }

    @Test func survivedNeedsEveryUnitPassedWithItsCountAndTheSwitchEvaluated() {
        #expect(UnitFirstFailure.result([Self.pass(4, seconds: 2), Self.pass(3, activated: false, seconds: 1)], expected: [4, 3], total: 7)
                == .survived(tests: 7, seconds: 3))
        #expect(UnitFirstFailure.result([Self.pass(4, activated: false), Self.pass(3)], expected: [4, 3], total: 7) == .survived(tests: 7, seconds: 2))
        // A pass in one unit establishes nothing: the other unit did not run (an interruption between the units)
        #expect(UnitFirstFailure.result([Self.pass(4)], expected: [4, 3], total: 7) == .fallback("no result"))
        // No unit evaluated the switch (a value cached before the mutant could take effect would look like this)
        #expect(UnitFirstFailure.result([Self.pass(4, activated: false), Self.pass(3, activated: false)], expected: [4, 3], total: 7) == .fallback("not activated"))
        // Another count in the second unit
        #expect(UnitFirstFailure.result([Self.pass(4), Self.pass(2)], expected: [4, 3], total: 7) == .fallback("test count"))
    }

    @Test func aFailureWithoutTheSwitchInItsUnitOrAnythingUnclearGoesToXcodebuild() {
        // The second unit fails, but its trace does not show the switch evaluated there: not a detection, even though
        // the first unit evaluated it
        #expect(UnitFirstFailure.result([Self.pass(4), Self.fail(3, ["B/u2()"], activated: false)], expected: [4, 3], total: 7) == .fallback("not activated"))
        #expect(UnitFirstFailure.result([Self.pass(4), Run(finished: false, status: nil, tests: 0, failed: [], activated: true, seconds: 1)], expected: [4, 3], total: 7)
                == .fallback("no result"))
        #expect(UnitFirstFailure.result([], expected: [4, 3], total: 7) == .fallback("no result"))
    }

    @Test func theCountsMustBeThoseOfSeveralUnitsThatAddUpToTheBaseline() {
        #expect(UnitFirstFailure.result([Self.pass(4), Self.pass(3)], expected: [4, 3], total: 8) == .fallback("test count"))
        #expect(UnitFirstFailure.result([Self.pass(4)], expected: [4], total: 4) == .fallback("test count"))
        // More runs than units cannot happen; they are not taken
        #expect(UnitFirstFailure.result([Self.pass(4), Self.pass(3), Self.pass(1)], expected: [4, 3], total: 7) == .fallback("test count"))
    }

    @Test func onlySeveralTargetsOfOneTestPlanConfigurationWithEveryCountKnownRunOneAfterAnother() {
        typealias Units = UnitsAndDirectLaunchTests
        let two = Units.setup([Units.target("A", configuration: "Default"), Units.target("B", configuration: "Default")], expectedTests: 7)
        #expect(MutantExecutor.unitCounts(two, known: [0: 4, 1: 3], total: 7) == [4, 3])
        // A count not known yet, or counts that do not add up to the baseline
        #expect(MutantExecutor.unitCounts(two, known: [0: 4], total: 7) == nil)
        #expect(MutantExecutor.unitCounts(two, known: [0: 4, 1: 2], total: 7) == nil)
        #expect(MutantExecutor.unitCounts(two, known: [0: 4, 1: 3], total: 8) == nil)
        // One unit: the path of one unit
        let one = Units.setup([Units.target("A", configuration: "Default")], expectedTests: 4)
        #expect(MutantExecutor.unitCounts(one, known: [0: 4], total: 4) == nil)
        // Two configurations
        let configurations = Units.setup([Units.target("A", configuration: "ja"), Units.target("B", configuration: "ja"),
                                          Units.target("A", configuration: "en"), Units.target("B", configuration: "en")], expectedTests: 7)
        #expect(MutantExecutor.unitCounts(configurations, known: [0: 4, 1: 3, 2: 4, 3: 3], total: 7) == nil)
        // An .xctestrun file without test-plan configurations: the order of its targets is not xcodebuild's
        let older = Units.setup([Units.target("A", configuration: nil), Units.target("B", configuration: nil)], expectedTests: 7)
        #expect(MutantExecutor.unitCounts(older, known: [0: 4, 1: 3], total: 7) == nil)
    }

    /// Why several units do not run one after another, or the suites run first not in their unit: each condition of
    /// `unitCounts` and `unitHoldingAll` has a key of its own in `durations.breakdown.firstFailureSkipped` (#565).
    @Test func eachConditionThatKeepsAMutantFromTheStopAtTheFirstFailureHasItsOwnReason() {
        typealias Units = UnitsAndDirectLaunchTests
        typealias Skip = MutantExecutor.FirstFailureSkip
        let two = Units.setup([Units.target("A", configuration: "Default"), Units.target("B", configuration: "Default")], expectedTests: 7)
        #expect(MutantExecutor.unitCountsRefusal(two, known: [0: 4, 1: 3], total: 7) == nil)
        #expect(MutantExecutor.unitCountsRefusal(two, known: [0: 4], total: 7) == Skip.unitsNotCounted)
        #expect(MutantExecutor.unitCountsRefusal(two, known: [0: 4, 1: 2], total: 7) == Skip.unitCountsDisagree)
        #expect(MutantExecutor.unitCountsRefusal(two, known: [0: 4, 1: 3], total: 8) == Skip.unitCountsDisagree)
        let configurations = Units.setup([Units.target("A", configuration: "ja"), Units.target("B", configuration: "ja"),
                                          Units.target("A", configuration: "en"), Units.target("B", configuration: "en")], expectedTests: 7)
        #expect(MutantExecutor.unitCountsRefusal(configurations, known: [0: 4, 1: 3, 2: 4, 3: 3], total: 7) == Skip.configurations)
        let older = Units.setup([Units.target("A", configuration: nil), Units.target("B", configuration: nil)], expectedTests: 7)
        #expect(MutantExecutor.unitCountsRefusal(older, known: [0: 4, 1: 3], total: 7) == Skip.unitOrder)

        let counts = ["A/SlowTests": 5, "B/FareTests": 1]
        func refusal(_ selected: [String], setup: SharedProcess.Setup? = nil, known: [Int: Int] = [0: 6, 1: 3], expected: Int) -> String? {
            let holding = MutantExecutor.unitHolding(selected, setup: setup ?? two, known: known, expectedTests: expected,
                                                     testCount: { ids in ids.reduce(0) { $0 + (counts[$1] ?? 0) } })
            // Exactly one of the two
            #expect((holding.holding == nil) == (holding.refusal != nil))
            return holding.refusal
        }
        #expect(refusal(["B/FareTests"], expected: 1) == nil)
        #expect(refusal(["A/SlowTests", "B/FareTests"], expected: 6) == Skip.suitesInSeveralUnits)
        #expect(refusal(["B/FareTests"], known: [0: 6], expected: 1) == Skip.unitNotCounted)
        #expect(refusal(["B/FareTests"], expected: 2) == Skip.suitesTestCount)
        #expect(refusal(["Other/FareTests"], expected: 0) == Skip.suitesInNoUnit)
        #expect(refusal(["B/FareTests"], setup: configurations, known: [0: 6, 1: 3, 2: 6, 3: 3], expected: 1) == Skip.configurations)

        // Which runs may stop at their first failure at all: against every test, or against the suites run first;
        // a run of other narrowed tests is not counted
        #expect(MutantExecutor.mayStopAtFirstFailure(selected: nil, firstSuites: nil))
        #expect(MutantExecutor.mayStopAtFirstFailure(selected: nil, firstSuites: ["B/FareTests"]))
        #expect(MutantExecutor.mayStopAtFirstFailure(selected: ["B/FareTests"], firstSuites: ["B/FareTests"]))
        #expect(!MutantExecutor.mayStopAtFirstFailure(selected: ["B/FareTests"], firstSuites: nil))
        #expect(!MutantExecutor.mayStopAtFirstFailure(selected: ["B/FareTests"], firstSuites: ["A/SlowTests"]))
    }

    /// The line of the breakdown says why mutants were not stopped at their first failing test, the most frequent
    /// reason first, without the run's own choices (another runner, the option, no shared processes) (#565).
    @Test func theBreakdownSaysWhyMutantsWereNotStoppedAtTheFirstFailure() {
        var breakdown = RunDurations.Breakdown(startupRunSeconds: 0, startupRunProcesses: 0, wholeSelectionSeconds: 30, wholeSelectionMutants: 3,
                                               wholeSelectionReasons: [:], ownTestsSeconds: 0, ownTestsMutants: 0,
                                               recheckSeconds: 0, recheckMutants: 0, controlSeconds: 0, finalBaselineSeconds: 0, lostProcesses: 0,
                                               otherSeconds: 0, totalSeconds: 30)
        breakdown.firstFailureSkipped = ["unitsNotCounted": 7, "provisional": 3, "recheck": 3]
        #expect(breakdown.firstFailureNote == "13 mutants run alone not stopped at the first failing test (7 unitsNotCounted, 3 provisional, 3 recheck)")
        #expect(breakdown.line.hasSuffix("; 13 mutants run alone not stopped at the first failing test (7 unitsNotCounted, 3 provisional, 3 recheck)"))
        #expect(breakdown.unitNote == "")
        // Also when the runs against all tests took no time of their own (only rechecks, their time elsewhere)
        breakdown.wholeSelectionSeconds = 0
        breakdown.firstFailureSkipped = ["recheck": 40]
        #expect(breakdown.line.hasSuffix("; 40 mutants run alone not stopped at the first failing test (40 recheck)"), "\(breakdown.line)")
        breakdown.firstFailureSkipped = ["runner": 4, "noAnswer": 1, "recheck": 0]
        #expect(breakdown.firstFailureNote == "1 mutant run alone not stopped at the first failing test (1 noAnswer)")
        // A reason with no mutant says nothing, and nothing is said when every reason has none
        breakdown.firstFailureSkipped = ["recheck": 0]
        #expect(breakdown.firstFailureNote == "")
        breakdown.firstFailureSkipped = ["runner": 4, "disabled": 1, "noSharedProcess": 2]
        #expect(breakdown.firstFailureNote == "")
        #expect(!breakdown.line.contains("not stopped at the first failing test"))
        // In the JSON report, all of them; absent when there were none
        let encoded = String(decoding: try! JSONEncoder().encode(breakdown), as: UTF8.self)
        #expect(encoded.contains("\"firstFailureSkipped\""))
        breakdown.firstFailureSkipped = nil
        #expect(!String(decoding: try! JSONEncoder().encode(breakdown), as: UTF8.self).contains("firstFailureSkipped"))
    }

    @Test func theBreakdownSaysWhatTheRunsOneTargetAfterAnotherSavedAndWhereTheyFellBack() {
        var breakdown = RunDurations.Breakdown(startupRunSeconds: 0, startupRunProcesses: 0, wholeSelectionSeconds: 30, wholeSelectionMutants: 3,
                                               wholeSelectionReasons: [:], wholeSelectionStopped: 2, ownTestsSeconds: 0, ownTestsMutants: 0,
                                               recheckSeconds: 0, recheckMutants: 0, controlSeconds: 0, finalBaselineSeconds: 0, lostProcesses: 0,
                                               otherSeconds: 0, totalSeconds: 30)
        #expect(breakdown.unitNote == "")
        breakdown.unitLaunchesSkipped = 1
        breakdown.unitFallbacks = ["not activated": 1, "no result": 2]
        #expect(breakdown.unitNote == "; 1 test target launch skipped after a detection in an earlier target; 3 runs one target after another made again under xcodebuild (2 no result, 1 not activated)")
        breakdown.unitLaunchesSkipped = 2
        breakdown.unitFallbacks = ["test count": 1]
        #expect(breakdown.unitNote == "; 2 test target launches skipped after a detection in an earlier target; 1 run one target after another made again under xcodebuild (1 test count)")
        #expect(breakdown.line.contains("2 stopped at the first failing test; 2 test target launches skipped"))
        // No launch skipped: no word about it; the reasons by count first, then by name
        breakdown.unitLaunchesSkipped = 0
        breakdown.unitFallbacks = ["no result": 1, "not activated": 2, "test count": 1]
        #expect(breakdown.unitNote == "; 4 runs one target after another made again under xcodebuild (2 not activated, 1 no result, 1 test count)")
    }

    @Test func theSuitesRunFirstRunInTheirUnitOnlyWhenOneUnitHoldsThemAllAndItsCountIsKnown() {
        typealias Units = UnitsAndDirectLaunchTests
        let two = Units.setup([Units.target("AppATests", configuration: "Default"), Units.target("AppBTests", configuration: "Default")], expectedTests: 9)
        let counts = ["AppATests/SlowTests": 5, "AppBTests/FareTests": 1, "AppBTests/TollTests": 2]
        func unit(_ selected: [String], setup: SharedProcess.Setup? = nil, known: [Int: Int] = [0: 6, 1: 3], expected: Int) -> MutantExecutor.UnitHolding? {
            MutantExecutor.unitHoldingAll(selected, setup: setup ?? two, known: known, expectedTests: expected,
                                          testCount: { ids in ids.reduce(0) { $0 + (counts[$1] ?? 0) } })
        }
        // In the second target: run there, without the target's name
        #expect(unit(["AppBTests/FareTests"], expected: 1) == .init(unit: 1, only: ["FareTests"]))
        #expect(unit(["AppBTests/FareTests", "AppBTests/TollTests"], expected: 3) == .init(unit: 1, only: ["FareTests", "TollTests"]))
        #expect(unit(["AppATests/SlowTests"], expected: 5) == .init(unit: 0, only: ["SlowTests"]))
        // In two targets: under xcodebuild
        #expect(unit(["AppATests/SlowTests", "AppBTests/FareTests"], expected: 6) == nil)
        #expect(unit(["AppBTests/FareTests", "AppATests/SlowTests"], expected: 6) == nil)
        // The unit's driver has not run its tests without mutants yet
        #expect(unit(["AppBTests/FareTests"], known: [0: 6], expected: 1) == nil)
        // Another number of tests than the run expects
        #expect(unit(["AppBTests/FareTests"], expected: 2) == nil)
        // In no target of the run, or nothing
        #expect(unit(["OtherTests/FareTests"], expected: 0) == nil)
        #expect(unit([], expected: 0) == nil)
        // A target whose name begins with another's is not taken for it
        #expect(MutantExecutor.unitHoldingAll(["AppBTestsMore/FareTests"], setup: two, known: [0: 6, 1: 3], expectedTests: 0, testCount: { _ in 0 }) == nil)
        // Several test-plan configurations: xcodebuild would run the suites in each of them
        let configurations = Units.setup([Units.target("AppATests", configuration: "ja"), Units.target("AppBTests", configuration: "ja"),
                                          Units.target("AppATests", configuration: "en"), Units.target("AppBTests", configuration: "en")], expectedTests: 9)
        #expect(unit(["AppBTests/FareTests"], setup: configurations, known: [0: 6, 1: 3, 2: 6, 3: 3], expected: 1) == nil)
        // An .xctestrun file without test-plan configurations: one run of every target, as with one configuration
        let older = Units.setup([Units.target("AppATests", configuration: nil), Units.target("AppBTests", configuration: nil)], expectedTests: 9)
        #expect(unit(["AppBTests/FareTests"], setup: older, expected: 1) == .init(unit: 1, only: ["FareTests"]))
    }
}
