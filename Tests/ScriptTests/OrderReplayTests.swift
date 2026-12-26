import Foundation
import Testing

/// scripts/order-replay.py: measured runs replayed offline in other orders of their mutants (#490), on the rows of
/// scripts/fixtures/order-replay.
@Suite struct OrderReplayTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/order-replay.py").path
    static let fixtures = repositoryRoot.appendingPathComponent("scripts/fixtures/order-replay")
    static let rows = fixtures.appendingPathComponent("rows.jsonl").path
    static let runs = fixtures.appendingPathComponent("runs.json").path
    static let validation = fixtures.appendingPathComponent("validation-rows.jsonl").path

    static func replay(_ arguments: [String], validation: Bool = true) throws -> [String: Any] {
        let result = try #require(runProcess("/usr/bin/python3", [script, "--rows", rows, "--runs", runs, "--json", "-",
                                                                   "--budget", "150", "--budget", "300", "--budget", "600"]
                                                                  + (validation ? ["--validation-rows", Self.validation] : []) + arguments))
        #expect(result.status == 0, "\(result.output)")
        return try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
    }

    static func run(_ summary: [String: Any], _ name: String) -> [String: Any] {
        (summary["runs"] as? [[String: Any]] ?? []).first { $0["run"] as? String == name } ?? [:]
    }

    static func order(_ run: [String: Any], _ name: String) -> [String: Any] {
        (run["orders"] as? [String: Any])?[name] as? [String: Any] ?? [:]
    }

    static func first(_ run: [String: Any], _ name: String) -> Double? {
        (order(run, name)["first_finding_seconds"] as? NSNumber)?.doubleValue
    }

    static func budget(_ run: [String: Any], _ name: String, _ seconds: Int) -> [String: Any] {
        (order(run, name)["budgets"] as? [String: Any])?[String(seconds)] as? [String: Any] ?? [:]
    }

    static func hashes(_ run: [String: Any], _ name: String) -> [String] {
        (order(run, name)["verdict_order"] as? [String] ?? []).map { String($0.split(separator: ":").last ?? "") }
    }

    @Test func eachOrderGivesItsVerdictsInTurnAfterTheSetup() throws {
        let summary = try Self.replay(["--confirm", "inline"])
        let a1 = Self.run(summary, "a1")
        // Two survivors of one missing check are one gap; the unreviewed survivor is none
        #expect(a1["gaps_in_run"] as? Int == 1)
        #expect(Self.budget(a1, "today", 300)["gaps"] as? Int == 1)
        // Setup 100 s, then each mutant's own time: today's order reaches the first actionable survivor at 160 s
        #expect(Self.first(a1, "today") == 160)
        // Estimates from the other diffs: the arithmetic (2 s) and boundary (median 4 s) mutants first, the operator
        // without an estimate (side-effect-removal) last
        #expect(Self.first(a1, "cheap-first") == 165)
        #expect(Self.hashes(a1, "cheap-first") == ["04", "01", "02", "03", "06"])
        // The operator that gave a gap per 20 s in the other diff comes first
        #expect(Self.first(a1, "gap-rate") == 150)
        // The journal's order
        #expect(Self.hashes(a1, "recorded") == ["01", "04", "06", "02", "03"])
        // By 150 s: the setup, then 50 s of mutants; the mutant that was not reached is settled with the setup
        #expect(Self.budget(a1, "gap-rate", 150)["complete"] as? Int == 2)
        #expect(Self.budget(a1, "today", 150)["complete"] as? Int == 2 && Self.budget(a1, "today", 150)["pending"] as? Int == 4)
    }

    @Test func tiesKeepTodaysPlaceAndAMissingEstimateComesAfterTheOthers() throws {
        let a2 = Self.run(try Self.replay(["--confirm", "inline"]), "a2")
        // Boundary (median 1 s in the other diffs) before arithmetic (5 s); the two boundary mutants, with the same
        // estimate, keep today's order; min-max has no estimate in the other diffs and comes last
        #expect(Self.hashes(a2, "cheap-first") == ["12", "13", "11", "15", "14"])
        #expect(Self.hashes(a2, "today") == ["11", "12", "13", "14", "15"])
        // Without a journal, recorded is today's order
        #expect(Self.hashes(a2, "recorded") == Self.hashes(a2, "today"))
        #expect(Self.first(a2, "today") == 85 && Self.first(a2, "gap-rate") == 70)
        // An operator seen only in the validation run is learned from nowhere
        #expect(!(Self.run(try Self.replay([]), "a1")["estimated_operators"] as? [String] ?? []).contains("loop-control"))
    }

    @Test func todaysQueuesGiveASurvivorItsVerdictAfterEveryOtherMutant() throws {
        let a1 = Self.run(try Self.replay(["--confirm", "today"]), "a1")
        // The killed and the survivors: whatever the order, the survivors' verdicts come last
        for name in ["today", "cheap-first", "gap-rate", "boundary-first", "condition-first"] {
            #expect(Array(Self.hashes(a1, name).prefix(2)).sorted() == ["01", "04"], "\(name)")
            #expect(Self.first(a1, name) == 165, "\(name)")
        }
        // Only the order among the survivors moves the first finding: the journal ran the unreviewed one first
        #expect(Self.first(a1, "recorded") == 195)
    }

    @Test func aSetupLongerThanTheBudgetLeavesEveryMutantPendingAndAnEmptyDiffHasNothingToOrder() throws {
        let summary = try Self.replay([])
        let a4 = Self.run(summary, "a4")
        #expect(Self.budget(a4, "today", 300)["setup_over_budget"] as? Bool == true)
        #expect(Self.budget(a4, "today", 300)["complete"] as? Int == 0 && Self.budget(a4, "today", 300)["pending"] as? Int == 1)
        #expect(Self.budget(a4, "today", 600)["complete"] as? Int == 1)
        let totals = ((summary["totals"] as? [String: Any])?["today"] as? [String: Any])?["300"] as? [String: Any]
        #expect(totals?["runs_with_setup_over_budget"] as? Int == 1)
        let a3 = Self.run(summary, "a3")
        #expect(a3["mutants"] as? Int == 0 && Self.first(a3, "today") == nil)
        #expect(Self.budget(a3, "today", 150)["complete"] as? Int == 0 && Self.budget(a3, "today", 150)["pending"] as? Int == 0)
        // Runs that cannot be replayed say why
        #expect(Self.run(summary, "a5")["skipped"] as? String == "no setup time")
        #expect(Self.run(summary, "a6")["skipped"] as? String == "mutants that ran without a time: 1")
    }

    @Test func validationRunsAreScoredWithTheirLabelsAndTheProxyCountsSurvivorsByDeclaration() throws {
        #expect(Self.run(try Self.replay([]), "v1")["gaps_in_run"] as? Int == 1)
        // Without their labels, the validation run shows no gap
        #expect(Self.run(try Self.replay([], validation: false), "v1")["gaps_in_run"] as? Int == 0)
        // Every survivor, by its declaration: the two of Cart.discount() are one, Cart.log() another
        #expect(Self.run(try Self.replay(["--gaps", "survivors"]), "a1")["gaps_in_run"] as? Int == 2)
        // Scaled to the run's wall-clock time: setup and mutants add up to it
        let wall = Self.run(try Self.replay(["--time", "wall"]), "a1")
        #expect((Self.order(wall, "today")["total_seconds"] as? NSNumber)?.doubleValue.rounded() == 300)
    }

    @Test func badRowsAreRefused() throws {
        try withTemporaryDirectory { directory in
            let bad = directory.appendingPathComponent("rows.jsonl")
            try #"{"run": "a1", "diff": "d1", "key": "", "operator": "boundary", "status": "Killed"}"#.write(to: bad, atomically: true, encoding: .utf8)
            let result = try #require(runProcess("/usr/bin/python3", [Self.script, "--rows", bad.path, "--runs", Self.runs]))
            #expect(result.status == 1 && result.output.contains("line 1: no key"), "\(result.output)")
        }
    }
}
