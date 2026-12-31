@testable import MutatorRunner
import Testing

/// The decisions after a run, without a test runner (#384).
@Suite struct ConfirmationPolicyTests {
    typealias Decision = ConfirmationPolicy.Decision

    @Test func aNarrowedPass() {
        // (narrowed, recheck, rechecking, interrupted) → decision
        let table: [((Bool, Bool, Bool, Bool), Decision)] = [
            ((true, true, false, false), .recheckWholeSelection),
            ((true, true, false, true), .leavePending),
            ((true, true, true, false), .settle),   // this was the recheck
            ((true, true, true, true), .settle),
            ((true, false, false, false), .settle), // --no-recheck-survivors
            ((true, false, false, true), .settle),
            ((false, true, false, false), .settle), // the whole selection ran already
            ((false, true, false, true), .settle),
        ]
        for ((narrowed, recheck, rechecking, interrupted), expected) in table {
            #expect(ConfirmationPolicy.afterNarrowedPass(narrowed: narrowed, recheckSurvivors: recheck, rechecking: rechecking,
                                                         interrupted: interrupted) == expected, "\(narrowed) \(recheck) \(rechecking) \(interrupted)")
        }
    }

    @Test func aNarrowedDetection() {
        for confirmation in KillConfirmation.allCases {
            for narrowed in [false, true] {
                for confirming in [false, true] {
                    for interrupted in [false, true] {
                        let expected: Decision = confirmation == .full && narrowed && !confirming
                            ? (interrupted ? .leavePending : .confirmAgainstWholeSelection) : .settle
                        #expect(ConfirmationPolicy.afterNarrowedDetection(narrowed: narrowed, confirmation: confirmation, confirming: confirming,
                                                                          interrupted: interrupted) == expected)
                    }
                }
            }
        }
    }

    @Test func aRunOfAllTestsAfterTheMutantsOwnPassingRunOfSomeOfThem() {
        // The recheck of a survivor of its narrowed tests, and the run after the suites run first passed
        #expect(ConfirmationPolicy.followsOwnPassingRun(narrowed: false, rechecking: true, passedSuitesRunFirst: false))
        #expect(ConfirmationPolicy.followsOwnPassingRun(narrowed: false, rechecking: false, passedSuitesRunFirst: true))
        #expect(ConfirmationPolicy.followsOwnPassingRun(narrowed: false, rechecking: true, passedSuitesRunFirst: true))
        // A first run against all selected tests follows no run of the mutant
        #expect(!ConfirmationPolicy.followsOwnPassingRun(narrowed: false, rechecking: false, passedSuitesRunFirst: false))
        // A narrowed run (the mutant's own tests, or the suites run first) is not a run of all tests
        #expect(!ConfirmationPolicy.followsOwnPassingRun(narrowed: true, rechecking: true, passedSuitesRunFirst: false))
        #expect(!ConfirmationPolicy.followsOwnPassingRun(narrowed: true, rechecking: false, passedSuitesRunFirst: true))
    }

    /// A failure only outside the reach is repeated in a run against all selected tests, a recheck or not, except the
    /// run of `--confirm-kills full` after a detection by narrowed tests and a mutant evaluated at launch (#559).
    @Test func aFailureOnlyOutsideTheReach() {
        #expect(ConfirmationPolicy.repeatsFailureOutsideReach(narrowed: false, confirmingAgainstAll: false, failedOnlyOutsideReach: true))
        #expect(!ConfirmationPolicy.repeatsFailureOutsideReach(narrowed: false, confirmingAgainstAll: true, failedOnlyOutsideReach: true))
        #expect(!ConfirmationPolicy.repeatsFailureOutsideReach(narrowed: true, confirmingAgainstAll: false, failedOnlyOutsideReach: true))
        #expect(!ConfirmationPolicy.repeatsFailureOutsideReach(narrowed: false, confirmingAgainstAll: false, failedOnlyOutsideReach: false))
        // Told as a failure outside the reach, except after the mutant passed the suites run first with no passing run
        // without mutants since (the caller passes that as `afterOwnPassingRun`)
        #expect(ConfirmationPolicy.tellsFailureOutsideReach(repeated: true, rechecking: false, afterOwnPassingRun: false))
        #expect(ConfirmationPolicy.tellsFailureOutsideReach(repeated: true, rechecking: true, afterOwnPassingRun: true))
        #expect(!ConfirmationPolicy.tellsFailureOutsideReach(repeated: true, rechecking: false, afterOwnPassingRun: true))
        #expect(!ConfirmationPolicy.tellsFailureOutsideReach(repeated: false, rechecking: true, afterOwnPassingRun: true))
    }

    @Test func aRunRepeatedAfterAControl() {
        func repeats(_ status: MutantStatus?, _ confirmation: KillConfirmation = .auto, controls: Bool = true, clean: Bool = true, outside: Bool = false,
                     ownRun: Bool = false) -> Bool {
            ConfirmationPolicy.repeatsAfterControl(controlsApply: controls, status: status, confirmation: confirmation, cleanAtRun: clean, failedOnlyOutsideReach: outside,
                                                   afterOwnPassingRun: ownRun)
        }
        // A detection right after a passing run without mutants is the result, with `auto`
        #expect(!repeats(.killed))
        #expect(!repeats(.killed, .all))
        // `all`: a detection that did not follow a passing run without mutants is repeated
        #expect(repeats(.killed, .all, clean: false))
        #expect(!repeats(.killed, .auto, clean: false))
        #expect(!repeats(.killed, .full, clean: false))
        // A crash, and a recheck that failed only outside the reach, whatever the mode
        #expect(repeats(.crash))
        #expect(repeats(.killed, outside: true))
        // Not where the runs without mutants do not count, and not for what was not detected
        #expect(!repeats(.crash, controls: false))
        #expect(!repeats(.killed, .all, controls: false, clean: false))
        for status: MutantStatus? in [nil, .survived, .notActivated, .runnerError] {
            #expect(!repeats(status, .all, clean: false, outside: true))
        }
        // After the mutant's own passing run of some of the tests (a recheck, or after the suites run first), in every
        // mode that confirms detections (#535); not when a passing run without mutants came in between, not where
        // those runs do not count, and not for what was not detected
        for confirmation in KillConfirmation.allCases where confirmation != .none {
            #expect(repeats(.killed, confirmation, clean: false, ownRun: true))
            #expect(repeats(.timeout, confirmation, clean: false, ownRun: true))
            #expect(!repeats(.killed, confirmation, clean: true, ownRun: true))
        }
        #expect(!repeats(.killed, .none, controls: false, clean: false, ownRun: true))
        for status: MutantStatus? in [nil, .survived, .notActivated, .runnerError] {
            #expect(!repeats(status, clean: false, ownRun: true))
        }
        // Timeout is a detection: repeated like Killed
        #expect(repeats(.timeout, .all, clean: false))
        #expect(!repeats(.timeout))
    }

    @Test func aRunWhileWorkersRanSideBySide() {
        #expect(ConfirmationPolicy.defersUntilSerial(provisional: true, beforeSerialRuns: true, status: .timeout, confirmsSerially: false))
        #expect(ConfirmationPolicy.defersUntilSerial(provisional: true, beforeSerialRuns: true, status: .killed, confirmsSerially: true))
        #expect(ConfirmationPolicy.defersUntilSerial(provisional: true, beforeSerialRuns: true, status: .crash, confirmsSerially: true))
        #expect(!ConfirmationPolicy.defersUntilSerial(provisional: true, beforeSerialRuns: true, status: .killed, confirmsSerially: false))
        #expect(!ConfirmationPolicy.defersUntilSerial(provisional: true, beforeSerialRuns: true, status: .survived, confirmsSerially: true))
        // The runs alone at the end decide: nothing is deferred again
        for status in [MutantStatus.timeout, .killed, .crash, .survived] {
            #expect(!ConfirmationPolicy.defersUntilSerial(provisional: false, beforeSerialRuns: false, status: status, confirmsSerially: true))
        }
    }

    /// #656: with one worker a Timeout is decided by one more run alone at the end too (a machine that something else
    /// loads makes a slow mutant look like a hang); the other statuses are not deferred.
    @Test func aTimeoutWithOneWorker() {
        #expect(ConfirmationPolicy.defersUntilSerial(provisional: false, beforeSerialRuns: true, status: .timeout, confirmsSerially: false))
        #expect(ConfirmationPolicy.defersUntilSerial(provisional: false, beforeSerialRuns: true, status: .timeout, confirmsSerially: true))
        for status in [MutantStatus.killed, .crash, .survived, .runnerError, .notActivated] {
            #expect(!ConfirmationPolicy.defersUntilSerial(provisional: false, beforeSerialRuns: true, status: status, confirmsSerially: true))
        }
    }
}
