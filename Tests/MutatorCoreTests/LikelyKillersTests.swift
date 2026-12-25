import Foundation
@testable import MutatorRunner
import Testing

@Suite("Suites likely to detect a mutant, run first")
struct LikelyKillersTests {
    static func suite(_ name: String, tests: Int, seconds: Double?, bundle: String = "AppTests") -> TestSuiteInfo {
        TestSuiteInfo(bundle: bundle, name: name, identifier: name, testCount: tests, seconds: seconds)
    }

    /// Three suites in the order of the result bundle: a slow one, a short one, and the one that detects.
    static let catalog = LikelyKillers(suites: [suite("ASlowTests", tests: 40, seconds: 60), suite("BShortTests", tests: 5, seconds: 2),
                                                suite("CPriceTests", tests: 4, seconds: 3)], totalTestCount: 49)!

    @Test("The declaration of a stable key is its file and its declaration")
    func declarationOfKey() {
        #expect(KillerHints.declaration(ofKey: "Sources/Price.swift::Price.total()::boundary::0a1b") == "Sources/Price.swift::Price.total()")
        // Declarations with "::" in them keep it
        #expect(KillerHints.declaration(ofKey: "A.swift::Outer::Inner.f()::negation::ff") == "A.swift::Outer::Inner.f()")
        #expect(KillerHints.declaration(ofKey: "odd") == "odd")
    }

    @Test("Tests that detected mutants of the same declaration in this run come first, then those of an earlier run")
    func hintsInOrder() {
        var hints = KillerHints(earlier: [
            "P.swift::total()::boundary::1": ["CPriceTests/testEarlier()"],
            "P.swift::total()::negation::2": ["BShortTests/testOther()"],
            "P.swift::other()::negation::3": ["ASlowTests/testUnrelated()"],
        ])
        #expect(hints.tests(for: "P.swift::total()::boundary::1") == ["CPriceTests/testEarlier()", "BShortTests/testOther()"])
        hints.noteDetection(key: "P.swift::total()::return-value::4", tests: ["CPriceTests/testTotal()", "CPriceTests/testEarlier()"])
        hints.noteDetection(key: "P.swift::total()::return-value::5", tests: [])
        #expect(hints.tests(for: "P.swift::total()::boundary::1") == ["CPriceTests/testTotal()", "CPriceTests/testEarlier()", "BShortTests/testOther()"])
        // Another declaration: only what concerns it
        #expect(hints.tests(for: "P.swift::other()::boundary::6") == ["ASlowTests/testUnrelated()"])
        #expect(hints.tests(for: "Q.swift::f()::boundary::7").isEmpty)
        // The tests that detected this very mutant come before those of other mutants of its declaration
        #expect(KillerHints(earlier: ["P.swift::total()::boundary::1": ["CPriceTests/testEarlier()"],
                                      "P.swift::total()::negation::2": ["BShortTests/testOther()"]])
            .tests(for: "P.swift::total()::negation::2") == ["BShortTests/testOther()", "CPriceTests/testEarlier()"])
    }

    @Test("Failed tests map to the suites that hold them; names that are not one suite are left out")
    func suitesOfTests() {
        #expect(Self.catalog.suites(ofTests: ["CPriceTests/testTotal()", "CPriceTests/testTax()"]) == ["AppTests/CPriceTests"])
        #expect(Self.catalog.suites(ofTests: ["", "CPriceTests/testTotal()", "BShortTests/testA()", "Unknown/test()"]) == ["AppTests/BShortTests", "AppTests/CPriceTests"])
        // A suite is found by its identifier or by its name
        let named = LikelyKillers(suites: [TestSuiteInfo(bundle: "AppTests", name: "Prices", identifier: "PriceTests", testCount: 1, seconds: 1),
                                           TestSuiteInfo(bundle: "AppTests", name: "Taxes", identifier: "TaxTests", testCount: 1, seconds: 1)],
                                  totalTestCount: 2)
        #expect(named?.suites(ofTests: ["PriceTests/test()"]) == ["AppTests/PriceTests"])
        #expect(named?.suites(ofTests: ["Taxes/test()"]) == ["AppTests/TaxTests"])
        #expect(Self.catalog.testCount(of: ["AppTests/BShortTests", "AppTests/CPriceTests"]) == 9)
        #expect(Self.catalog.testCount(of: ["AppTests/Unknown"]) == nil)
        // The same suite name in two test bundles: not one suite
        let two = LikelyKillers(suites: [Self.suite("PriceTests", tests: 1, seconds: 1, bundle: "ATests"), Self.suite("PriceTests", tests: 1, seconds: 1, bundle: "BTests")],
                                totalTestCount: 2)
        #expect(two?.suites(ofTests: ["PriceTests/test()"]) == [])
    }

    @Test("Suites that do not add up to the baseline, or that have no identifier, are not used")
    func unusableCatalog() {
        #expect(LikelyKillers(suites: [Self.suite("A", tests: 3, seconds: 1)], totalTestCount: 4) == nil)
        #expect(LikelyKillers(suites: [], totalTestCount: 0) == nil)
        #expect(LikelyKillers(suites: [TestSuiteInfo(bundle: "AppTests", name: "", identifier: "", testCount: 3, seconds: 1)], totalTestCount: 3) == nil)
    }

    @Test("Run first only when what a detection saves is more than what a miss costs")
    func worthRunningFirst() {
        // Stopping at the first failure: 62 s of tests come before the detecting suite; a miss costs 3 s and a start
        #expect(Self.catalog.worthRunningFirst(["AppTests/CPriceTests"], startupSeconds: 10, stopsAtFirstFailure: true))
        #expect(!Self.catalog.worthRunningFirst(["AppTests/CPriceTests"], startupSeconds: 60, stopsAtFirstFailure: true))
        // The slow suite comes first anyway: nothing to save before it
        #expect(!Self.catalog.worthRunningFirst(["AppTests/ASlowTests"], startupSeconds: 1, stopsAtFirstFailure: true))
        // A run of every test: a detection saves the other suites (62 s) against 3 s and a start
        #expect(Self.catalog.worthRunningFirst(["AppTests/CPriceTests"], startupSeconds: 10, stopsAtFirstFailure: false))
        #expect(!Self.catalog.worthRunningFirst(["AppTests/ASlowTests"], startupSeconds: 10, stopsAtFirstFailure: false))
        // Every suite, none, or one that is not in the baseline
        #expect(!Self.catalog.worthRunningFirst(["AppTests/ASlowTests", "AppTests/BShortTests", "AppTests/CPriceTests"], startupSeconds: 0, stopsAtFirstFailure: false))
        #expect(!Self.catalog.worthRunningFirst([], startupSeconds: 0, stopsAtFirstFailure: true))
        #expect(!Self.catalog.worthRunningFirst(["AppTests/Unknown"], startupSeconds: 0, stopsAtFirstFailure: true))
        // A start that is not known
        #expect(!Self.catalog.worthRunningFirst(["AppTests/CPriceTests"], startupSeconds: .infinity, stopsAtFirstFailure: true))
        // A run without mutants is due: a miss costs a second start and run of the suite, and a detection also saves
        // the run of the other suites without mutants (30 s here), which outweighs it
        let three = LikelyKillers(suites: [Self.suite("A", tests: 10, seconds: 10), Self.suite("B", tests: 1, seconds: 2), Self.suite("C", tests: 20, seconds: 20)],
                                  totalTestCount: 31)!
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 10, stopsAtFirstFailure: true))
        // As much saved as spent: not run first
        #expect(three.worthRunningFirst(["AppTests/B"], startupSeconds: 7.9, stopsAtFirstFailure: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 8, stopsAtFirstFailure: true))
        #expect(three.worthRunningFirst(["AppTests/B"], startupSeconds: 10, stopsAtFirstFailure: true, controlDue: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 20, stopsAtFirstFailure: true, controlDue: true))
        // Just below, at and above the threshold in each case: stopping at the first failure with a run without
        // mutants due (10 + 30 s saved against twice the start and 2 s), a run of every test (30 s against the start
        // and 2 s), and a run of every test with a run without mutants due (30 + 30 s against twice the start and 2 s)
        #expect(three.worthRunningFirst(["AppTests/B"], startupSeconds: 17.9, stopsAtFirstFailure: true, controlDue: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 18, stopsAtFirstFailure: true, controlDue: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 18.1, stopsAtFirstFailure: true, controlDue: true))
        #expect(three.worthRunningFirst(["AppTests/B"], startupSeconds: 27.9, stopsAtFirstFailure: false))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 28, stopsAtFirstFailure: false))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 28.1, stopsAtFirstFailure: false))
        #expect(three.worthRunningFirst(["AppTests/B"], startupSeconds: 27.9, stopsAtFirstFailure: false, controlDue: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 28, stopsAtFirstFailure: false, controlDue: true))
        #expect(!three.worthRunningFirst(["AppTests/B"], startupSeconds: 28.1, stopsAtFirstFailure: false, controlDue: true))
        // A negative start counts as none: the slow suite, which comes first, saves nothing, and a negative start
        // must not make its run look cheaper than that
        #expect(!Self.catalog.worthRunningFirst(["AppTests/ASlowTests"], startupSeconds: -100, stopsAtFirstFailure: true))
        // A suite whose time is not known
        let unknown = LikelyKillers(suites: [Self.suite("A", tests: 1, seconds: nil), Self.suite("B", tests: 1, seconds: 1)], totalTestCount: 2)!
        #expect(!unknown.worthRunningFirst(["AppTests/B"], startupSeconds: 0, stopsAtFirstFailure: true))
    }

    @Test("The breakdown says how many mutants ran those suites first, and reports of earlier versions still decode")
    func breakdownLine() throws {
        var breakdown = RunDurations.Breakdown(startupRunSeconds: 0, startupRunProcesses: 0, wholeSelectionSeconds: 30, wholeSelectionMutants: 4,
                                               wholeSelectionReasons: ["uneven": 4], ownTestsSeconds: 0, ownTestsMutants: 0, recheckSeconds: 0,
                                               recheckMutants: 0, controlSeconds: 0, finalBaselineSeconds: 0, lostProcesses: 0, otherSeconds: 0, totalSeconds: 30)
        #expect(!breakdown.line.contains("ran first"))
        breakdown.firstRuns = 3
        breakdown.firstRunDetected = 2
        #expect(breakdown.line.contains("4 evaluated unequally often; 3 ran first the suites that detected mutants of their declaration, which detected 2"))
        // A report of an earlier version has no such fields
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(breakdown)) as? [String: Any])
        object["firstRuns"] = nil
        object["firstRunDetected"] = nil
        let decoded = try JSONDecoder().decode(RunDurations.Breakdown.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.firstRuns == nil)
    }
}
