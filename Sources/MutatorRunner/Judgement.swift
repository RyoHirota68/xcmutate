/// Decides the verdict for the run of one mutant (a pure function).
///
/// Rules:
/// - **No result without an activation record (`A <ID>`) is treated as a result of the mutant**. Even if tests fail or
///   time out it becomes RunnerError (subject to retry); if the tests pass it becomes NotActivated
/// - Timeout → Timeout (detected)
/// - One or more tests failed → Killed (Crash if the failure message has a crash marker)
/// - All tests passed → Survived
/// - **A run whose test count (the total including skipped tests) differs from the baseline gets no verdict** (RunnerError). Treating "all passed" as Survived
///   in a run where 0 tests or only some of the tests ran would create a false survivor. Even with failures, if the set of tests
///   that ran differs, it is unclear what is being compared, so it is not Killed. The exception is a crash: when the process dies,
///   the remaining tests do not run and the count drops, so with a crash marker it becomes Crash even if the count differs
/// - Anything else (no test ran, there is no xcresult, etc.) → RunnerError
public enum Judgement {
    public struct Result: Equatable, Sendable {
        public var status: MutantStatus
        public var killedBy: [String]
        public var detail: String?
        /// Killed only: `killedBy` does not name every test that failed (`TestSummary.failuresIncomplete`, #633).
        public var killedByIncomplete = false
    }

    /// A Killed whose summary does not name every failed test (#633): marked, and the detail says why.
    static func marked(_ result: Result, _ summary: TestSummary?) -> Result {
        guard result.status == .killed, let why = summary?.failuresIncomplete else { return result }
        var marked = result
        marked.killedByIncomplete = true
        // With no test named, the detail quotes the entry that counts the tests not named
        marked.detail = result.killedBy.isEmpty ? (result.detail.map { $0 + ": " } ?? "") + why
            : (result.detail.map { $0 + "; " } ?? "") + "not every failed test is named (\(why))"
        return marked
    }

    public static func classify(_ o: MutantObservation, baseline: BaselineEvidence?) -> Result {
        // A failing run in a shared process is recorded only after the driver has compared its test count with a run
        // without mutants and the same tests have passed again without the mutant (`SharedProcess`). With narrowed tests
        // the driver's count is that of the narrowed selection, which is what `baseline` holds too.
        if o.sharedProcess == true, !o.timedOut, o.activated, let summary = o.summary, summary.failedTests > 0,
           baseline == nil || summary.totalTestCount == baseline?.testCount {
            let detection = summary.detection
            return marked(Result(status: .killed, killedBy: detection.tests,
                                 detail: detection.quoted.map { "\($0.test) failed in a shared process" }), summary)
        }
        // A run of all selected tests (or of the suites likely to detect the mutant, `LikelyKillers`) that the driver
        // stopped at its first failing test: up to that test it is the run of those tests (the same order), so the
        // failure is the same evidence as in a run to the end. The count of tests
        // is that of the tests that ran; the other conditions of a Killed (the switch evaluated as active, the tests
        // passed without mutants on the destination since the last run that did not pass) are those of any run.
        if o.stoppedAtFirstFailure == true, !o.timedOut, o.activated, let summary = o.summary, summary.failedTests > 0 {
            let detection = summary.detection
            let ran = baseline.map { "\(summary.totalTestCount) of \($0.testCount) tests" } ?? "\(summary.totalTestCount) tests"
            return marked(Result(status: .killed, killedBy: detection.tests,
                                 detail: "\(detection.quoted?.test ?? "a test") failed; the run of \(o.selectedTests == nil ? "all selected tests" : "these suites") was stopped at its first failing test (\(ran) had run)"), summary)
        }
        // The host ended unexpectedly and the run was stopped there (`xcodebuild` would have started the host again for
        // every test that is left). No summary exists; the crash is what the log of xcodebuild said.
        if let test = o.crashedIn {
            // The log of xcodebuild names an XCTest test by class and method, which is its identifier, and a Swift
            // Testing test by its function alone or by its display name (`@Test("…")`), which is not: such a name
            // is said in the detail and not listed among the tests (`killedBy` holds identifiers, which --reuse
            // and -only-testing can use)
            let identified = Self.isTestIdentifier(test)
            var place = test.isEmpty ? (o.crashEvidence == nil ? o.limitNote.map { " (\($0))" } ?? "" : "") : identified ? " in \(test)" : " in the Swift Testing test \(test)"
            let tests = identified ? [test] : []
            // Known from a crash report, not from xcodebuild's log: the run was stopped by a limit, and the detail says so
            if let evidence = o.crashEvidence {
                place += ": " + evidence
                if o.activated, o.failedBeforeCrash != true { return Result(status: .crash, killedBy: tests, detail: "Crash: the test host ended unexpectedly\(place)") }
            }
            if o.activated, o.failedBeforeCrash == true {
                return Result(status: .killed, killedBy: tests, detail: "a test failed\(place), and the test host then ended unexpectedly; the run was stopped there")
            }
            return o.activated
                ? Result(status: .crash, killedBy: tests, detail: "Crash: the test host ended unexpectedly\(place); the run was stopped there")
                : Result(status: .runnerError, killedBy: [], detail: "the test host ended unexpectedly\(place) before the switch was evaluated as active")
        }
        var result = classify(exitStatus: o.exitStatus, timedOut: o.timedOut, summary: o.summary, activated: o.activated,
                              timeout: o.timeoutSeconds, runnerErrorPattern: o.runnerErrorPattern, baseline: baseline,
                              driver: o.driver ?? "xcodebuild")
        // A nonzero exit without a failed test: the Swift Testing tests that were running when its process ended, what
        // the run printed last and where its log is, which say more than the status (a library that calls exit(1)
        // inside the test process, for example). They do not make a verdict: a test that calls exit and a stack
        // overflow on Linux both end Swift Testing's process with status 1 and no line about a signal
        if result.status == .runnerError, o.runnerErrorPattern == nil, !o.timedOut, o.exitStatus != 0, o.summary.map({ $0.failedTests == 0 }) ?? true {
            if let open = o.unfinishedSwiftTesting, !open.isEmpty {
                // Swift Testing runs its tests side by side and the order does not say which one ended the process: all
                // of them, up to a number that keeps the detail short
                let named = open.count <= 10 ? Self.list(open) : open.prefix(10).joined(separator: ", ") + " and \(open.count - 10) more"
                result.detail = (result.detail ?? "")
                    + "; the Swift Testing process ended during \(named), without SwiftPM's line about a signal (as after exit() in the tested code, or a stack overflow on Linux)"
            }
            if let last = o.lastOutput { result.detail = (result.detail ?? "") + "; it printed last: \"\(last)\"" }
            if let log = o.logPath { result.detail = (result.detail ?? "") + "; log: \(log)" }
        }
        // Which limit stopped the run, when it was not the limit of the whole run
        if result.status == .timeout, let note = o.limitNote { result.detail = note }
        if result.status == .timeout, let line = o.crashLineBeforeLimit {
            result.detail = (result.detail ?? "") + "; before the run was stopped, its log had a line like SwiftPM's about a test process that died: \"\(line)\". "
                + "That is not taken as a Crash: the run wrote no result file, and without one such a line cannot be told from one that a test printed"
                + (o.crashHandler.map { ". The kernel hands a crashing process to \($0) (kernel.core_pattern), and the process does not end before that program has read it" } ?? "")
        }
        return result
    }

    /// `a`, `a and b`, `a, b and c`.
    static func list(_ items: [String]) -> String {
        items.count <= 1 ? items.joined() : items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }

    /// Whether a name taken from a log is the identifier of a test, `Suite/method()`.
    static func isTestIdentifier(_ name: String) -> Bool {
        name.contains("/") && name.hasSuffix("()") && !name.contains(" ") && !name.hasPrefix("\"")
    }

    /// The detail of NotActivated: the tests passed, as many as in the baseline, and no activation record was written.
    /// Every mutant that is run was reached in the baseline (the others are NotReached). What is observed is only the
    /// missing record, so the detail names the possible causes without stating one: a test whose path depends on what
    /// differs from the baseline's run (its inputs, or the tests run before it, which narrowed tests and shared
    /// processes change), or a record that was not written (the tool or the test setup).
    static let notActivatedDetail = "tests passed but the switch was never evaluated as active (no activation record), although the baseline reached this code. "
        + "Either a test's path depends on something that differs from the baseline's run (random values, the time, which tests ran before it, as with narrowed tests or a shared process) and this run did not reach the code, "
        + "or the record was not written (a fault of the tool or of the test setup)"

    public static func classify(exitStatus: Int32, timedOut: Bool, summary: TestSummary?, activated: Bool,
                                timeout: Double, logText: String) -> Result {
        classify(exitStatus: exitStatus, timedOut: timedOut, summary: summary, activated: activated, timeout: timeout,
                 runnerErrorPattern: RunnerErrorPatterns.match(in: logText), baseline: nil)
    }

    public static func classify(exitStatus: Int32, timedOut: Bool, summary: TestSummary?, activated: Bool,
                                timeout: Double, runnerErrorPattern: String?, baseline: BaselineEvidence?,
                                driver: String = "xcodebuild") -> Result {
        if timedOut {
            return activated
                ? Result(status: .timeout, killedBy: [], detail: "exceeded \(Int(timeout))s")
                : Result(status: .runnerError, killedBy: [], detail: "timed out before the switch was evaluated as active (exceeded \(Int(timeout))s)")
        }
        // Whether the same tests as in the baseline ran (compared by count)
        var sameTests = true
        var difference = ""
        // The number of skipped tests is not compared: a mutant can change a skip condition (XCTSkip), and that is the mutant's
        // effect itself (in BonMot there were 3 cases where a test that should have been skipped ran and failed = detected)
        if let summary, let baseline, summary.totalTestCount != baseline.testCount {
            sameTests = false
            difference = "\(summary.totalTestCount) tests ran, the baseline ran \(baseline.testCount)"
        }
        if exitStatus == 0, let summary, summary.failedTests == 0, summary.totalTestCount > 0 {
            guard sameTests else {
                return Result(status: .runnerError, killedBy: [], detail: "not judged: \(difference)")
            }
            return activated
                ? Result(status: .survived, killedBy: [], detail: nil)
                : Result(status: .notActivated, killedBy: [], detail: Self.notActivatedDetail)
        }
        if let summary, summary.failedTests > 0 {
            guard activated else {
                return Result(status: .runnerError, killedBy: [],
                              detail: "tests failed without the switch being activated: \(summary.failures.first?.message ?? "")")
            }
            guard sameTests || summary.hasCrash else {
                return Result(status: .runnerError, killedBy: [], detail: "not judged: tests failed, but \(difference)")
            }
            let detection = summary.detection
            return marked(Result(status: summary.hasCrash ? .crash : .killed, killedBy: detection.tests,
                                 detail: detection.quoted.map { $0.test == "?" ? $0.message : "\($0.test): \($0.message)" }), summary)
        }
        return Result(status: .runnerError, killedBy: [],
                      detail: runnerErrorPattern ?? "\(driver) exited with status \(exitStatus) and no test failures were recorded")
    }
}
