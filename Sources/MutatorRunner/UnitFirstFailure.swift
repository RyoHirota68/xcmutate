import Foundation

/// A run of one mutant alone against all selected tests, with several test targets (units) of one configuration: one
/// process per unit, one unit after another, each with the mutant on from its launch and a trace of its own, stopped at
/// the first unit whose tests fail with the mutant's switch recorded as evaluated while active there.
///
/// What each unit's process showed decides whether the next unit runs, whether the mutant is Killed here, or whether
/// the whole run goes to `xcodebuild` as before. Kept apart from `Judgement`: it only says which observation the runs
/// give, and the observation is then judged as every other one.
enum UnitFirstFailure {
    /// What one unit's process reported.
    struct UnitRun: Equatable {
        /// The process ended by itself after the driver's report (not a crash, a hang, a launch that failed or an
        /// interruption).
        var finished: Bool
        /// The driver's status of the run: "pass", "fail" or anything else (incomplete).
        var status: String?
        var tests: Int
        /// The failing tests that the driver named.
        var failed: [String]
        /// The switch was recorded as evaluated while active in this unit's trace.
        var activated: Bool
        var seconds: Double
    }

    /// What follows a unit's run.
    enum Step: Equatable {
        /// Every test of the unit passed, as many as the unit runs without mutants: the next unit runs.
        case next
        /// Named tests failed in this unit with the switch evaluated while active there: the run stops here.
        case killed
        /// No verdict from these runs: the mutant runs under `xcodebuild` (the reason, for the progress).
        case fallback(String)
    }

    /// The step after `run`, of a unit that runs `expected` tests without mutants. A failure counts only with the
    /// record of the switch in the same unit's trace: a unit whose tests fail while the switch was not evaluated there
    /// failed for another reason, which `xcodebuild` is to show. A pass counts only with the unit's full count.
    static func step(_ run: UnitRun, expected: Int) -> Step {
        guard run.finished else { return .fallback("no result") }
        switch run.status {
        case "pass":
            return run.tests == expected ? .next : .fallback("test count")
        case "fail":
            guard !run.failed.isEmpty else { return .fallback("unclear failure") }
            return run.activated ? .killed : .fallback("not activated")
        default:
            return .fallback("unclear failure")
        }
    }

    /// The observation that the runs of the units give, or the reason they give none. `expected` holds the count of
    /// each unit in the order run; `total` is the count of the baseline, which the units must add up to. Survived needs
    /// every unit run and passed with its count, and the switch evaluated while active in one of them at least: a pass
    /// in one unit establishes nothing by itself.
    enum Result: Equatable {
        case killed(unit: Int, tests: Int, failed: [String], seconds: Double)
        case survived(tests: Int, seconds: Double)
        case fallback(String)
    }

    static func result(_ runs: [UnitRun], expected: [Int], total: Int) -> Result {
        guard expected.count > 1, expected.reduce(0, +) == total else { return .fallback("test count") }
        var tests = 0
        var seconds = 0.0
        for (index, run) in runs.enumerated() {
            guard index < expected.count else { return .fallback("test count") }
            tests += run.tests
            seconds += run.seconds
            switch step(run, expected: expected[index]) {
            case .next: continue
            case .killed: return .killed(unit: index, tests: tests, failed: run.failed, seconds: seconds)
            case let .fallback(reason): return .fallback(reason)
            }
        }
        guard runs.count == expected.count else { return .fallback("no result") }
        guard runs.contains(where: \.activated) else { return .fallback("not activated") }
        return .survived(tests: total, seconds: seconds)
    }
}
