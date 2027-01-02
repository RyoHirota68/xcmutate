import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// What a run in CI needs. Annotations for GitHub, a limit on the number of mutants, a limit on the time.
@Suite("Annotations, --max-mutants, --time-limit, limits inside a run, reports")
struct LimitsAndReportingTests {
    /// Whether a run that was given more time for a host going down was stopped where its limit of `limit` seconds
    /// after the first test had been reached, read from the run's own times rather than from the clock (on a loaded
    /// Mac the loop looks at the limit late, and that later look is when the limit is taken to be reached): after the
    /// first test and the limit, and as the time given once more began, before the run ended.
    static func reachedWhereTheTimeGivenOnceMoreBegan(_ outcome: ProcessOutcome, limit: TimeInterval) -> Bool {
        guard let reached = outcome.limitReachedAt, let first = outcome.firstMarkerAfter, let after = outcome.hostEnding?.afterLimit else { return false }
        return reached > first + limit && reached + after <= outcome.duration
    }

    /// Runs each script with `/bin/sh -c` under its watch, all at the same time, each with a log of its own in
    /// `directory`, and returns the outcomes in the order of `runs`. The processes do not depend on each other, and
    /// what a test checks is how each one is watched; one after the other, their sleeps added up to seconds per test.
    static func sideBySide(_ runs: [(script: String, watch: LogWatch?)], in directory: URL) async throws -> [ProcessOutcome] {
        let numbered = runs.enumerated().map { (log: directory.appendingPathComponent("out-\($0.offset).log").path, script: $0.element.script,
                                                watch: $0.element.watch) }
        return try await concurrently(numbered, width: numbered.count) { run in
            Result { try Subprocess.run(["/bin/sh", "-c", run.script], logPath: run.log, timeout: 60, stop: .immediate, interruptedBy: nil, watch: run.watch) }
        }.map { try $0.get() }
    }

    @Test func gapHintsRespectSkippedTests() {
        var report = Self.report([(.survived, "A.swift", 1, .logicalConnector), (.notReached, "A.swift", 2, .boundary),
                                  (.killed, "A.swift", 3, .minMax)])
        report.testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: 0, unnarrowedMutants: 1,
            recheckSurvivors: true, survivedNarrowedOnly: 0, fallback: false, onlyTesting: [], matches: [])
        report.testSelection?.skipTesting = ["AppTests/OtherTests"]
        for text in [TextReport.render(report), CommentReport.render(report), XcodeReport.render(report),
                     GitHubReport.render(report, workspace: nil)] {
            #expect(text.contains("Make just one operand true"))
            #expect(text.contains("Check the test selection"))
            #expect(!text.contains("Pass unequal values"))
        }
        #expect(CommentReport.render(report).contains("docs/results.md"))
    }

    // MARK: Annotations for GitHub Actions

    @Test func undetectedMutantsBecomeWarningsOnTheirLines() {
        let report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.notReached, "App/Other.swift"), (.survived, "App/Cart.swift"),
                                               (.runnerError, "App/Cart.swift")])
        let lines = GitHubReport.render(report, workspace: nil).split(separator: "\n").map(String.init)
        // First that mutants could not be run; then Survived, then NotReached; nothing for Killed
        #expect(lines == [
            "::warning title=xcmutate%3A incomplete::1 of 4 mutants could not be run and are not in the score (RunnerError 1). The score covers only the mutants that were judged.",
            "::warning file=App/Cart.swift,line=3,col=14,title=Mutant survived%3A boundary::`>` -> `>=`: no test fails with this change. Test the exact boundary and assert on the result. Which tests execute this code was not recorded in this run (--select-tests reach records it). Key: App/Cart.swift::Cart.total()::boundary::2",
            "::warning file=App/Other.swift,line=3,col=14,title=Mutant not reached%3A boundary::`>` -> `>=`. Add a test that reaches this code. Not reached: the run without mutants ran the selected tests, and none of them executed this code. Key: App/Other.swift::Cart.total()::boundary::1",
        ])
    }

    /// Where `--select-tests reach` is not available (Linux), the reports do not suggest it, and say why nothing was recorded.
    @Test func noReachHintWhereReachIsNotAvailable() {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift")])
        report.testSelection = RunReport.TestSelection(mode: "all", fallback: false, onlyTesting: [], matches: [])
        report.testSelection?.reachUnavailable = true
        let expected = "Which tests execute this code was not recorded in this run (--select-tests reach, which records it, is not available on Linux)."
        #expect(ReproductionText.reach(report.results[0], report, markdown: false) == expected)
        #expect(ReproductionText.reach(report.results[0], report, markdown: true) == "Which tests execute this code was not recorded in this run (`--select-tests reach`, which records it, is not available on Linux).")
        #expect(GitHubReport.render(report, workspace: nil).contains(expected))
        #expect(!CommentReport.render(report).contains("(`--select-tests reach` records it)"))
        // The field is written to the JSON report and read back
        let data = try? JSONEncoder().encode(report.testSelection)
        #expect(data.flatMap { try? JSONDecoder().decode(RunReport.TestSelection.self, from: $0) }?.reachUnavailable == true)
    }

    /// GitHub resolves `file` against the checkout; the root of a run can be a directory inside it.
    @Test func pathsAreRelativeToTheWorkspace() {
        let report = ConfigJournalAndReportTests.report([(.survived, "Sources/A.swift")], root: "/work/repo/Packages/Core")
        #expect(GitHubReport.render(report, workspace: "/work/repo").hasPrefix("::warning file=Packages/Core/Sources/A.swift,line=3,"))
        // A workspace that does not hold the root: the path relative to the root, as in the other reports
        #expect(GitHubReport.render(report, workspace: "/elsewhere").hasPrefix("::warning file=Sources/A.swift,line=3,"))
        #expect(GitHubReport.render(report, workspace: "/work/repo/Packages/Core").hasPrefix("::warning file=Sources/A.swift,line=3,"))
    }

    /// A message must not be able to end the command or start another one, and a property value must not be able to
    /// add a property.
    @Test func textIsEscapedForWorkflowCommands() {
        #expect(GitHubReport.data("50% of\r\nlines") == "50%25 of%0D%0Alines")
        #expect(GitHubReport.property("a,b: c%\n") == "a%2Cb%3A c%25%0A")
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Odd, name: x.swift")])
        report.results[0].mutant.original = "a\n::error::injected"
        let line = GitHubReport.render(report, workspace: nil)
        #expect(line.split(separator: "\n").count == 1)
        #expect(line.hasPrefix("::warning file=App/Odd%2C name%3A x.swift,line=3,col=14,title="))
        #expect(!line.dropFirst(2).contains("\n"))
    }

    /// A report whose mutants are at the given places, with the given statuses and operators.
    static func report(_ entries: [(MutantStatus, String, Int, MutationOperator)]) -> RunReport {
        var report = ConfigJournalAndReportTests.report(entries.map { ($0.0, $0.1) })
        for (index, entry) in entries.enumerated() {
            report.results[index].mutant = ConfigJournalAndReportTests.mutant(index, file: entry.1, op: entry.3, line: entry.2)
        }
        return report
    }

    static func warnings(_ report: RunReport) -> [String] {
        GitHubReport.render(report, workspace: nil).split(separator: "\n").map(String.init).filter { $0.hasPrefix("::warning ") }
    }

    /// GitHub shows ten warnings per step: no more are written, and a notice says how many are missing.
    @Test func theNumberOfAnnotationsIsLimited() {
        let report = Self.report((1...14).map { (.survived, "App/Cart.swift", $0, .boundary) })
        let lines = GitHubReport.render(report, workspace: nil).split(separator: "\n").map(String.init)
        #expect(lines.filter { $0.hasPrefix("::warning ") }.count == GitHubReport.maxAnnotations)
        #expect(lines.last == "::notice title=\(ToolInfo.name)::4 more undetected mutants on 4 other lines are not shown as annotations (GitHub shows 10 per step; one per line). The Markdown and JSON reports list all 14.")
        // Nothing undetected: one notice that says so (an empty output would not tell this from a step that wrote nothing)
        #expect(GitHubReport.render(ConfigJournalAndReportTests.report([(.killed, "A.swift")]), workspace: nil) == "::notice title=\(ToolInfo.name)::No undetected mutants: 1 detected.")
        // Each kind with its count, not "1 of 2 were detected", which reads as if one had been missed
        #expect(GitHubReport.render(ConfigJournalAndReportTests.report([(.killed, "A.swift"), (.accepted, "A.swift")]), workspace: nil) == "::notice title=\(ToolInfo.name)::No undetected mutants: 1 detected, 1 accepted.")
        #expect(GitHubReport.render(ConfigJournalAndReportTests.report([(.killed, "A.swift"), (.compileError, "A.swift"), (.runnerError, "A.swift")]), workspace: nil).contains("No undetected mutants: 1 detected, 1 did not compile, 1 without a verdict (see the text or JSON report)."))
        // Exactly as many lines as GitHub shows: all of them, and no notice
        let ten = Self.report((1...GitHubReport.maxAnnotations).map { (.survived, "App/Cart.swift", $0, .boundary) })
        let all = GitHubReport.render(ten, workspace: nil).split(separator: "\n")
        #expect(all.count == GitHubReport.maxAnnotations)
        #expect(all.allSatisfy { $0.hasPrefix("::warning ") })
    }

    /// Many mutants on one line take one annotation, which says how many more the line has; the ten cover ten places.
    @Test func oneAnnotationPerLine() {
        let report = Self.report(Array(repeating: (.survived, "App/Cart.swift", 3, .boundary), count: 14))
        let lines = GitHubReport.render(report, workspace: nil).split(separator: "\n").map(String.init)
        #expect(lines == ["::warning file=App/Cart.swift,line=3,col=14,title=Mutant survived%3A boundary::`>` -> `>=`: no test fails with this change. Test the exact boundary and assert on the result. Which tests execute this code was not recorded in this run (--select-tests reach records it). 13 more undetected mutants on this line. Key: App/Cart.swift::Cart.total()::boundary::0"])
        let two = Self.report([(.survived, "App/Cart.swift", 3, .boundary), (.survived, "App/Cart.swift", 3, .boundary)])
        #expect(Self.warnings(two)[0].contains("(--select-tests reach records it). 1 more undetected mutant on this line. Key:"))
        // The same line number in another file is another place
        let files = Self.report([(.survived, "App/A.swift", 3, .boundary), (.survived, "App/B.swift", 3, .boundary)])
        #expect(Self.warnings(files).map { $0.split(separator: ",")[0] } == ["::warning file=App/A.swift", "::warning file=App/B.swift"])
        // Lines beyond the ten: the notice counts the lines and the mutants left out
        let many = Self.report((1...12).flatMap { line in [(MutantStatus.survived, "App/Cart.swift", line, MutationOperator.boundary), (.survived, "App/Cart.swift", line, .boundary)] })
        #expect(GitHubReport.render(many, workspace: nil).hasSuffix("::notice title=\(ToolInfo.name)::4 more undetected mutants on 2 other lines are not shown as annotations (GitHub shows 10 per step; one per line). The Markdown and JSON reports list all 24."))
    }

    /// Survived before NotReached, also within a line; then the operators whose survivors were less often equivalent.
    @Test func theOrderPutsTheMostUsefulFirst() {
        let report = Self.report([(.notReached, "App/A.swift", 1, .equalityFlip), (.survived, "App/A.swift", 2, .tryOptionalNil),
                                  (.notReached, "App/A.swift", 2, .equalityFlip), (.survived, "App/B.swift", 9, .boundary),
                                  (.survived, "App/B.swift", 5, .equalityFlip), (.survived, "App/B.swift", 5, .boundary)])
        // B:5 (equality-flip, no measured equivalence) before B:9 (boundary, 9.6%) before A:2 (try-optional-nil, 31%),
        // then the line that only has a NotReached mutant
        let order = Self.warnings(report).map { $0.split(separator: ",").prefix(2).joined(separator: ",") }
        #expect(order == ["::warning file=App/B.swift,line=5", "::warning file=App/B.swift,line=9", "::warning file=App/A.swift,line=2",
                          "::warning file=App/A.swift,line=1"])
        // A:2 is shown with its Survived mutant, and counts the NotReached one
        #expect(Self.warnings(report)[2].contains("title=Mutant survived%3A try-optional-nil::"))
        #expect(Self.warnings(report)[2].contains("1 more undetected mutant on this line."))
        // The order does not depend on the order in which the mutants finished
        var reversed = report
        reversed.results.reverse()
        #expect(Self.warnings(reversed) == Self.warnings(report))
        // The Markdown report lists every mutant in the same order, a line's mutants together
        let markdown = MarkdownReport.render(report)
        let rows = markdown.split(separator: "\n").filter { $0.hasPrefix("| `App/") && $0.contains("Cart.total()") }.map { String($0.split(separator: "`")[1]) }
        #expect(rows == ["App/B.swift:5:14", "App/B.swift:5:14", "App/B.swift:9:14", "App/A.swift:2:14", "App/A.swift:2:14", "App/A.swift:1:14"])
    }

    /// A run with mutants that could not be run spends one of the ten on saying so; nine lines remain.
    @Test func anIncompleteRunLeavesNineAnnotations() {
        var entries: [(MutantStatus, String, Int, MutationOperator)] = (1...12).map { (.survived, "App/Cart.swift", $0, .boundary) }
        entries.append((.runnerError, "App/Cart.swift", 20, .boundary))
        let lines = GitHubReport.render(Self.report(entries), workspace: nil).split(separator: "\n").map(String.init)
        #expect(lines[0].hasPrefix("::warning title=xcmutate%3A incomplete::"))
        #expect(lines.filter { $0.hasPrefix("::warning file=") }.count == 9)
        #expect(lines.last == "::notice title=\(ToolInfo.name)::3 more undetected mutants on 3 other lines are not shown as annotations (GitHub shows 10 per step; one per line). The Markdown and JSON reports list all 12.")
    }

    @Test func aSurvivorThatWasNotRunAgainstAllTestsSaysSoInItsAnnotation() {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift")])
        report.results[0].narrowedOnly = true
        #expect(GitHubReport.render(report, workspace: nil).contains("no test that reaches this code fails with this change (not run against all tests: --no-recheck-survivors)"))
        // The next step is to run against all tests, not to write a test for the operator
        for text in [TextReport.render(report), CommentReport.render(report), XcodeReport.render(report),
                     GitHubReport.render(report, workspace: nil)] {
            #expect(text.contains("Run again without --no-recheck-survivors before writing a test."))
        }
    }

    /// The marks of a survivor that was not run against all tests appear only for such a survivor.
    @Test func aSurvivorOfAllTestsCarriesNoMark() throws {
        var report = ConfigJournalAndReportTests.report([(.survived, "App/Cart.swift")])
        report.testSelection = RunReport.TestSelection(mode: "reach", narrowedMutants: 0, unnarrowedMutants: 1, recheckSurvivors: true, survivedNarrowedOnly: 0,
                                                       fallback: false, onlyTesting: [], matches: [])
        #expect(!TextReport.render(report).contains("not run against all tests"))
        #expect(!String(decoding: try JSONEncoder().encode(StrykerReport(report: report)), as: UTF8.self).contains("not run against all tests"))
        #expect(!GitHubReport.render(report, workspace: nil).contains("not run against all tests"))
    }

    // MARK: Test hosts started by the tool

    /// When a host that the tool started ends because XCTest refuses activities, the warning names that cause.
    @Test func theCauseOfAHostThatRefusesActivitiesIsNamed() {
        let output = "Test Case '-[AppTests.FlowTests testSteps]' started.\nXCTest/XCTContext_SwiftExtensions.swift:34: Fatal error: XCTContext.runActivity(named:block:) failed because activities are disallowed in the current configuration.\n"
        #expect(SharedProcess.knownCause(inHostOutput: output)?.contains("XCTContext.runActivity") == true)
        #expect(SharedProcess.knownCause(inHostOutput: "Test Case '-[AppTests.FlowTests testSteps]' started.\n") == nil)
        // The driver sets up what XCTest asks for, through names that are not public: they are looked up, not linked
        #expect(SharedProcessDriverSource.source.contains("NSClassFromString(\"XCTestConfiguration\")"))
        #expect(SharedProcessDriverSource.source.contains("NOTE activities:"))
    }

    // MARK: Limits inside one run under xcodebuild

    /// A host that does not get to its first test is stopped after a multiple of what the baseline needed to get
    /// there, not after the limit of a whole run; once the tests have started, the allowance for starting is not
    /// added to that of the tests.
    @Test func aRunIsLimitedUntilTheTestsStartAndFromThere() {
        // Baseline: 45 s in all, 20 s until the first test, the suite of the mutant takes 0.5 s
        let policy = TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: ["T/A": 0.5, "T/B": 19.5], factor: 3, constant: 30, startupSeconds: 20)
        #expect(policy.timeout(for: nil) == 165)
        #expect(policy.watch(for: nil) == LogWatch(startupLimit: 90, afterStart: 105, stopAtCrash: true))
        // Narrowed: (25 + 0.5) × 3 + 30 = 106.5 for the whole run; 46.5 s once the tests have started
        #expect(policy.timeout(for: ["T/A"]) == 106.5)
        #expect(policy.watch(for: ["T/A"]) == LogWatch(startupLimit: 90, afterStart: 46.5, stopAtCrash: true))
        // One test may take three times the slowest test of the baseline plus the constant, and not more than the rest
        let timed = TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: ["T/A": 0.5, "T/B": 19.5], factor: 3, constant: 30, startupSeconds: 20, longestTestSeconds: 2)
        // … where that is at most half of what the run has after its start (a run that this limit stops is repeated
        // once, and two waits must not be longer than the one there would be without the limit)
        #expect(timed.watch(for: nil)?.stallLimit == 36)
        #expect(timed.watch(for: ["T/A"])?.stallLimit == nil)
        let slow = TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: ["T/A": 0.5, "T/B": 19.5], factor: 3, constant: 30, startupSeconds: 20, longestTestSeconds: 15)
        #expect(slow.watch(for: nil)?.stallLimit == nil)
        #expect(TimeoutPolicy.longestTest(inLog: """
        Test Case '-[AppTests.A testOne]' passed (0.253 seconds).
        \u{2714} Test two() passed after 1.5 seconds.
        \u{2714} Test run with 2 tests passed after 9.0 seconds.
        Test Case '-[AppTests.A testThree]' failed (7.000 seconds).
        """) == 1.5)
        #expect(TimeoutPolicy.longestTest(inLog: "nothing") == nil)
        // A baseline that does not show when tests start: the limit of the whole run and the stop at the first
        // crash (which needs nothing from the baseline), and the run says that the other limits are not in use
        let blind = TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: nil, factor: 3, constant: 30)
        #expect(blind.watch(for: nil) == LogWatch(stopAtCrash: true))
        #expect(blind.limitsNotInUse?.contains("not in use") == true)
        #expect(TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: nil, factor: 3, constant: 30, startupSeconds: 45).watch(for: nil) == LogWatch(stopAtCrash: true))
        #expect(policy.limitsNotInUse == nil)
    }

    /// With `--select-tests reach` the test process of the baseline writes the
    /// lines of its tests into the trace file, not into the log of xcodebuild: no limit inside a run was in use on
    /// the app. The trace file is watched too; if neither shows the tests, the times come from the result bundle;
    /// and a crash is stopped at without any of them.
    @Test func theLimitsDoNotDependOnTheBaselineLogShowingItsTests() async throws {
        // From the result bundle: 45 s of baseline, 20 s of them in tests (the longest suite 19.5 s)
        let fromResults = TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: ["T/A": 0.5, "T/B": 19.5], factor: 3, constant: 30)
        #expect(fromResults.startupSeconds == 25)
        #expect(fromResults.longestTestSeconds == 19.5)
        #expect(fromResults.limitsNotInUse == nil)
        #expect(fromResults.watch(for: nil)?.startupLimit == 105)

        try await withTemporaryDirectory { directory in
            // The lines of the tests go to another file, as they do in the baseline (one for each run: they run side by side)
            let unseenTrace = directory.appendingPathComponent("unseen.trace").path
            let trace = directory.appendingPathComponent("baseline.trace").path
            func script(_ trace: String) -> String {
                "echo launching; sleep 1; echo \"Test Case '-[AppTests.FormTests testSave]' started.\" >> '\(trace)'; sleep 2; echo \"Test Case '-[AppTests.FormTests testSave]' passed (2.000 seconds).\" >> '\(trace)'; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\" >> '\(trace)'; sleep 1"
            }
            // No time from the baseline at all: the first restart still stops the run
            let crash = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; sleep 1; echo \"Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\"; sleep 30"
            let outcomes = try await Self.sideBySide([
                (script(unseenTrace), LogWatch(stallLimit: .infinity)),
                (script(trace), LogWatch(stallLimit: .infinity, alsoWatch: [trace])),
                (crash, TimeoutPolicy.make(baselineSeconds: 45, suiteSeconds: nil, factor: 3, constant: 30).watch(for: nil)),
            ], in: directory)
            let (unseen, seen, crashed) = (outcomes[0], outcomes[1], outcomes[2])
            #expect(unseen.firstMarkerAfter == nil)
            #expect((seen.firstMarkerAfter ?? 0) >= 0.9)
            #expect((seen.firstMarkerAfter ?? 99) < 3)
            #expect((seen.longestQuiet ?? 0) >= 1.5)
            #expect(TimeoutPolicy.longestTest(inLog: try String(contentsOfFile: trace, encoding: .utf8)) == 2)

            #expect(crashed.watchLimit == "crash")
            #expect(crashed.crashedIn == "FormTests/testSave()")
            #expect(crashed.duration < 10)
        }
    }

    /// A result bundle lists the host that ended unexpectedly as a failure of
    /// its own ("<host> (<pid>) encountered an error"): it was named among the tests that detected the mutant. And
    /// after a crash, where xcodebuild starts the host again, a test of a later suite that then failed was named
    /// as the test of the Crash.
    @Test func aDetectionNamesOnlyTestsAndACrashOnlyTheTestsThatCrashed() {
        let host = TestSummary.Failure(test: "Host (4711) encountered an error", message: "Crash: Host (4711) at Form.save()")
        let crashed = TestSummary.Failure(test: "FormTests/testSave()", message: "Crash: Host (4711) at Form.save()")
        let later = TestSummary.Failure(test: "ZListTests/testCount()", message: "XCTAssertEqual failed: (\"0\") is not equal to (\"2\")")
        #expect(!host.namesATest)
        #expect(crashed.namesATest && later.namesATest)
        #expect(TestSummary.Failure(test: "topLevelTest()", message: "x").namesATest)

        func judge(_ failures: [TestSummary.Failure]) -> Judgement.Result {
            let summary = TestSummary(result: "Failed", totalTestCount: 5, passedTests: 5 - failures.count, failedTests: failures.count, skippedTests: 0,
                                      expectedFailures: 0, failures: failures)
            return Judgement.classify(exitStatus: 65, timedOut: false, summary: summary, activated: true, timeout: 60, runnerErrorPattern: nil, baseline: nil)
        }
        // The later suite's assertion comes first in the bundle: the Crash still names the test that crashed
        let both = judge([later, host, crashed])
        #expect(both.status == .crash)
        #expect(both.killedBy == ["FormTests/testSave()"])
        #expect(both.detail?.hasPrefix("FormTests/testSave(): Crash") == true)
        // Only the host's entry: a Crash that names no test
        let hostOnly = judge([host, later])
        #expect(hostOnly.status == .crash)
        #expect(hostOnly.killedBy.isEmpty)
        #expect(hostOnly.detail?.contains("encountered an error") == true)
        // Without a crash every failing test is named, as before
        let plain = judge([later])
        #expect(plain.status == .killed)
        #expect(plain.killedBy == ["ZListTests/testCount()"])
    }

    /// xcodebuild writes the line it writes after a crash also when it ends a test that went past the execution time
    /// allowance of a test plan (#598). The lines are those of Xcode 27.2 (the same strings are in Xcode 26.6).
    static let xctestAllowance = "Test Case '-[AppTests.FormTests testSave]' exceeded execution time allowance of 1 minute. The test may have hung; check Xcode's test report for additional diagnostics. If the test requires additional time, use -[XCTestCase executionTimeAllowance] or one of xcodebuild's command-line overrides."
    static let swiftTestingAllowance = "\u{2718} Test save() recorded an issue at FormTests.swift:12:6: Time limit was exceeded: 60.000 seconds"

    @Test func aTestThatWentPastTheAllowanceIsToldFromACrash() {
        let start = "Test Case '-[AppTests.FormTests testSave]' started.\n"
        let exceeded = LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\n\n*** If you believe this error represents a bug, …\n")
        #expect(exceeded?.test == "FormTests/testSave()")
        #expect(exceeded?.line == Self.xctestAllowance)
        let swiftTesting = LogWatch.allowanceExceeded(in: "\u{25C7} Test run started.\n\u{25C7} Test save() started.\n\u{200B}" + Self.swiftTestingAllowance + "\n")
        #expect(swiftTesting?.test == "save()")
        #expect(swiftTesting?.line == Self.swiftTestingAllowance)
        // A test that started after the line: the host went on, and what restarted it is not that line
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\nTest Case '-[AppTests.FormTests testLoad]' started.\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\nTest Suite 'ListTests' started at 2026-12-29 01:20:43.527.\n") == nil)
        // A test that had not started, or had ended, before the line
        #expect(LogWatch.allowanceExceeded(in: Self.xctestAllowance + "\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n\u{2714} Test save() passed after 0.001 seconds.\n" + Self.swiftTestingAllowance + "\n") == nil)
        // The form for a process paused in the debugger does not stop the test; a failed assertion and another issue are not the allowance
        #expect(LogWatch.allowanceExceeded(in: start + "Test Case '-[AppTests.FormTests testSave]' exceeded execution time allowance of 60, however enforcement is disabled due to the process having been paused in the debugger.\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: start + "Form.swift:3: error: -[AppTests.FormTests testSave] : XCTAssertEqual failed\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n\u{2718} Test save() recorded an issue at FormTests.swift:3:5: Expectation failed: 1 == 2\n") == nil)
        // The test ended after the line: the allowance did not end the host
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n\u{2718} Test save() failed after 60.001 seconds with 1 issue.\n") == nil)
        // Another test that ends after the line (Swift Testing runs tests side by side, and xcodebuild takes time to end the host)
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n\u{25C7} Test load() started.\n" + Self.swiftTestingAllowance + "\n\u{2714} Test load() passed after 60.002 seconds.\n")?.test == "save()")
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\nTest Case '-[AppTests.FormTests testLoad]' passed (0.001 seconds).\n")?.test == "FormTests/testSave()")
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\nTest Case '-[AppTests.FormTests testSave]' failed (60.003 seconds).\n") == nil)
        // Another test records an issue after the line: not an end, still the allowance; a suite that starts is
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n\u{25C7} Test load() started.\n" + Self.swiftTestingAllowance + "\n\u{2718} Test load() recorded an issue at FormTests.swift:3:5: Expectation failed: 1 == 2\n")?.test == "save()")
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n\u{25C7} Suite ListTests started.\n") == nil)
        // The line of the allowance is not a failed assertion of the test (a restart that stays a crash is not Killed by it)
        #expect(!LogWatch.failed("save()", in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n"))
        #expect(!LogWatch.failed("FormTests/testSave()", in: start + Self.xctestAllowance + "\n<unknown>:0: error: -[AppTests.FormTests testSave] : Test exceeded execution time allowance of 1 minute\n"))
        #expect(LogWatch.failed("save()", in: "\u{25C7} Test save() started.\n\u{2718} Test save() recorded an issue at FormTests.swift:3:5: Expectation failed: 1 == 2\n"))
        // Another case of a parameterized test that starts after the line is not another test
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save(i:) started.\n\u{25C7} Test case passing 1 argument i \u{2192} 1 to save(i:) started.\n\u{2718} Test save(i:) recorded an issue with 1 argument i \u{2192} 1 at F.swift:3:5: Time limit was exceeded: 60.000 seconds\n\u{25C7} Test case passing 1 argument i \u{2192} 2 to save(i:) started.\n")?.test == "save(i:)")
        // A test whose name begins like those lines is a test that started
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n\u{25C7} Test runLoad() started.\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n\u{25C7} Test caseInsensitiveSearch() started.\n") == nil)
        // A process went down after the test started, before or after the line: a crash
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n\u{25C7} Test load() started.\n" + Self.swiftTestingAllowance + "\nApp/Form.swift:9: Fatal error: Index out of range\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: start + "App/Form.swift:9: Fatal error: Index out of range\n" + Self.xctestAllowance + "\n") == nil)
        // Lines that are neither come between the line and a test that starts, as xcodebuild writes them
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\n*** If you believe this error represents a bug, …\nTest Case '-[AppTests.FormTests testLoad]' started.\n") == nil)
        // Also before the test started: the log does not say which process went down, nor when
        #expect(LogWatch.allowanceExceeded(in: "App/Form.swift:9: Fatal error: Index out of range\n" + start + Self.xctestAllowance + "\n") == nil)
        // The test that went past the allowance passes after the line, or XCTest writes another line of it
        #expect(LogWatch.allowanceExceeded(in: "\u{25C7} Test save() started.\n" + Self.swiftTestingAllowance + "\n\u{2714} Test save() passed after 60.001 seconds.\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: start + Self.xctestAllowance + "\nTest Case '-[AppTests.FormTests testSave]' measured [Time, seconds] average: 1.000\n") == nil)
        // A line of the allowance that names no test, or a test that had not started, is passed over for a later one
        #expect(LogWatch.allowanceExceeded(in: "Test Case '-[FormTests]' started.\nTest Case '-[FormTests]' exceeded execution time allowance of 1 minute.\n") == nil)
        #expect(LogWatch.allowanceExceeded(in: start + "Test Case '-[AppTests.FormTests testLoad]' exceeded execution time allowance of 1 minute.\n" + Self.xctestAllowance + "\n")?.test == "FormTests/testSave()")
        #expect(LogWatch.allowanceExceeded(in: start + "Test Case '-[FormTests]' exceeded execution time allowance of 1 minute.\n" + Self.xctestAllowance + "\n")?.test == "FormTests/testSave()")
        // Only Swift Testing's issue of the time limit, with its prefix
        #expect(!LogWatch.isAllowanceLine("Note: Time limit was exceeded: 60.000 seconds"))
        #expect(!LogWatch.isAllowanceLine("Note: save() recorded an issue: Time limit was exceeded: 60.000 seconds"))
        #expect(!LogWatch.isAllowanceLine("\u{2718} Test save() failed after 60.0 seconds: Time limit was exceeded: 60.000 seconds"))
        // That the run went on after a line of a host going down: also the issue that the test harness records
        #expect(LogWatch.mentionsAllowanceExceeded(Self.xctestAllowance))
        #expect(LogWatch.mentionsAllowanceExceeded(Self.swiftTestingAllowance))
        #expect(LogWatch.mentionsAllowanceExceeded("<unknown>:0: error: -[AppTests.FormTests testSave] : Test exceeded execution time allowance of 1 minute"))
        #expect(!LogWatch.mentionsAllowanceExceeded("Test Case '-[AppTests.FormTests testSave]' exceeded execution time allowance of 60, however enforcement is disabled due to the process having been paused in the debugger."))
        #expect(!LogWatch.mentionsAllowanceExceeded("Form.swift:3: error: -[AppTests.FormTests testSave] : XCTAssertEqual failed"))
    }

    @Test func aRestartAfterATestWentPastTheAllowanceStopsTheRunInThatTest() async throws {
        try await withTemporaryDirectory { directory in
            let restart = "echo \"Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\"; "
            let xctest = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; sleep 1; echo \"\(Self.xctestAllowance)\"; " + restart
                + "echo \"Test Case '-[AppTests.FormTests testZ]' started.\"; sleep 30"
            let swiftTesting = "echo '\u{25C7} Test save() started.'; sleep 1; echo '\(Self.swiftTestingAllowance)'; " + restart + "sleep 30"
            // A test started after the line: the restart is a crash, as before
            let wentOn = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; echo \"\(Self.xctestAllowance)\"; "
                + "echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; sleep 1; " + restart + "sleep 30"
            // The test had failed an assertion before it went past the allowance: a crash after a failure, as before
            let failedFirst = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; echo \"Form.swift:3: error: -[AppTests.FormTests testSave] : XCTAssertEqual failed\"; "
                + "echo \"\(Self.xctestAllowance)\"; " + restart + "sleep 30"
            // A byte that is not UTF-8 earlier in the log
            let notUTF8 = "printf '\\377\\n'; " + xctest
            // Swift Testing: an expectation that failed before the line (with the zero-width space that Swift Testing
            // can put before a line), and one that fails only after it, when the hung test goes on after its cancellation
            let swiftFailedFirst = "echo '\u{25C7} Test save() started.'; echo '\u{200B}\u{2718} Test save() recorded an issue at FormTests.swift:3:5: Expectation failed: 1 == 2'; "
                + "echo '\(Self.swiftTestingAllowance)'; " + restart + "sleep 30"
            let swiftFailedAfter = "echo '\u{25C7} Test save() started.'; echo '\(Self.swiftTestingAllowance)'; "
                + "echo '\u{2718} Test save() recorded an issue at FormTests.swift:3:5: Expectation failed: 1 == 2'; " + restart + "sleep 30"
            let watch = LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 30, stopAtCrash: true)
            let outcomes = try await Self.sideBySide([(xctest, watch), (swiftTesting, watch), (wentOn, watch), (failedFirst, watch), (notUTF8, watch),
                                                      (swiftFailedFirst, watch), (swiftFailedAfter, watch)], in: directory)
            #expect(outcomes[5].watchLimit == "crash")
            #expect(outcomes[5].crashedIn == "save()")
            #expect(outcomes[5].failedBeforeCrash == true)
            #expect(outcomes[6].watchLimit == "allowance")
            #expect(outcomes[6].runningAtStop == ["save()"])
            #expect(outcomes[3].watchLimit == "crash")
            #expect(outcomes[3].crashedIn == "FormTests/testSave()")
            #expect(outcomes[3].failedBeforeCrash == true)
            #expect(outcomes[4].watchLimit == "allowance")
            #expect(outcomes[4].runningAtStop == ["FormTests/testSave()"])
            #expect(outcomes[0].watchLimit == "allowance")
            #expect(outcomes[0].timedOut)
            #expect(outcomes[0].crashedIn == nil)
            #expect(outcomes[0].runningAtStop == ["FormTests/testSave()"])
            #expect(outcomes[0].allowanceLine?.hasPrefix("Test Case '-[AppTests.FormTests testSave]' exceeded execution time allowance") == true)
            #expect(outcomes[0].duration < 10)
            #expect(outcomes[1].watchLimit == "allowance")
            #expect(outcomes[1].runningAtStop == ["save()"])
            #expect(outcomes[1].allowanceLine == Self.swiftTestingAllowance)
            #expect(outcomes[2].watchLimit == "crash")
            #expect(outcomes[2].crashedIn == "FormTests/testLoad()")
            #expect(outcomes[2].allowanceLine == nil)
        }
    }

    /// A Crash that was stopped at the first crash named the Swift Testing test
    /// by what the log holds, its display name; that is not an identifier and is said in the detail only.
    @Test func aCrashStoppedInASwiftTestingTestDoesNotListItsDisplayName() {
        let log = "\u{25C7} Test \"saves the form\" started.\nRestarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\n"
        #expect(LogWatch.runningTests(in: log) == ["\"saves the form\""])
        var observation = MutantObservation(key: "k", id: 0, attempt: 1, exitStatus: 65, timedOut: true, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 5, timeoutSeconds: 60)
        observation.crashedIn = "\"saves the form\""
        let named = Judgement.classify(observation, baseline: nil)
        #expect(named.status == .crash)
        #expect(named.killedBy.isEmpty)
        #expect(named.detail?.contains("in the Swift Testing test \"saves the form\"") == true)
        observation.crashedIn = "save()"
        #expect(Judgement.classify(observation, baseline: nil).killedBy.isEmpty)
        observation.crashedIn = "FormTests/testSave()"
        let xctest = Judgement.classify(observation, baseline: nil)
        #expect(xctest.killedBy == ["FormTests/testSave()"])
        #expect(xctest.detail?.contains("in FormTests/testSave();") == true)
    }

    /// A simulator on which a system dialog stopped the tests was given up after seven
    /// mutants; the 41 that were left were RunnerError, the score read 100 %, the exit code was 0 and the Markdown
    /// report did not show them. Every report says beside its score that mutants could not be run.
    @Test func aReportWithMutantsThatCouldNotBeRunDoesNotLookComplete() throws {
        let report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.runnerError, "App/Cart.swift"), (.runnerError, "App/Cart.swift")])
        #expect(report.reachedScore == 1)
        let note = try #require(report.notRunNote)
        #expect(note.hasPrefix("2 of 3 mutants could not be run and are not in the score (RunnerError 2)"))
        #expect(TextReport.render(report).contains("  INCOMPLETE: 2 of 3 mutants could not be run"))
        let markdown = MarkdownReport.render(report)
        #expect(markdown.contains("> **Incomplete**: 2 of 3 mutants could not be run"))
        #expect(markdown.contains("### Not evaluated"))
        #expect(markdown.components(separatedBy: "| RunnerError |").count == 3)
        #expect(try HTMLReport.render(report).contains("INCOMPLETE: 2 of 3 mutants could not be run"))
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any])
        #expect(json["unevaluatedCount"] as? Int == 2)
        #expect(AgentReport(report: report).unevaluatedCount == 2)
        #expect(ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")]).notRunNote == nil)

        let message = MutantExecutor.droppedMessage(who: "The destination", destination: "platform=iOS Simulator,id=X", attempts: 3,
                                                    notPassed: ["run 1: no result after 95 s (the tests did not finish, or the test process ended); running when it ended: ScanTests/testOpen()"],
                                                    logs: ["/work/logs/between-w0-7.log"], screenshot: "/work/logs/worker-0-dropped-screen.png", isSimulator: true)
        #expect(message.contains("running when it ended: ScanTests/testOpen()"))
        #expect(message.contains("Logs: /work/logs/between-w0-7.log."))
        #expect(message.contains("The simulator's screen at that moment: /work/logs/worker-0-dropped-screen.png."))
        #expect(message.contains("simctl privacy"))
    }

    /// The crash report of a host is written seconds after the process has ended;
    /// what is kept for a process that failed names the exception and the first frames of the thread that crashed.
    @Test func aCrashReportIsDescribedByItsExceptionAndFirstFrames() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("Host-2026-01-01-000000.ips")
            let body: [String: Any] = ["exception": ["type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"], "faultingThread": 1,
                                       "usedImages": [["name": "CoreData"], ["name": "HostTests"]],
                                       "threads": [["frames": [["symbol": "mach_msg", "imageIndex": 0]]],
                                                   ["frames": [["symbol": "objc_release", "imageIndex": 0], ["symbol": "StoreTests.tearDown()", "imageIndex": 1]]]]]
            let text = "{\"app_name\":\"Host\"}\n" + String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            try text.write(to: file, atomically: true, encoding: .utf8)
            #expect(SharedProcess.describeCrashReport(atPath: file.path) == "EXC_BAD_ACCESS (SIGSEGV); thread that crashed: objc_release (CoreData) < StoreTests.tearDown() (HostTests)")
            #expect(SharedProcess.describeCrashReport(atPath: directory.appendingPathComponent("none.ips").path) == nil)
        }
    }

    /// Once, on a busy Mac, a mutant that calls `fatalError` was a Timeout: xcodebuild
    /// had not written that it starts the host again when the limit after the first test stopped the run. A crash
    /// report of the host, on this simulator, written during the run makes such a run a crash.
    @Test func aRunStoppedByALimitIsACrashWhenTheHostLeftACrashReport() throws {
        try withTemporaryDirectory { directory in
            func report(_ name: String, bundle: String, device: String) throws {
                let body = "{\"procPath\":\"\\/Users\\/USER\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/\(device)\\/data\\/App.app\\/App\",\"exception\":{\"type\":\"EXC_BREAKPOINT\",\"signal\":\"SIGTRAP\"}}"
                try ("{\"app_name\":\"App\",\"bundleID\":\"\(bundle)\"}\n" + body).write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            try report("App-1.ips", bundle: "dev.example.App", device: "AAAA-1111")
            try report("App-2.ips", bundle: "dev.example.App", device: "BBBB-2222")
            try report("Other-1.ips", bundle: "dev.example.Other", device: "AAAA-1111")
            let start = Date().addingTimeInterval(-5)
            let found = SharedProcess.crashReports(bundleIdentifiers: ["dev.example.App"], since: start, device: "aaaa-1111", in: directory)
            #expect(found.map { URL(fileURLWithPath: $0).lastPathComponent } == ["App-1.ips"])
            #expect(SharedProcess.crashReports(bundleIdentifiers: ["dev.example.App"], since: start, in: directory).count == 2)
            #expect(SharedProcess.crashReports(bundleIdentifiers: ["dev.example.App"], since: Date().addingTimeInterval(60), in: directory).isEmpty)
            #expect(SharedProcess.crashReports(bundleIdentifiers: [], since: start, in: directory).isEmpty)
        }
        var observation = MutantObservation(key: "k", id: 0, attempt: 1, exitStatus: -1, timedOut: false, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 36, timeoutSeconds: 31)
        observation.crashedIn = "FormTests/testSave()"
        observation.crashEvidence = "a crash report of the host was written during the run: /reports/App-1.ips (EXC_BREAKPOINT (SIGTRAP))"
        let judged = Judgement.classify(observation, baseline: nil)
        #expect(judged.status == .crash)
        #expect(judged.killedBy == ["FormTests/testSave()"])
        #expect(judged.detail == "Crash: the test host ended unexpectedly in FormTests/testSave(): a crash report of the host was written during the run: /reports/App-1.ips (EXC_BREAKPOINT (SIGTRAP))")
    }

    /// `simctl launch` does not say how an app ended; the simulator's log does.
    @Test func simulatorExitLookupExplainsMissingEvidence() {
        let device = UUID().uuidString
        let command = "command:\n  simctl\n  launch\n  \(device)\n\n"
        let launch = command + "  driver: started in process 42\n"
        let now = Date()
        func skipped(_ text: String, _ start: Date?) -> String {
            SharedProcess.exitDiagnostic(launch: text, started: start) { _, _, _ in
                Issue.record("unexpected log lookup")
                return nil
            }.record
        }
        #expect(skipped(command, now).contains("no driver PID"))
        #expect(skipped("command:\n  /usr/bin/xcrun\n  simctl\n  launch\n\n" + device, now).contains("no simulator ID"))
        // A host on the Mac: nothing to look up and nothing to say
        let mac = SharedProcess.exitDiagnostic(launch: "command:\n  /tmp/Host\n\n  driver: started in process 42\n", started: now) { _, _, _ in
            Issue.record("unexpected log lookup")
            return nil
        }
        #expect(mac.record.isEmpty && mac.note.isEmpty)
        #expect(skipped(launch, nil).contains("missing launch timestamp"))
        let failed = SharedProcess.exitDiagnostic(launch: launch, started: now) { _, _, _ in nil }
        #expect(failed.record.contains("failed for process 42"))
        let empty = SharedProcess.exitDiagnostic(launch: launch, started: now) { _, _, _ in [] }
        #expect(empty.record.contains("no matching lines"))
        let found = SharedProcess.exitDiagnostic(launch: launch, started: now) { id, pid, seconds in
            #expect(id == device)
            #expect(pid == 42)
            #expect(seconds >= 20)
            return ["exit detail"]
        }
        #expect(found.note.contains("exit detail"))
    }

    @Test func theEndOfAProcessIsReadFromTheSimulatorsLog() {
        let log = """
        2026-11-24 01:02:03.456 Df SpringBoard[501:1a2b] [com.apple.runningboard:process] [app<dev.example.App(AAAA)>:4711] termination reported by launchd (2, 11, 11)
        2026-11-24 01:02:03.460 Df runningboardd[502:1a2c] [com.apple.runningboard:process] [app<dev.example.App(AAAA)>:4711] exited with context: <RBSProcessExitContext| specific, status:<RBSProcessExitStatus| domain:signal(2) code:SIGSEGV(11)>>
        2026-11-24 01:02:04.000 Df runningboardd[502:1a2c] [app<dev.example.Other(AAAA)>:4712] exited with context: <RBSProcessExitContext| voluntary>
        """
        let lines = SharedProcess.exitLines(inLog: log, processID: 4711)
        #expect(lines.count == 2)
        #expect(SharedProcess.exitReason(in: lines) == "domain:signal(2) code:SIGSEGV(11)")
        #expect(SharedProcess.exitLines(inLog: log, processID: 1).isEmpty)
        #expect(SharedProcess.exitReason(in: []) == nil)
    }

    /// `--select-tests impact`: the suites of the files changed since the map was made, and when all tests run instead.
    @Test func anImpactMapChoosesTheSuitesOfChangedFiles() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false,
                            suites: ["AppTests/CartTests", "AppTests/PriceTests", "AppTests/LaunchTests"],
                            files: ["App/Cart.swift": ["AppTests/CartTests"], "App/Price.swift": ["AppTests/CartTests", "AppTests/PriceTests"],
                                    "App/Launch.swift": [ImpactMap.everything], "App/Empty.swift": []])
        let sources: [String: String] = [
            "AppTests/CartTests.swift": "import XCTest\nfinal class CartTests: XCTestCase { func testTotal() {} }",
            "AppTests/NewTests.swift": "import XCTest\nfinal class NewTests: XCTestCase { func testNew() {} }",
            "AppTests/Helpers.swift": "func makeCart() -> Int { 1 }",
            "AppTests/Free.swift": "import Testing\n@Test func free() {}",
        ]
        func select(_ files: [String]) -> ImpactMap.Selection { map.selection(changed: files, source: { sources[$0] }, testTargets: ["AppTests"]) }
        #expect(select(["App/Price.swift"]) == .suites(["AppTests/CartTests", "AppTests/PriceTests"], newSuites: []))
        // Documentation and CI settings do not count; a changed test file adds its suites, a new one too
        #expect(select(["App/Cart.swift", "README.md", ".github/workflows/ci.yml", "AppTests/CartTests.swift", "AppTests/NewTests.swift"])
                == .suites(["AppTests/CartTests", "AppTests/NewTests"], newSuites: ["NewTests"]))
        // A file without a reached switch: no suite (its mutants are NotReached among the selected tests)
        #expect(select(["App/Empty.swift"]) == .suites([], newSuites: []))
        // Everything else runs the whole selection, with the reason
        for (file, reason) in [("App/Launch.swift", "outside the tests"), ("App/New.swift", "not in the map"), ("App/Assets.xcassets/Contents.json", "not a Swift file"),
                               ("AppTests/Helpers.swift", "declares no tests"), ("AppTests/Free.swift", "outside a type")] {
            guard case let .all(reasons) = select(["App/Cart.swift", file]) else {
                Issue.record("\(file) did not run the whole selection")
                continue
            }
            #expect(reasons.count == 1 && reasons[0].contains(reason), "\(reasons)")
        }
    }

    /// `--select-tests impact`: a suite the map does not know is selected only when its identifier is certain; otherwise
    /// the whole selection runs, even when another changed file already chose suites (#659).
    @Test func anImpactMapSelectsANewSuiteOnlyByAnIdentifierThatNamesIt() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false,
                            suites: ["AppTests/CartTests", "AppTests/PriceTests", "AppTests/MemoryStoreTests", "WidgetTests/Formatting", "AppUITests/LoginTests",
                                     "AppTests/Wrapped", "AppTests/ShapeTests", "AppTests/SquareTests", "OtherTests/Square2"],
                            files: ["App/Cart.swift": ["AppTests/CartTests"]], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/CartTests.swift": "import XCTest\nclass CartTests: XCTestCase { func testTotal() {} }",
            "AppTests/Discounts.swift": "import Testing\n@Suite struct Discounts {\n    @Test func boundary() { #expect(true) }\n}",
            "AppTests/Rounding.swift": "import Testing\nstruct Rounding {\n    @Test func half() { #expect(true) }\n}",
            // Helpers beside a known suite: a struct conforming to a protocol, a type named like a suite without tests,
            // a class conforming to a protocol, one of a framework, and a direct XCTestCase subclass without tests
            "AppTests/PriceTests.swift": "import XCTest\nfinal class PriceTests: XCTestCase { func testTotal() {} }\nstruct MockStore: Storing {}\nstruct FixtureTests {}\n"
                + "final class FakeController: UIViewController {}\nfinal class Spy: Equatable {}\nfinal class MockAPI: @unchecked Sendable {}",
            // A class conforming to a protocol of the test files; a class inheriting from a class of the app
            "AppTests/ClockTests.swift": "import XCTest\nprotocol Clock {}\nfinal class FakeClock: Clock {}\nfinal class ClockTests: XCTestCase { func testTick() {} }",
            "AppTests/CartServiceTests.swift": "import XCTest\nfinal class FakeCartService: CartService {}\nfinal class CartServiceTests: XCTestCase { func testA() {} }",
            // A subclass through a type alias of a generic base
            "AppTests/AliasBase.swift": "import XCTest\nclass AliasBase<S>: XCTestCase { func testEviction() {} }",
            "AppTests/MemoryAlias.swift": "import XCTest\ntypealias MemoryBase = AliasBase<Int>\nfinal class MemoryAliasTests: MemoryBase {}",
            "AppTests/Nested.swift": "import Testing\n@Suite struct Outer {\n    @Suite struct Inner { @Test func a() {} }\n}",
            "AppTests/Qualified.swift": "import Testing\nextension Outer.Inner { @Test func b() {} }",
            "AppTests/SpecialCartTests.swift": "import XCTest\nfinal class SpecialCartTests: CartTests {}\nfinal class Other: XCTestCase { func testOther() {} }",
            // A chain across files: C inherits from B, B from A, and only A holds tests
            "AppTests/A.swift": "import XCTest\nclass ATests: XCTestCase { func testA() {} }\nclass BTests: ATests {}",
            "AppTests/C.swift": "import XCTest\nfinal class CTests: BTests {}\nfinal class More: XCTestCase { func testMore() {} }\nfinal class Spec: QuickSpec {}",
            // A class whose superclass is not in the test files and not known to hold no tests (a module of test helpers,
            // a package, Objective-C), directly or through a class of the test files
            "AppTests/Conformance.swift": "import XCTest\nfinal class NewTests: XCTestCase { func testA() {} }\nfinal class StoreConformance: AbstractConformance {}",
            "AppTests/Middle.swift": "import XCTest\nclass Middle: AbstractConformance {}",
            "AppTests/Leaf.swift": "import XCTest\nfinal class Leaf: Middle {}\nfinal class L2: XCTestCase { func testL() {} }",
            // A superclass of another module whose plain name is a protocol of the tree
            "AppTests/Contract.swift": "import XCTest\nfinal class StoreContract: TestKit.ContractTests {}\nfinal class Q: XCTestCase { func testQ() {} }",
            // A subclass of XCTestCase that makes its tests at run time
            "AppTests/Dynamic.swift": "import XCTest\nfinal class PricingCases: XCTestCase { override class var defaultTestSuite: XCTestSuite { XCTestSuite(name: \"x\") } }\nfinal class N: XCTestCase { func testN() {} }",
            // A generic base, and a class that XCTest knows by its Objective-C name
            "AppTests/Generic.swift": "import XCTest\nclass GenericBase<T>: XCTestCase { func testG() {} }\nfinal class IntGeneric: GenericBase<Int> {}",
            "AppTests/Objc.swift": "import XCTest\n@objc(LegacyCartTests) final class CartEdgeTests: XCTestCase { func testA() {} }",
            "AppTests/ObjcMore.swift": "import XCTest\nextension CartEdgeTests { func testB() {} }",
            // Tests added in a new file to a suite of the map; a suite whose name the map has in another target
            "AppTests/PriceTests+More.swift": "import XCTest\nextension PriceTests { func testMore() {} }",
            "AppTests/LoginTests.swift": "import XCTest\nfinal class LoginTests: XCTestCase { func testLogin() {} }",
            // A suite of the map now nested; a subclass of the map that only inherits tests
            "AppTests/Wrapped.swift": "import Testing\nenum Wrapper { @Suite struct Wrapped { @Test func a() {} } }",
            "AppTests/ShapeTests.swift": "import XCTest\nclass ShapeTests: XCTestCase { func testArea() {} }",
            "AppTests/SquareTests.swift": "import XCTest\nfinal class SquareTests: ShapeTests {}",
            // A subclass that held no tests when the map was made (its base gains them now), named like a suite of another target
            "AppTests/Base2.swift": "import XCTest\nclass Base2: XCTestCase { func testX() {} }",
            "AppTests/Square2.swift": "import XCTest\nfinal class Square2: Base2 {}",
            // Methods named test… that no suite runs
            "AppTests/CodableTesting.swift": "import XCTest\nprotocol CodableTesting {}\nextension CodableTesting { func testRoundTrip<T>(_ v: T) {} }",
            "AppTests/Helper.swift": "import XCTest\nfinal class Helper { func testValue(_ x: Int) {} }",
            // A subclass of a base whose name is in backticks
            "AppTests/BacktickBase.swift": "import XCTest\nclass `Pricing2`: XCTestCase { func testRound() {} }",
            "AppTests/RegionPricing.swift": "import XCTest\nfinal class RegionPricing: Pricing2 {}",
            // A helper added in an extension of a suite with a subclass; a private suite; an extension beside a nested
            // type of the same name
            "AppTests/CartTests+Helpers.swift": "import XCTest\nextension CartTests { func makeCart() -> Int { 1 } }\nfinal class CartFormattingTests: XCTestCase { func testFormat() {} }",
            "AppTests/Private.swift": "import XCTest\nprivate final class EdgeTests: XCTestCase { func testA() {} }",
            // Names in backticks: an escaped name, and a raw identifier
            "AppTests/Escaped.swift": "import Testing\n@Suite struct `Pricing` { @Test func a() {} }",
            "AppTests/Raw.swift": "import Testing\n@Suite struct `Cart totals` { @Test func a() {} }",
            // Tests added to an abstract base that the map does not list; its subclass, in an unchanged file, runs them
            "AppTests/BaseStoreTests.swift": "import XCTest\nclass BaseStoreTests: XCTestCase { func check() {} }",
            "AppTests/MemoryStoreTests.swift": "import XCTest\nfinal class MemoryStoreTests: BaseStoreTests {}",
            "AppTests/Eviction.swift": "import XCTest\nextension BaseStoreTests { func testEviction() {} }",
            // A new suite with the name of a suite that the map has in another target
            "AppTests/Formatting.swift": "import Testing\n@Suite struct Formatting { @Test func a() {} }",
            // Two classes of one name: the nested one inherits tests
            "AppTests/Twins.swift": "import XCTest\nenum Box { final class Sub: CartTests {} }\nfinal class X: XCTestCase {\n    func testX() {}\n    final class Sub: Equatable {}\n}",
        ]
        let testFiles = Array(sources.keys)
        func select(_ files: [String], targets: [String] = ["AppTests"], atMapCommit: [String: String] = [:],
                    outside: [String: [String]] = [:]) -> ImpactMap.Selection {
            map.selection(changed: files, source: { sources[$0] }, testTargets: targets, testFiles: testFiles,
                          sourceAtMapCommit: { atMapCommit[$0] },
                          // Formatting is declared outside the test files too (in the other target's sources)
                          declaredOnceInTree: { $0 != "Formatting" },
                          subclassesOutsideTestFiles: { names in names.flatMap { outside[$0] ?? [] } })
        }
        func reasons(_ files: [String], targets: [String] = ["AppTests"], atMapCommit: [String: String] = [:]) -> [String] {
            guard case let .all(reasons) = select(files, targets: targets, atMapCommit: atMapCommit) else {
                Issue.record("\(files) did not run the whole selection")
                return []
            }
            return reasons
        }
        // One target: the mapped product file's suite and the new suites, `@Suite` or a struct holding `@Test`
        #expect(select(["App/Cart.swift", "AppTests/Discounts.swift", "AppTests/Rounding.swift"])
                == .suites(["AppTests/CartTests", "AppTests/Discounts", "AppTests/Rounding"], newSuites: ["Discounts", "Rounding"]))
        // A protocol conformance, a framework's superclass or a name is not a suite, with one target or several; as
        // helpers at file level, any suite may use them
        let helpers = "AppTests/PriceTests.swift declares struct MockStore, struct FixtureTests, class FakeController, class Spy, class MockAPI besides its suites, which other files can use: a suite that is not selected may use it"
        #expect(reasons(["AppTests/PriceTests.swift"]) == [helpers])
        #expect(reasons(["AppTests/PriceTests.swift"], targets: ["AppTests", "WidgetTests"], atMapCommit: ["AppTests/PriceTests.swift": "final class PriceTests: XCTestCase { func testOld() {} }"])
                == [helpers])
        // A class that inherits tests runs them under its own name: from a known suite, along a chain, from Quick
        #expect(select(["AppTests/SpecialCartTests.swift"]) == .suites(["AppTests/Other", "AppTests/SpecialCartTests"], newSuites: ["Other", "SpecialCartTests"]))
        #expect(select(["AppTests/A.swift", "AppTests/C.swift"])
                == .suites(["AppTests/ATests", "AppTests/BTests", "AppTests/CTests", "AppTests/More", "AppTests/Spec"],
                           newSuites: ["ATests", "BTests", "CTests", "More", "Spec"]))
        // Tests added to a base run in its subclasses elsewhere; a changed known suite brings its subclasses too
        #expect(reasons(["AppTests/CartTests.swift"]).count == 1)   // the nested Box.Sub of Twins.swift
        #expect(select(["AppTests/Eviction.swift"]) == .suites(["AppTests/BaseStoreTests", "AppTests/MemoryStoreTests"], newSuites: ["BaseStoreTests"]))
        #expect(select(["AppTests/Generic.swift"]) == .suites(["AppTests/GenericBase", "AppTests/IntGeneric"], newSuites: ["GenericBase", "IntGeneric"]))
        // A class conforming to a protocol of the test files: the name may stand for a type of an imported module
        #expect(reasons(["AppTests/ClockTests.swift"]).contains { $0.contains("class FakeClock") })
        // A class of the app: what it inherits is not known from the test files
        #expect(reasons(["AppTests/CartServiceTests.swift"]).first?.contains("class FakeCartService, which the map does not know and whose tests cannot be told: it inherits from CartService") == true)
        #expect(select(["AppTests/AliasBase.swift"]) == .suites(["AppTests/AliasBase", "AppTests/MemoryAliasTests"], newSuites: ["AliasBase", "MemoryAliasTests"]))
        // Classes whose tests cannot be told, and a class known by another name
        #expect(reasons(["App/Cart.swift", "AppTests/Conformance.swift"])
                == ["AppTests/Conformance.swift declares the class StoreConformance, which the map does not know and whose tests cannot be told: it inherits from AbstractConformance, which is not known to hold tests or to hold none",
                    "AppTests/Conformance.swift declares class StoreConformance besides its suites, which other files can use: a suite that is not selected may use it"])
        #expect(reasons(["AppTests/Leaf.swift"]).first?.contains("class Leaf, which the map does not know and whose tests cannot be told: it inherits from Middle") == true)
        #expect(reasons(["AppTests/Contract.swift"]).first?.contains("class StoreContract, which the map does not know and whose tests cannot be told") == true)
        #expect(reasons(["AppTests/Dynamic.swift"]) == ["AppTests/Dynamic.swift declares the class PricingCases, which the map does not know and whose tests cannot be told: a subclass of XCTestCase without methods named test… may make its tests at run time",
                                                 "AppTests/Dynamic.swift declares class PricingCases besides its suites, which other files can use: a suite that is not selected may use it"])
        #expect(reasons(["AppTests/Objc.swift"]).first?.contains("with an Objective-C name") == true)
        #expect(reasons(["AppTests/ObjcMore.swift"]).first?.contains("with an Objective-C name") == true)
        // A suite of the map that is nested now: the map's identifier is not its identifier any more
        #expect(reasons(["AppTests/Wrapped.swift"], atMapCommit: ["AppTests/Wrapped.swift": "import Testing\n@Suite struct Wrapped { @Test func a() {} }"])
                .first?.contains("suite Wrapped, which the map does not know, inside another type") == true)
        // A map of a tree with changes, or of a run that left tests out, does not show that its run had a suite
        for (dirty, whole) in [(true, true), (false, false)] {
            var other = map
            other.dirty = dirty
            other.wholeSuites = whole
            #expect(other.selection(changed: ["AppTests/PriceTests.swift"], source: { sources[$0] }, testTargets: ["AppTests", "WidgetTests"], testFiles: testFiles,
                                    sourceAtMapCommit: { $0 == "AppTests/PriceTests.swift" ? "final class PriceTests: XCTestCase { func testOld() {} }" : nil },
                                    declaredOnceInTree: { _ in true })
                    != .suites(["AppTests/PriceTests"], newSuites: []))
        }
        // A subclass of the map that only inherits tests is taken from the map, with several targets too
        #expect(select(["AppTests/ShapeTests.swift"], targets: ["AppTests", "AppUITests"], atMapCommit: ["AppTests/ShapeTests.swift": sources["AppTests/ShapeTests.swift"]!])
                == .suites(["AppTests/ShapeTests", "AppTests/SquareTests"], newSuites: []))
        #expect(reasons(["AppTests/Base2.swift"], targets: ["AppTests", "AppUITests"], atMapCommit: ["AppTests/Base2.swift": "class Base2: XCTestCase {}"])
                .contains { $0.hasPrefix("AppTests/Square2.swift declares the suite Square2, which the map does not know as this suite (it has OtherTests/Square2") })
        // Subclasses outside the test files: their identifiers cannot be told
        guard case let .all(outside) = select(["AppTests/Eviction.swift"], outside: ["BaseStoreTests": ["App/Testing/StoreCases.swift"]]) else {
            Issue.record("a subclass outside the test files was left out")
            return
        }
        #expect(outside == ["AppTests/Eviction.swift: classes outside the test files may inherit the tests of BaseStoreTests (App/Testing/StoreCases.swift), and their test targets cannot be told"])
        // Backticks: an escaped name is the name; a raw identifier cannot be told
        #expect(select(["AppTests/Escaped.swift"]) == .suites(["AppTests/Pricing"], newSuites: ["Pricing"]))
        #expect(reasons(["AppTests/Raw.swift"]).first?.contains("raw identifier") == true)
        // (the subclasses of CartTests are candidates: the nested Box.Sub of Twins.swift runs everything)
        #expect(reasons(["AppTests/CartTests+Helpers.swift"]).contains { $0.hasPrefix("AppTests/Twins.swift declares the suite Sub") })
        #expect(reasons(["AppTests/Private.swift"]) == ["AppTests/Private.swift declares the suite EdgeTests, which the map does not know, as private or fileprivate: the Objective-C runtime may know it by a mangled name"])

        #expect(select(["AppTests/BacktickBase.swift"]) == .suites(["AppTests/Pricing2", "AppTests/RegionPricing"], newSuites: ["Pricing2", "RegionPricing"]))
        // A helper with methods named test… that XCTest does not run, with a mapped product file too
        for file in ["AppTests/CodableTesting.swift", "AppTests/Helper.swift"] {
            #expect(reasons(["App/Cart.swift", file]) == ["\(file) is a test helper that declares no tests that a suite runs: any suite may use it"])
        }
        // Several targets: tests added to a suite of the map in a new file, and a suite that held no tests when the map
        // was made, named like a suite of another target
        #expect(select(["AppTests/PriceTests+More.swift"], targets: ["AppTests", "AppUITests"]) == .suites(["AppTests/PriceTests"], newSuites: []))
        #expect(reasons(["AppTests/LoginTests.swift"], targets: ["AppTests", "AppUITests"]).first?.contains("as this suite (it has AppUITests/LoginTests") == true)
        #expect(select(["AppTests/LoginTests.swift"], targets: ["AppTests", "AppUITests"], atMapCommit: ["AppTests/LoginTests.swift": "final class LoginTests: XCTestCase {}"])
                != .suites(["AppUITests/LoginTests"], newSuites: []))
        // With one target, a suite of that name in a target that no longer runs, or nested elsewhere, is not this one
        // (the map's suite of that name is selected too, as for any type the file declares)
        #expect(select(["AppTests/Formatting.swift"]) == .suites(["AppTests/Formatting", "WidgetTests/Formatting"], newSuites: ["Formatting"]))
        // Two targets (a UI test target counts): the new suite's target cannot be told, with or without the mapped product file
        for files in [["App/Cart.swift", "AppTests/Discounts.swift"], ["AppTests/Discounts.swift"]] {
            #expect(reasons(files, targets: ["AppTests", "AppUITests"])
                    == ["AppTests/Discounts.swift declares the suite Discounts, which the map does not know, and its test target cannot be told: the selection has 2 test targets (AppTests, AppUITests)"])
        }
        #expect(reasons(["AppTests/Discounts.swift"], targets: []).first?.contains("no test target") == true)
        // The map has Formatting in another target: with two targets that is not this suite, also when the file declared
        // it when the map was made but the tree declares another Formatting
        #expect(reasons(["AppTests/Formatting.swift"], targets: ["AppTests", "WidgetTests"]).first?.contains("as this suite (it has WidgetTests/Formatting, which cannot be shown to be this one)") == true)
        #expect(reasons(["AppTests/Formatting.swift"], targets: ["AppTests", "WidgetTests"], atMapCommit: ["AppTests/Formatting.swift": sources["AppTests/Formatting.swift"]!])
                .first?.contains("which cannot be shown to be this one") == true)
        // A map whose run did not cover a target of this run does not show that it had the suite
        #expect(select(["AppTests/PriceTests.swift"], targets: ["AppTests", "NewTests"], atMapCommit: ["AppTests/PriceTests.swift": "final class PriceTests: XCTestCase { func testOld() {} }"])
                != .suites(["AppTests/PriceTests"], newSuites: []))
        // A nested suite, or one extended by a qualified name: its identifier is not Target/Name
        for file in ["AppTests/Nested.swift", "AppTests/Qualified.swift", "AppTests/Twins.swift"] {
            let found = reasons(["App/Cart.swift", file])
            #expect(found.first?.contains("inside another type") == true && found.dropFirst().allSatisfy { $0.contains("which other files can use") }, "\(found)")
        }
    }

    /// `--select-tests impact`: a nested type of the same name does not show that an extension at file level extends a
    /// type that XCTest does not run (#659).
    @Test func anImpactMapDoesNotTakeANestedTypeForTheExtendedOne() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/MemoryStoreTests"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/BaseStoreTests.swift": "import XCTest\nclass BaseStoreTests: XCTestCase { func check() {} }",
            "AppTests/MemoryStoreTests.swift": "import XCTest\nfinal class MemoryStoreTests: BaseStoreTests {}",
            "AppTests/NestedTwin.swift": "import XCTest\nextension BaseStoreTests { func testOther() {} }\nenum Fixtures { struct BaseStoreTests {} }\nfinal class NT: XCTestCase { func testN() {} }",
        ]
        let selection = map.selection(changed: ["AppTests/NestedTwin.swift"], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys))
        guard case let .all(reasons) = selection else { Issue.record("\(selection)"); return }
        #expect(reasons.contains { $0.contains("BaseStoreTests") }, "\(reasons)")
    }

    /// `--select-tests impact`: tests added through a type alias, and a suite of the map that became private (#659).
    @Test func anImpactMapRunsEverythingForAnAliasedOrNewlyPrivateSuite() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/CartSuite", "AppTests/CartTests", "WidgetTests/W"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/CartSuite.swift": "import Testing\n@Suite struct CartSuite { @Test func a() {} }",
            "AppTests/Spec.swift": "import Testing\ntypealias Spec = CartSuite\nextension Spec { @Test func discount() {} }",
            "AppTests/CartTests.swift": "import XCTest\nprivate final class CartTests: XCTestCase { func testA() {} }",
        ]
        func select(_ file: String) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests", "WidgetTests"], testFiles: Array(sources.keys),
                          sourceAtMapCommit: { $0 == "AppTests/CartTests.swift" ? "import XCTest\nfinal class CartTests: XCTestCase { func testA() {} }" : nil },
                          declaredOnceInTree: { _ in true })
        }
        // Swift Testing tests in an extension of a type that the test files do not declare (the app's, a helper module's)
        guard case let .all(extended) = map.selection(changed: ["AppTests/FixtureChecks.swift"], source: { $0 == "AppTests/FixtureChecks.swift" ? "import Testing\nextension Fixture { @Test func roundTrip() {} }" : sources[$0] },
                                                      testTargets: ["AppTests"], testFiles: Array(sources.keys) + ["AppTests/FixtureChecks.swift"]) else {
            Issue.record("an extended type of another module was selected"); return
        }
        #expect(extended.contains { $0.contains("adds Swift Testing tests to Fixture") }, "\(extended)")
        guard case let .all(aliased) = select("AppTests/Spec.swift") else { Issue.record("an alias was taken for a suite"); return }
        #expect(aliased.contains { $0.contains("extends Spec, a type alias") || $0.contains("adds Swift Testing tests to Spec") }, "\(aliased)")
        guard case let .all(hidden) = select("AppTests/CartTests.swift") else { Issue.record("a suite that became private was taken from the map"); return }
        #expect(hidden.contains { $0.contains("as private or fileprivate") }, "\(hidden)")
    }

    /// `--select-tests impact`: one alias name for two types in two test files; a class that inherits through it may
    /// inherit from either, so it counts as a subclass of every changed class (#659).
    @Test func anImpactMapTakesAClassBehindAnAmbiguousAliasAsASubclass() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/XTests", "AppTests/XSubTests"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/XTests.swift": "import XCTest\nclass XTests: XCTestCase { func testX() {} }",
            "AppTests/AliasX.swift": "import XCTest\nprivate typealias Base = XTests\nfinal class XSubTests: Base {}",
            "AppTests/AliasY.swift": "import XCTest\nprivate typealias Base = YTests\nfinal class YSubTests: Base {}",
        ]
        var searched: [[String]] = []
        let selection = map.selection(changed: ["AppTests/XTests.swift"], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys),
                                      subclassesOutsideTestFiles: { searched.append($0); return [] })
        #expect(selection == .suites(["AppTests/XSubTests", "AppTests/XTests", "AppTests/YSubTests"], newSuites: ["YSubTests"]))
        // The search outside the test files looks for the alias too
        #expect(searched.contains(["XTests", "Base"]))
    }

    /// `--select-tests impact`: an alias name with one meaning in every file is not ambiguous; one that is also the name
    /// of a class is (#659).
    @Test func anImpactMapResolvesAnAliasOnlyWhenItHasOneMeaning() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/XTests", "AppTests/ZTests"], files: [:], wholeSuites: true)
        func select(_ sources: [String: String]) -> ImpactMap.Selection {
            map.selection(changed: ["AppTests/ZTests.swift"], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys))
        }
        let common: [String: String] = [
            "AppTests/XTests.swift": "import XCTest\nclass XTests: XCTestCase { func testX() {} }",
            "AppTests/ZTests.swift": "import XCTest\nclass ZTests: XCTestCase { func testZ() {} }",
        ]
        // The same meaning in two files: the subclasses inherit from XTests only, not from the changed ZTests
        let same = common.merging([
            "AppTests/AliasA.swift": "import XCTest\nprivate typealias Base = XTests\nfinal class ASubTests: Base {}",
            "AppTests/AliasB.swift": "import XCTest\nprivate typealias Base = XTests\nfinal class BSubTests: Base {}",
        ]) { first, _ in first }
        #expect(select(same) == .suites(["AppTests/ZTests"], newSuites: []))
        // Also the name of a class: a class that inherits through it may inherit from the changed ZTests
        let shadowed = common.merging([
            "AppTests/AliasA.swift": "import XCTest\nprivate typealias Base = XTests\nfinal class ASubTests: Base {}",
            "AppTests/Base.swift": "import XCTest\nclass Base: XCTestCase {}",
        ]) { first, _ in first }
        guard case let .suites(suites, _) = select(shadowed) else { Issue.record("\(select(shadowed))"); return }
        #expect(suites.contains("AppTests/ASubTests"), "\(suites)")
        // A cycle of aliases: ambiguous too
        let cycle = common.merging(["AppTests/Cycle.swift": "import XCTest\ntypealias A = B\ntypealias B = A\nfinal class CycleTests: A {}"]) { first, _ in first }
        guard case let .suites(viaCycle, _) = select(cycle) else { Issue.record("\(select(cycle))"); return }
        #expect(viaCycle.contains("AppTests/CycleTests"), "\(viaCycle)")
    }

    /// `--select-tests impact`: a suite of the map is run by XCTest whatever its superclass; a struct with methods named
    /// test… in an extension is not (#659).
    @Test func anImpactMapKnowsWhatXCTestRunsFromTheMapAndTheFile() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["AppTests/LegacyTests"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/LegacyTests.swift": "import XCTest\nclass LegacyTests: AppBaseCase { func testA() {} }",
            "AppTests/Helper.swift": "import XCTest\nstruct Helper {}\nextension Helper { func testValue() {} }",
        ]
        func select(_ file: String) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys))
        }
        // (a map of a tree with changes: the suite is not taken from the map, and is selected as the suite of one target)
        #expect(select("AppTests/LegacyTests.swift") == .suites(["AppTests/LegacyTests"], newSuites: []))
        guard case let .all(helper) = select("AppTests/Helper.swift") else { Issue.record("a helper chose suites"); return }
        #expect(helper.first?.contains("is a test helper") == true, "\(helper)")
    }

    /// `--select-tests impact`: methods named test… added in an extension count when the extended class leads to tests
    /// (XCTestCase, a suite of the map, a Quick spec), and cannot be told otherwise (#659).
    @Test func anImpactMapFollowsAnExtendedClassToTests() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["AppTests/CartTests"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/Classes.swift": """
            import XCTest
            class DirectTests: XCTestCase {}
            class SpecialCartTests: CartTests {}
            class CartSpec: QuickSpec {}
            class Formatting: NSObject {}
            """,
            "AppTests/Direct+More.swift": "import XCTest\nextension DirectTests { func testMore() {} }",
            "AppTests/Special+More.swift": "import XCTest\nextension SpecialCartTests { func testMore() {} }",
            "AppTests/Spec+More.swift": "import XCTest\nextension CartSpec { func testMore() {} }",
            "AppTests/Formatting+More.swift": "import XCTest\nextension Formatting { func testValue() {} }",
        ]
        func select(_ file: String) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys), declaredOnceInTree: { _ in true })
        }
        #expect(select("AppTests/Direct+More.swift") == .suites(["AppTests/DirectTests"], newSuites: ["DirectTests"]))
        // (a class under a suite that only the map names: the test files do not show that it runs the tests, so what the
        // file adds to it may be a helper for other suites)
        #expect(select("AppTests/Special+More.swift") == .all(reasons: ["AppTests/Special+More.swift declares extension SpecialCartTests besides its suites, which other files can use: a suite that is not selected may use it"]))
        #expect(select("AppTests/Spec+More.swift") == .suites(["AppTests/CartSpec"], newSuites: ["CartSpec"]))
        guard case let .all(formatting) = select("AppTests/Formatting+More.swift") else { Issue.record("an NSObject's test… was taken for a suite"); return }
        #expect(formatting.contains { $0.contains("adds methods named test… to Formatting") }, "\(formatting)")
    }

    /// `--select-tests impact`: a class of a changed file that inherits a suite is selected beside its suites; a helper file
    /// does not stop the files after it from adding their reasons (#659).
    @Test func anImpactMapSelectsAnInheritingClassAndReadsEveryChangedFile() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/CartTests"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/CartTests.swift": "import XCTest\nclass CartTests: XCTestCase { func testA() {} }",
            "AppTests/SpecialCartTests.swift": "import XCTest\nimport Testing\n@Suite struct Rules { @Test func a() {} }\nfinal class SpecialCartTests: CartTests {}",
            "AppTests/AHelper.swift": "import XCTest\nstruct Builder {}\nextension Builder { func testValue(_ x: Int) {} }",
            "AppTests/BNested.swift": "import XCTest\nenum Box { final class InnerTests: XCTestCase { func testA() {} } }",
        ]
        func select(_ files: [String]) -> ImpactMap.Selection {
            map.selection(changed: files, source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys), declaredOnceInTree: { _ in true })
        }
        #expect(select(["AppTests/SpecialCartTests.swift"]) == .suites(["AppTests/Rules", "AppTests/SpecialCartTests"], newSuites: ["Rules", "SpecialCartTests"]))
        guard case let .all(reasons) = select(["AppTests/AHelper.swift", "AppTests/BNested.swift"]) else { Issue.record("a helper chose suites"); return }
        #expect(reasons.count == 3 && reasons[0].contains("is a test helper") && reasons[1].hasPrefix("AppTests/BNested.swift declares the suite InnerTests")
                && reasons[2] == "AppTests/BNested.swift declares enum Box besides its suites, which other files can use: a suite that is not selected may use it", "\(reasons)")
    }

    /// `--select-tests impact`: what the file's own class says about methods named test…, subclasses along a chain in
    /// any order of files, and the names that the search outside the test files looks for (#659).
    @Test func anImpactMapReadsTheOwnClassAChainAndTheAliases() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: [], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/Fmt.swift": "import XCTest\nfinal class Fmt: NSObject { func testValue() {} }",
            "AppTests/Fake.swift": "import XCTest\nclass FakeTests: AppBase { func testA() {} }",
            "AppTests/SubFake.swift": "import XCTest\nimport Testing\n@Suite struct Checks { @Test func a() {} }\nfinal class SubFakeTests: FakeTests {}",
            "AppTests/Twin.swift": "import XCTest\nimport Testing\nenum Box { final class Foo: NSObject {} }\nextension Foo { func testOther() {} }\n@Suite struct Rules { @Test func a() {} }",
            "AppTests/Base.swift": "import XCTest\nclass BaseTests: XCTestCase { func testBase() {} }",
            "AppTests/BaseAlias.swift": "import XCTest\ntypealias StoreBase = BaseTests",
            "AppTests/A.swift": "import XCTest\nfinal class LeafTests: MiddleTests {}",
            "AppTests/B.swift": "import XCTest\nclass MiddleTests: BaseTests {}",
            "AppTests/Mixed.swift": "import XCTest\nimport Testing\n@Suite struct ARules { @Test func a() {} }\nfinal class BTests: XCTestCase { func testB() {} }",
            "AppTests/Mixed2.swift": "import XCTest\nimport Testing\n@Suite struct ARules2 { @Test func a() {} }\nfinal class CFakeTests: AppBase { func testC() {} }",
        ]
        var searched: [[String]] = []
        func select(_ file: String) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys), declaredOnceInTree: { _ in true },
                          subclassesOutsideTestFiles: { searched.append($0); return [] })
        }
        // An NSObject's method named test…: a helper; a class under an unknown superclass: cannot be told
        guard case let .all(fmt) = select("AppTests/Fmt.swift") else { Issue.record("an NSObject was taken for a suite"); return }
        #expect(fmt.first?.contains("is a test helper") == true, "\(fmt)")
        guard case let .all(fake) = select("AppTests/Fake.swift") else { Issue.record("an unknown superclass was taken for XCTestCase"); return }
        #expect(fake.contains { $0.contains("adds methods named test… to FakeTests") }, "\(fake)")
        // (which may hold tests: a class under it inherits them, but what it offers other files runs only with them)
        #expect(select("AppTests/SubFake.swift") == .all(reasons: ["AppTests/SubFake.swift declares class SubFakeTests besides its suites, which other files can use: a suite that is not selected may use it"]))
        // A nested class of the name does not say what the extension at file level extends
        guard case let .all(twin) = select("AppTests/Twin.swift") else { Issue.record("a nested twin hid an extension"); return }
        #expect(twin.first?.contains("adds methods named test… to Foo, which the map does not know") == true, "\(twin)")
        // LeafTests (A.swift) inherits through MiddleTests (B.swift, read after it); the search outside looks for the alias
        #expect(select("AppTests/Base.swift") == .suites(["AppTests/BaseTests", "AppTests/LeafTests", "AppTests/MiddleTests"], newSuites: ["BaseTests", "LeafTests", "MiddleTests"]))
        #expect(searched.contains(["BaseTests", "StoreBase"]), "\(searched)")
        // A Swift Testing suite does not hide the XCTest suites after it
        #expect(select("AppTests/Mixed.swift") == .suites(["AppTests/ARules", "AppTests/BTests"], newSuites: ["ARules", "BTests"]))
        guard case let .all(mixed) = select("AppTests/Mixed2.swift") else { Issue.record("a class after a Swift Testing suite was taken for a suite"); return }
        #expect(mixed.contains { $0.contains("CFakeTests") }, "\(mixed)")
    }

    /// `--select-tests impact`: what a class of a changed file without methods named test… of its own adds (#659).
    @Test func anImpactMapTellsWhatAClassWithoutTestMethodsAdds() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: [], files: [:], wholeSuites: true)
        let common: [String: String] = [
            "AppTests/BaseTests.swift": "import XCTest\nclass BaseTests: XCTestCase { func testBase() {} }",
            "AppTests/AliasA.swift": "import XCTest\nprivate typealias Amb = BaseTests",
            "AppTests/AliasB.swift": "import XCTest\nprivate typealias Amb = OtherTests",
        ]
        func select(_ declaration: String) -> ImpactMap.Selection {
            let sources = common.merging(["AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\n" + declaration]) { first, _ in first }
            return map.selection(changed: ["AppTests/Changed.swift"], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys), declaredOnceInTree: { _ in true })
        }
        for unknown in ["final class DynTests: XCTestCase {}", "final class QualTests: Kit.BaseTests {}", "final class AmbTests: Amb {}", "final class AppTests2: AppThing {}"] {
            guard case let .all(reasons) = select(unknown) else { Issue.record("\(unknown) was not reported"); continue }
            let name = unknown.split(separator: " ")[2].trimmingCharacters(in: [":"])
            #expect(reasons.contains { $0.contains("declares the class") }
                    && reasons.last == "AppTests/Changed.swift declares class \(name) besides its suites, which other files can use: a suite that is not selected may use it", "\(unknown): \(reasons)")
        }
        // A class that holds no tests: a helper at file level, which any suite may use
        for helper in ["final class Plain: NSObject {}", "final class Root {}"] {
            guard case let .all(reasons) = select(helper) else { Issue.record("\(helper) was left out"); continue }
            #expect(reasons == ["AppTests/Changed.swift declares class \(helper.split(separator: " ")[2].trimmingCharacters(in: [":"])) besides its suites, which other files can use: a suite that is not selected may use it"], "\(reasons)")
        }
        #expect(select("private final class Plain: NSObject {}") == .suites(["AppTests/S"], newSuites: ["S"]))
        #expect(select("private final class Root {}") == .suites(["AppTests/S"], newSuites: ["S"]))
        #expect(select("final class MoreTests: BaseTests {}") == .suites(["AppTests/MoreTests", "AppTests/S"], newSuites: ["MoreTests", "S"]))
        // ... not when the tree declares that name elsewhere too, nor in a cycle of classes
        let once = common.merging(["AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\nfinal class MoreTests: BaseTests {}"]) { first, _ in first }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { once[$0] }, testTargets: ["AppTests"], testFiles: Array(once.keys), declaredOnceInTree: { _ in false })
                == .all(reasons: ["AppTests/Changed.swift declares class MoreTests besides its suites, which other files can use: a suite that is not selected may use it"]))
        guard case let .all(cycle) = select("class CycleA: CycleB {}\nclass CycleB: CycleA {}") else { Issue.record("a cycle of classes was taken for suites"); return }
        #expect(cycle.last == "AppTests/Changed.swift declares class CycleA, class CycleB besides its suites, which other files can use: a suite that is not selected may use it", "\(cycle)")
        // ... nor with `#if` in the file or in the one that declares the superclass (a branch may not be built)
        #expect(select("final class MoreTests: BaseTests {\n#if DEBUG\nfunc testX() {}\n#endif\nstatic func make() -> Int { 1 } }") == .all(reasons: [
            "AppTests/Changed.swift declares MoreTests: #if DEBUG, MoreTests.make besides its suites, which other files can use: a suite that is not selected may use it"]))
        let conditionalBase = common.merging(["AppTests/BaseTests.swift": "import XCTest\n#if os(macOS)\nclass BaseTests: XCTestCase { func testBase() {} }\n#else\nclass BaseTests {}\n#endif",
                                              "AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\nfinal class MoreTests: BaseTests {}"]) { _, new in new }
        guard case let .all(base) = map.selection(changed: ["AppTests/Changed.swift"], source: { conditionalBase[$0] }, testTargets: ["AppTests"], testFiles: Array(conditionalBase.keys),
                                                  declaredOnceInTree: { _ in true }) else { Issue.record("a superclass in an #if branch was taken for a suite"); return }
        #expect(base.last == "AppTests/Changed.swift declares class MoreTests besides its suites, which other files can use: a suite that is not selected may use it", "\(base)")
        // ... nor through a type alias (which a file may declare in a branch of `#if`), nor for methods named test… that
        // XCTest does not run
        let aliased = common.merging(["AppTests/Alias.swift": "import XCTest\n#if LEGACY\ntypealias Base = NSObject\n#else\ntypealias Base = XCTestCase\n#endif",
                                      "AppTests/Changed.swift": "import XCTest\nfinal class FooTests: Base { func testA() {}\n static func fixture() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { aliased[$0] }, testTargets: ["AppTests"], testFiles: Array(aliased.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares FooTests.fixture besides its suites, which other files can use: a suite that is not selected may use it"))
        let fixtures = common.merging(["AppTests/Changed.swift": "import XCTest\nextension BaseTests { static func testUser() -> Int { 1 }\n func testWith(_ x: Int) {}\n static func makeStore() -> Int { 1 } }\nfinal class ATests: XCTestCase { func testA() {} }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { fixtures[$0] }, testTargets: ["AppTests"], testFiles: Array(fixtures.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares extension BaseTests besides its suites, which other files can use: a suite that is not selected may use it"))
        let staticOnly = common.merging(["AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\nfinal class Fix: XCTestCase { static func testUser() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { staticOnly[$0] }, testTargets: ["AppTests"], testFiles: Array(staticOnly.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares Fix.testUser besides its suites, which other files can use: a suite that is not selected may use it"))
        // A generic class runs no tests under its own name (a class that fixes its parameters does)
        let generic = common.merging(["AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\nclass ContractTests<T>: XCTestCase { func testRoundTrip() {}\n static func sample() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { generic[$0] }, testTargets: ["AppTests"], testFiles: Array(generic.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares ContractTests.sample besides its suites, which other files can use: a suite that is not selected may use it"))
        let genericBase = common.merging(["AppTests/Contract.swift": "import XCTest\nclass ContractTests<T>: XCTestCase { func testRoundTrip() {} }",
                                          "AppTests/Changed.swift": "import XCTest\nextension ContractTests { func testMore() {}\n static func sample() -> Int { 1 } }\nfinal class IntContractTests: ContractTests<Int> { static func make() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { genericBase[$0] }, testTargets: ["AppTests"], testFiles: Array(genericBase.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares extension ContractTests besides its suites, which other files can use: a suite that is not selected may use it"))
        // Objective-C does not see a method of an extension of a subclass of a generic class: XCTest does not run it
        let contract = ["AppTests/Contract.swift": "import XCTest\nclass ContractTests<T>: XCTestCase { func check(_ v: T) {} }",
                        "AppTests/IntTests.swift": "import XCTest\nfinal class IntContractTests: ContractTests<Int> {}"]
        let viaExtension = contract.merging(["AppTests/Changed.swift": "import XCTest\nextension IntContractTests { func testRoundTrip() {}\n static func make() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { viaExtension[$0] }, testTargets: ["AppTests"], testFiles: Array(viaExtension.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/Changed.swift declares extension IntContractTests besides its suites, which other files can use: a suite that is not selected may use it"))
        let inBody = contract.merging(["AppTests/IntTests.swift": "import XCTest\nfinal class IntContractTests: ContractTests<Int> { func testRoundTrip() {}\n static func make() -> Int { 1 } }",
                                       "AppTests/Other.swift": "import XCTest\nextension IntContractTests { func testMore() {} }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/IntTests.swift"], source: { inBody[$0] }, testTargets: ["AppTests"], testFiles: Array(inBody.keys), declaredOnceInTree: { _ in true })
                == .suites(["AppTests/IntContractTests"], newSuites: ["IntContractTests"]))
        let onlyExtended = contract.merging(["AppTests/IntTests.swift": "import XCTest\nfinal class IntContractTests: ContractTests<Int> { static func make() -> Int { 1 } }\nextension IntContractTests { func testRoundTrip() {} }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/IntTests.swift"], source: { onlyExtended[$0] }, testTargets: ["AppTests"], testFiles: Array(onlyExtended.keys), declaredOnceInTree: { _ in true })
                .reasonsEnd(with: "AppTests/IntTests.swift declares IntContractTests.make besides its suites, which other files can use: a suite that is not selected may use it"))
        let escapedGeneric = contract.merging(["AppTests/IntTests.swift": "import XCTest\nfinal class `IntContractTests`: ContractTests<Int> { func testRoundTrip() {}\n static func make() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/IntTests.swift"], source: { escapedGeneric[$0] }, testTargets: ["AppTests"], testFiles: Array(escapedGeneric.keys), declaredOnceInTree: { _ in true })
                == .suites(["AppTests/IntContractTests"], newSuites: ["IntContractTests"]))
        // Without a generic class, methods of an extension count
        let extended = common.merging(["AppTests/Changed.swift": "import XCTest\nfinal class MoreTests: XCTestCase { static func make() -> Int { 1 } }\nextension MoreTests { func testA() {} }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { extended[$0] }, testTargets: ["AppTests"], testFiles: Array(extended.keys), declaredOnceInTree: { _ in true })
                == .suites(["AppTests/MoreTests"], newSuites: ["MoreTests"]))
        // Names in backticks are the plain names
        let escaped = common.merging(["AppTests/Changed.swift": "import XCTest\nextension `BaseTests` { func testMore() {}\n static func make() -> Int { 1 } }"]) { _, new in new }
        #expect(map.selection(changed: ["AppTests/Changed.swift"], source: { escaped[$0] }, testTargets: ["AppTests"], testFiles: Array(escaped.keys), declaredOnceInTree: { _ in true })
                == .suites(["AppTests/BaseTests"], newSuites: ["BaseTests"]))
        // A class beside it whose tests cannot be told is not run for it
        #expect(select("final class MoreTests: BaseTests {}\nfinal class Aux: AppThing { static func make() -> Int { 1 } }") == .all(reasons: [
            "AppTests/Changed.swift declares the class Aux, which the map does not know and whose tests cannot be told: it inherits from AppThing, which is not known to hold tests or to hold none",
            "AppTests/Changed.swift declares class Aux besides its suites, which other files can use: a suite that is not selected may use it"]))
    }

    /// `--select-tests impact`: what the declaration at the map's commit must show for the map's suite to be this type (#659).
    @Test func anImpactMapTakesASuiteFromTheMapOnlyWhenItHeldTestsThen() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/Foo", "AppTests/BaseTests", "WidgetTests/W"], files: [:], wholeSuites: true)
        let now = "import XCTest\nfinal class Foo: XCTestCase { func testA() {} func testB() {} }"
        func select(then: String) -> ImpactMap.Selection {
            let sources = ["AppTests/Foo.swift": now, "AppTests/BaseTests.swift": "import XCTest\nclass BaseTests: XCTestCase { func testBase() {} }"]
            return map.selection(changed: ["AppTests/Foo.swift"], source: { sources[$0] }, testTargets: ["AppTests", "WidgetTests"], testFiles: Array(sources.keys),
                                 sourceAtMapCommit: { $0 == "AppTests/Foo.swift" ? "import XCTest\nimport Testing\n" + then : nil }, declaredOnceInTree: { _ in true })
        }
        for held in ["@Suite struct Foo { @Test func a() {} }", "final class Foo: XCTestCase { func testA() {} }", "final class Foo: BaseTests {}",
                     "final class Foo: XCTestCase { func testA() {} }\n@objc(Renamed) private final class Other: XCTestCase {}"] {
            #expect(select(then: held) == .suites(["AppTests/Foo"], newSuites: []), "\(held)")
        }
        for notHeld in ["final class Foo: XCTestCase {}", "final class Foo: Kit.XCTestCase { func testA() {} }", "final class Other: XCTestCase { func testA() {} }",
                        "class Foo {}", "final class Foo: Helper { func testA() {} }",
                        "enum Box { final class Foo: XCTestCase { func testA() {} } }", "@objc(LegacyFoo) final class Foo: XCTestCase { func testA() {} }"] {
            guard case .all = select(then: notHeld) else { Issue.record("\(notHeld) was taken for the map's suite"); continue }
        }
        // A file that was not there at the map's commit
        let sources = ["AppTests/Foo.swift": now]
        guard case .all = map.selection(changed: ["AppTests/Foo.swift"], source: { sources[$0] }, testTargets: ["AppTests", "WidgetTests"], testFiles: Array(sources.keys),
                                        declaredOnceInTree: { _ in true }) else { Issue.record("a new file was taken for the map's suite"); return }
    }

    /// `--select-tests impact`: which types the search outside the test files is for, tests added through an alias, and
    /// the suite of the one target beside a map's suite of another target (#659).
    @Test func anImpactMapSearchesOutsideForWhatMayBeInherited() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/CartTests", "WidgetTests/Foo"], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/Rules.swift": "import Testing\n@Suite struct Rules { @Test func a() {} }",
            "AppTests/Cart+More.swift": "import XCTest\nextension CartTests { func testMore() {} }",
            "AppTests/Alias.swift": "import XCTest\ntypealias Base2 = Rules\nextension Base2 { func testMore() {} }",
            "AppTests/Foo.swift": "import XCTest\nfinal class Foo: XCTestCase { func testA() {} func testB() {} }",
        ]
        var searched: [String] = []
        func select(_ file: String, outside: [String] = []) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys),
                          sourceAtMapCommit: { $0 == "AppTests/Foo.swift" ? "import XCTest\nfinal class Foo: XCTestCase { func testA() {} }" : nil },
                          declaredOnceInTree: { _ in true }, subclassesOutsideTestFiles: { searched.append($0[0]); return outside })
        }
        // A struct of the test files cannot be inherited; a class that the test files only extend may be
        #expect(select("AppTests/Rules.swift") == .suites(["AppTests/Rules"], newSuites: ["Rules"]))
        #expect(!searched.contains("Rules"))
        guard case let .all(cart) = select("AppTests/Cart+More.swift", outside: ["App/SpecialCart.swift"]) else { Issue.record("an outside subclass was missed"); return }
        #expect(cart.contains { $0.contains("classes outside the test files may inherit the tests of CartTests") }, "\(cart)")
        guard case let .all(alias) = select("AppTests/Alias.swift") else { Issue.record("an alias was taken for a suite"); return }
        #expect(alias.contains { $0.contains("extends Base2, a type alias") }, "\(alias)")
        // The map has Foo only in another target: the suite of this one is selected too
        #expect(select("AppTests/Foo.swift") == .suites(["AppTests/Foo", "WidgetTests/Foo"], newSuites: []))
    }

    /// `--select-tests impact`: a helper that another file extends with methods named test…, and an extension of
    /// XCTestCase with a helper named test…, make no suite (#659).
    @Test func anImpactMapTakesNoHelperForASuite() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: [], files: [:], wholeSuites: true)
        let sources: [String: String] = [
            "AppTests/Shared.swift": "import XCTest\nprotocol SharedTests {}\nextension SharedTests { func testA() {} }",
            "AppTests/More.swift": "import XCTest\nextension SharedTests { func testB() {} }\nextension Helper { func testC() {} }",
            "AppTests/Helper.swift": "import XCTest\nstruct Helper {}\nextension Helper { func testValue() {} }",
            "AppTests/XCTestCase+URL.swift": "import XCTest\nextension XCTestCase { func testableURL(_ s: String) -> URL? { URL(string: s) } }",
            "AppTests/DynTests.swift": "import XCTest\nimport Testing\n@Suite struct R1 { @Test func a() {} }\nfinal class DynTests: XCTestCase {}",
            "AppTests/Base.swift": "import XCTest\nimport Testing\n@Suite struct R2 { @Test func a() {} }\nclass EmptyBase: XCTestCase {}\nfinal class UnderEmptyTests: EmptyBase {}",
            "AppTests/Smoke.swift": "import XCTest\nimport Testing\nextension XCTestCase { @Test func smoke() {} }",
            "AppTests/Leaks.swift": "import XCTest\nextension XCTestCase { @objc func testNoLeaks() {} }\nfinal class ATests: XCTestCase { func testA() {} }",
            "AppTests/Obj.swift": "import XCTest\nextension NSObject { func testValue() {} }\nfinal class BTests: XCTestCase { func testB() {} }",
        ]
        func select(_ file: String) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys))
        }
        for helper in ["AppTests/Shared.swift", "AppTests/Helper.swift"] {
            guard case let .all(reasons) = select(helper) else { Issue.record("\(helper) chose a suite"); continue }
            #expect(reasons.first?.contains("is a test helper") == true, "\(reasons)")
        }
        for unknown in ["AppTests/DynTests.swift", "AppTests/Base.swift"] {
            guard case let .all(reasons) = select(unknown) else { Issue.record("\(unknown) chose a suite"); continue }
            #expect(reasons.contains { $0.contains("declares the class") }, "\(reasons)")
        }
        // Methods named test… added to XCTestCase or NSObject: every suite may inherit them
        for file in ["AppTests/Leaks.swift", "AppTests/Obj.swift"] {
            guard case let .all(reasons) = select(file) else { Issue.record("\(file) chose a suite"); continue }
            #expect(reasons.contains { $0.contains("every suite may inherit or use them") }, "\(reasons)")
        }
    }

    /// `--select-tests impact`: a struct of a changed file whose Swift Testing tests another file adds is a suite (#659).
    @Test func anImpactMapTakesAStructWithTestsElsewhereForASuite() {
        let sources: [String: String] = [
            "AppTests/Rules.swift": "import Testing\nstruct Rules { static let limit = 3 }\n@Suite struct Other { @Test func a() {} }",
            "AppTests/Rules+Tests.swift": "import Testing\nextension Rules { @Test func b() {} }",
            "AppTests/Kept.swift": "import Testing\nstruct Kept { static let limit = 3 }\n@Suite struct Other2 { @Test func a() {} }",
            "AppTests/Kept+Tests.swift": "import Testing\nextension Kept { @Test func b() {} }",
        ]
        func select(_ file: String, _ map: ImpactMap) -> ImpactMap.Selection {
            map.selection(changed: [file], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys), declaredOnceInTree: { _ in true })
        }
        let empty = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: [], files: [:], wholeSuites: true)
        // Tests that another file adds (which may be of another target) do not show that the declaration is this suite
        #expect(select("AppTests/Rules.swift", empty) == .all(reasons: ["AppTests/Rules.swift declares struct Rules besides its suites, which other files can use: a suite that is not selected may use it"]))
        // A suite of the map (whose tests the test files do not show)
        let mapped = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["AppTests/Kept", "WidgetTests/Formatting"], files: [:], wholeSuites: true)
        #expect(select("AppTests/Kept.swift", mapped) == .all(reasons: ["AppTests/Kept.swift declares struct Kept besides its suites, which other files can use: a suite that is not selected may use it"]))
        // A helper named like a suite of another target, or declared elsewhere too, is no suite of this file
        let formatting = ["AppTests/Cart.swift": "import Testing\nenum Formatting { static func price() -> Int { 1 } }\n@Suite struct Cart { @Test func a() {} }",
                          "WidgetTests/Formatting.swift": "import Testing\n@Suite struct Formatting { @Test func a() {} }"]
        for (files, once) in [(formatting, false), (formatting, true)] {
            let selection = mapped.selection(changed: ["AppTests/Cart.swift"], source: { files[$0] }, testTargets: ["AppTests"], testFiles: Array(files.keys),
                                             declaredOnceInTree: { _ in once })
            guard case let .all(reasons) = selection else { Issue.record("a helper named like a suite was taken for it"); continue }
            #expect(reasons.last == "AppTests/Cart.swift declares enum Formatting besides its suites, which other files can use: a suite that is not selected may use it", "\(reasons)")
        }
        let alone = ["AppTests/Cart.swift": formatting["AppTests/Cart.swift"]!]
        guard case .all = mapped.selection(changed: ["AppTests/Cart.swift"], source: { alone[$0] }, testTargets: ["AppTests"], testFiles: Array(alone.keys),
                                           declaredOnceInTree: { _ in false }) else { Issue.record("a name declared elsewhere in the tree was taken for this suite"); return }
        // What the file offered at the map's commit and no longer does
        let removed = mapped.selection(changed: ["AppTests/Kept.swift"], source: { sources[$0] }, testTargets: ["AppTests"], testFiles: Array(sources.keys),
                                       sourceAtMapCommit: { ($0 == "AppTests/Kept.swift" ? sources[$0] : nil).map { $0 + "\nfunc assertSame(_ a: Int, _ b: Int) {}" } },
                                       declaredOnceInTree: { _ in true })
        #expect(removed == .all(reasons: ["AppTests/Kept.swift declares struct Kept, func assertSame (removed since the map's commit) besides its suites, which other files can use: a suite that is not selected may use it"]))
        // What it offered then and still offers is named once; an extension of the map's suite declared elsewhere is run with
        // it, a class of the file without a superclass named like a suite of the map is not that suite
        let more: [String: String] = [
            "AppTests/Kept.swift": sources["AppTests/Kept.swift"]! + "\nfunc keep() {}",
            "AppTests/Kept+Tests.swift": sources["AppTests/Kept+Tests.swift"]!,
            "AppTests/Loose.swift": "import Testing\nstruct Loose { static let limit = 3 }\n@Suite struct Other5 { @Test func a() {} }",
            "AppTests/KeptHelpers.swift": "import Testing\nextension Kept { static func make() -> Int { 1 } }\n@Suite struct Other3 { @Test func a() {} }",
            "AppTests/Plain.swift": "import Testing\nfinal class Plain {}\n@Suite struct Other4 { @Test func a() {} }",
        ]
        let withPlain = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["AppTests/Kept", "AppTests/Plain", "AppTests/Loose"], files: [:], wholeSuites: true)
        func selectMore(_ file: String) -> ImpactMap.Selection {
            withPlain.selection(changed: [file], source: { more[$0] }, testTargets: ["AppTests"], testFiles: Array(more.keys),
                                sourceAtMapCommit: { more[$0] }, declaredOnceInTree: { _ in true })
        }
        #expect(selectMore("AppTests/Kept.swift") == .all(reasons: ["AppTests/Kept.swift declares struct Kept, func keep besides its suites, which other files can use: a suite that is not selected may use it"]))
        // ... not when another declaration of the name elsewhere in the tree may be what the file extends
        #expect(withPlain.selection(changed: ["AppTests/KeptHelpers.swift"], source: { more[$0] }, testTargets: ["AppTests"], testFiles: Array(more.keys),
                                    declaredOnceInTree: { _ in false })
                == .all(reasons: ["AppTests/KeptHelpers.swift declares extension Kept besides its suites, which other files can use: a suite that is not selected may use it"]))
        // A type of the map's name to which no file adds tests any more is a helper
        #expect(selectMore("AppTests/Loose.swift") == .all(reasons: ["AppTests/Loose.swift declares struct Loose besides its suites, which other files can use: a suite that is not selected may use it"]))
        #expect(selectMore("AppTests/KeptHelpers.swift") == .all(reasons: ["AppTests/KeptHelpers.swift declares extension Kept besides its suites, which other files can use: a suite that is not selected may use it"]))
        guard case let .all(plain) = selectMore("AppTests/Plain.swift") else { Issue.record("a class without a superclass was taken for the map's suite"); return }
        #expect(plain.last == "AppTests/Plain.swift declares class Plain besides its suites, which other files can use: a suite that is not selected may use it", "\(plain)")
        // The map's names do not make a helper a suite: a class of a framework, a type with a helper named test…, an extension
        // of a name that another file declares as well
        let named = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["AppTests/Helper", "WidgetTests/Factory", "WidgetTests/Formatting", "AppTests/Cart"],
                              files: [:], wholeSuites: true)
        let helpers: [String: String] = [
            "AppTests/Helper.swift": "import Testing\nfinal class Helper: NSObject { static func make() -> Int { 1 } }\n@Suite struct Cart { @Test func a() {} }",
            "AppTests/Factory.swift": "import Testing\nfinal class Factory { func testValue(_ x: Int) {}\n static func make() -> Int { 1 } }\n@Suite struct Cart2 { @Test func a() {} }",
            "AppTests/Price.swift": "import Testing\nextension Formatting { static func price() -> Int { 2 } }\n@Suite struct Cart3 { @Test func a() {} }",
            "AppTests/FormattingHelpers.swift": "import Testing\nenum Formatting {}",
            "WidgetTests/Formatting.swift": "import Testing\n@Suite struct Formatting { @Test func a() {} }",
        ]
        // ... nor a class under a superclass that only the map names, one under a class of the app to which another file adds
        // methods named test…, a type to which a file of another target adds tests
        var more2: [String: String] = [
            "AppTests/Fixture.swift": "import Testing\nfinal class Fixture: BaseCase { static func make() -> Int { 1 } }\n@Suite struct Cart4 { @Test func a() {} }",
            "AppTests/Aux.swift": "import Testing\nfinal class Aux: AppThing { static func make() -> Int { 1 } }\n@Suite struct Cart5 { @Test func a() {} }",
            "AppTests/Aux+Tests.swift": "import XCTest\nextension Aux { func testA() {} }",
            "AppTests/Format.swift": "import Testing\nenum Format { static func price() -> Int { 1 } }\n@Suite struct Cart6 { @Test func a() {} }",
            "WidgetTests/FormatTests.swift": "import Testing\nextension Format { @Test func a() {} }",
        ]
        let named2 = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: ["WidgetTests/BaseCase"], files: [:], wholeSuites: true)
        // (and an extension of a name that only a suite of another target declares: the file may extend a type of a dependency)
        more2["AppTests/Formatter.swift"] = "import Testing\nextension Formatter { static func price() -> Int { 1 } }\n@Suite struct Cart7 { @Test func a() {} }"
        more2["WidgetTests/Formatter.swift"] = "import Testing\n@Suite struct Formatter { @Test func a() {} }"
        for (file, entry) in [("AppTests/Fixture.swift", "class Fixture"), ("AppTests/Aux.swift", "class Aux"), ("AppTests/Format.swift", "enum Format"),
                              ("AppTests/Formatter.swift", "extension Formatter")] {
            let selection = named2.selection(changed: [file], source: { more2[$0] }, testTargets: ["AppTests"], testFiles: Array(more2.keys), declaredOnceInTree: { _ in true })
            guard case let .all(reasons) = selection else { Issue.record("a helper of \(file) was taken for a suite"); continue }
            #expect(reasons.last == "\(file) declares \(entry) besides its suites, which other files can use: a suite that is not selected may use it", "\(reasons)")
        }
        for (file, entry) in [("AppTests/Helper.swift", "class Helper"), ("AppTests/Factory.swift", "Factory.testValue, Factory.make"), ("AppTests/Price.swift", "extension Formatting")] {
            let selection = named.selection(changed: [file], source: { helpers[$0] }, testTargets: ["AppTests"], testFiles: Array(helpers.keys), declaredOnceInTree: { _ in true })
            guard case let .all(reasons) = selection else { Issue.record("a helper of \(file) was taken for a suite"); continue }
            #expect(reasons.last == "\(file) declares \(entry) besides its suites, which other files can use: a suite that is not selected may use it", "\(reasons)")
        }
    }

    /// `--select-tests impact`: the Swift name of a suite written in backticks, or nil for a raw identifier (#659).
    @Test func anImpactMapReadsNamesInBackticks() {
        #expect(ImpactMap.plainIdentifier("Cart") == "Cart")
        #expect(ImpactMap.plainIdentifier("`Cart`") == "Cart")
        #expect(ImpactMap.plainIdentifier("`_private`") == "_private")
        #expect(ImpactMap.plainIdentifier("`a_b9`") == "a_b9")
        for raw in ["`9lives`", "`a b`", "`a-b`", "``", "`Cart"] { #expect(ImpactMap.plainIdentifier(raw) == nil, "\(raw)") }
    }

    /// `--select-tests impact`: only Swift files of test paths that are built count as test files; two suites of the
    /// map in one changed file are both taken from it (#659).
    @Test func anImpactMapReadsOnlyTheTestFilesThatAreBuilt() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: false, suites: ["AppTests/CartTests", "AppTests/PriceTests", "WidgetTests/W"], files: [:], wholeSuites: true)
        let cart = "import XCTest\nfinal class CartTests: XCTestCase { func testA() {} }\nfinal class PriceTests: XCTestCase { func testB() {} }"
        let sources: [String: String] = [
            "AppTests/CartTests.swift": cart,
            "docs/SnippetTests/Snippet.swift": "import XCTest\nfinal class SnippetSubTests: CartTests {}",
            "AppTests/Template.swift.txt": "import XCTest\nfinal class TemplateSubTests: CartTests {}",
            "App/Helpers.swift": "import XCTest\nfinal class AppSubTests: CartTests {}",
        ]
        let selection = map.selection(changed: ["AppTests/CartTests.swift"], source: { sources[$0] }, testTargets: ["AppTests", "WidgetTests"],
                                      testFiles: Array(sources.keys), sourceAtMapCommit: { $0 == "AppTests/CartTests.swift" ? cart : nil },
                                      declaredOnceInTree: { _ in true })
        #expect(selection == .suites(["AppTests/CartTests", "AppTests/PriceTests"], newSuites: []))
    }

    /// `--select-tests impact`: a type holds tests only by what the test files show (a protocol or class of the fixed lists
    /// that another file extends with methods named test… holds none, nor does a type that XCTest does not run), a class
    /// under a test-file class without a superclass cannot be told, and every changed file is read to its end (#659).
    @Test func anImpactMapTakesOnlyWhatHoldsTestsAndReadsEveryFile() {
        let map = ImpactMap(tool: "0", commit: "abc", dirty: true, suites: [], files: [:], wholeSuites: true)
        let common: [String: String] = [
            "AppTests/EquatableChecks.swift": "import XCTest\nimport Testing\nextension Equatable { @Test func same() {} }",
            "AppTests/EquatableValues.swift": "import XCTest\nextension Hashable { func testValue() {} }",
            "AppTests/Helper.swift": "import XCTest\nstruct Helper {}\nextension Helper { func testValue() {} }",
            "AppTests/Root.swift": "import XCTest\nclass Root {}",
            "AppTests/Framework.swift": "import XCTest\nextension XCTestCase { func testShared() {} }\nextension NSObject { func testOther() {} }",
            "AppTests/Protocol.swift": "import XCTest\nextension Comparable { func testOrder() {} }",
            "AppTests/ZHelper.swift": "import XCTest\nstruct Builder {}",
        ]
        func select(_ files: [String], _ declaration: String = "", targets: [String] = ["AppTests"]) -> ImpactMap.Selection {
            let sources = common.merging(["AppTests/Changed.swift": "import XCTest\nimport Testing\n@Suite struct S { @Test func a() {} }\n" + declaration]) { first, _ in first }
            return map.selection(changed: files, source: { sources[$0] }, testTargets: targets, testFiles: Array(sources.keys), declaredOnceInTree: { _ in true })
        }
        // Extending a type that holds no tests with a helper: any suite may use it, and the type is no suite (with two
        // targets, a suite of the file would add that its target cannot be told)
        for (type, helper) in [("Equatable", "extension Equatable { func helper() {} }"), ("Hashable", "extension Hashable { func helper() {} }"),
                               ("Helper", "extension Helper { func other() {} }"), ("Unknown", "extension Unknown { func helper() {} }")] {
            guard case let .all(reasons) = select(["AppTests/Changed.swift"], helper, targets: ["AppTests", "WidgetTests"]) else { Issue.record("\(helper) was left out"); continue }
            #expect(reasons.count == 2 && reasons[0].contains("suite S,")
                    && reasons[1] == "AppTests/Changed.swift declares extension \(type) besides its suites, which other files can use: a suite that is not selected may use it", "\(reasons)")
        }
        #expect(select(["AppTests/Changed.swift"], "private extension Helper { func other() {} }") == .suites(["AppTests/S"], newSuites: ["S"]))
        // What else the file offers at file level; members of its suite, and a class that the file's suite runs, are run with it
        for (entry, declaration) in [("func make", "func make() -> Int { 1 }"), ("var limit", "var limit = 3"), ("typealias Amount = Int", "typealias Amount = Int"),
                                     ("protocol Pricing {}", "protocol Pricing {}")] {
            guard case let .all(reasons) = select(["AppTests/Changed.swift"], declaration) else { Issue.record("\(declaration) was left out"); continue }
            #expect(reasons == ["AppTests/Changed.swift declares \(entry) besides its suites, which other files can use: a suite that is not selected may use it"], "\(reasons)")
        }
        #expect(select(["AppTests/Changed.swift"], "extension S { static func make() -> Int { 1 }\n static var limit: Int { 3 }\n subscript(i: Int) -> Int { i } }")
                == .suites(["AppTests/S"], newSuites: ["S"]))
        // A type with a method named test… that is no suite, and an `#if` block, whose contents are not judged
        for (entry, declaration) in [("Factory.testValue, Factory.make", "final class Factory { func testValue(_ x: Int) {}\n static func make() -> Int { 1 } }"),
                                     ("#if DEBUG", "#if DEBUG\nlet verbose = true\n#endif")] {
            guard case let .all(reasons) = select(["AppTests/Changed.swift"], declaration) else { Issue.record("\(declaration) was left out"); continue }
            #expect(reasons == ["AppTests/Changed.swift declares \(entry) besides its suites, which other files can use: a suite that is not selected may use it"], "\(reasons)")
        }
        guard case let .all(root) = select(["AppTests/Changed.swift"], "final class SubTests: Root {}") else { Issue.record("a class under Root was left out"); return }
        #expect(root.contains { $0.contains("declares the class SubTests") }, "\(root)")
        // Every type of the fixed lists that the file extends with methods named test…, and the files after it
        guard case let .all(framework) = select(["AppTests/AGone.swift", "AppTests/Framework.swift", "AppTests/Protocol.swift", "AppTests/ZHelper.swift"]) else {
            Issue.record("a framework extension chose suites"); return
        }
        #expect(framework.count == 3, "\(framework)")
        #expect(framework.first?.contains("to NSObject, XCTestCase:") == true, "\(framework)")
        #expect(framework.dropFirst().first?.contains("adds methods named test… to Comparable") == true, "\(framework)")
        #expect(framework.last?.hasPrefix("AppTests/ZHelper.swift") == true, "\(framework)")
    }

    /// `--stop-when-gate-decided`: the gates' result is decided when no result of the mutants still to come can change it.
    @Test func aGateIsDecidedWhenTheMutantsStillToComeCannotChangeIt() {
        let results = ConfigJournalAndReportTests.report([(.killed, "A.swift"), (.killed, "A.swift"), (.survived, "A.swift"), (.notReached, "B.swift")]).results
        // --fail-on-survived: the first undetected mutant decides it; an accepted one does not count
        #expect(Gate(failOnSurvived: true).decided(results: results, pending: 10, accepted: [])?.hasPrefix("fails: --fail-on-survived") == true)
        let accepted = Set(results.filter { $0.status.isUndetected }.map(\.mutant.key))
        #expect(Gate(failOnSurvived: true).decided(results: results, pending: 10, accepted: accepted) == nil)
        // --fail-under: 2 detected, 2 undetected so far. With 2 to come: 33.3% at least, 66.7% at most
        #expect(Gate(failUnder: 30).decided(results: results, pending: 2, accepted: [])?.hasPrefix("passes: --fail-under") == true)
        #expect(Gate(failUnder: 70).decided(results: results, pending: 2, accepted: [])?.hasPrefix("fails: --fail-under") == true)
        #expect(Gate(failUnder: 50).decided(results: results, pending: 2, accepted: []) == nil)
        // A pass of --fail-under is not decided while another gate can still fail
        var both = Gate(failUnder: 30)
        both.earlierUndetected = Set(results.filter { $0.status.isUndetected }.map(\.mutant.key))
        #expect(both.decided(results: results, pending: 2, accepted: []) == nil)
        // --baseline-report: an undetected mutant that the earlier report did not have, in a file it examined
        var baseline = Gate()
        baseline.earlierUndetected = []
        baseline.earlierFiles = ["A.swift"]
        #expect(baseline.decided(results: results, pending: 5, accepted: [])?.hasPrefix("fails: --baseline-report, A.swift") == true)
        baseline.earlierFiles = ["C.swift"]
        #expect(baseline.decided(results: results, pending: 5, accepted: []) == nil)
    }

    /// The tally counts each mutant once, by its id, and leaves out what the score leaves out.
    @Test func theTallyCountsEachMutantOnce() {
        let killed = MutantResult(mutant: ConfigJournalAndReportTests.mutant(0), status: .killed, killedBy: ["T/t()"], durationSeconds: nil, attempts: 0, detail: nil)
        let survived = MutantResult(mutant: ConfigJournalAndReportTests.mutant(1), status: .survived, killedBy: [], durationSeconds: nil, attempts: 1, detail: nil)
        var again = killed
        again.status = .survived
        let tally = Gate.Tally([killed, again, survived] + [MutantStatus.runnerError, .notActivated, .compileError, .accepted].enumerated().map {
            MutantResult(mutant: ConfigJournalAndReportTests.mutant(2 + $0.offset), status: $0.element, killedBy: [], durationSeconds: nil, attempts: 0, detail: nil)
        }, accepted: [])
        #expect(tally.detected == 1)
        #expect(tally.undetected.map(\.mutant.id) == [1])
        #expect(tally.score == 0.5)
        #expect(Gate.Tally([survived], accepted: [survived.mutant.key]).score == nil)
        // The final score counts the same way, and the gate decides from either form alike
        let report = ConfigJournalAndReportTests.report([(.killed, "A.swift"), (.survived, "A.swift"), (.notReached, "B.swift"), (.runnerError, "B.swift")])
        #expect(report.score == Gate.Tally(report.results, accepted: []).score)
        #expect(Gate(failUnder: 50).decided(tally: Gate.Tally(report.results, accepted: []), pending: 1)
                == Gate(failUnder: 50).decided(results: report.results, pending: 1, accepted: []))
    }

    /// The time of the mutant phase by its parts, largest first (a user asked where four hours had gone).
    @Test func theBreakdownSaysWhereTheTimeWent() {
        let breakdown = RunDurations.Breakdown(
            startupRunSeconds: 1860, startupRunProcesses: 1, wholeSelectionSeconds: 7080, wholeSelectionMutants: 7,
            wholeSelectionReasons: ["launch": 4, "uneven": 3], ownTestsSeconds: 1320, ownTestsMutants: 9, recheckSeconds: 0, recheckMutants: 0,
            controlSeconds: 540, finalBaselineSeconds: 900, lostProcesses: 5, otherSeconds: 1020, totalSeconds: 12720)
        #expect(breakdown.line == "time of the mutant phase and the final baseline 3h32m: mutants run alone against all tests 1h58m (7: 4 evaluated before the tests, 3 evaluated unequally often); runs without mutants at the start of shared processes 31m00s (1); mutants run alone against their own tests 22m00s (9; 5 shared processes lost to crashes or hangs); final baseline 15m00s; runs without mutants between mutants 9m00s; the rest 17m00s (mutants in shared processes, starting processes)")
        // Without narrowing every mutant runs all tests: no reasons
        let plain = RunDurations.Breakdown(startupRunSeconds: 0, startupRunProcesses: 0, wholeSelectionSeconds: 12, wholeSelectionMutants: 6,
                                           wholeSelectionReasons: ["selection": 6], ownTestsSeconds: 0, ownTestsMutants: 0, recheckSeconds: 0, recheckMutants: 0,
                                           controlSeconds: 5, finalBaselineSeconds: 0, lostProcesses: 0, otherSeconds: 0, totalSeconds: 16)
        #expect(plain.line == "time of the mutant phase and the final baseline 16s: mutants run alone against all tests 12s (6); runs without mutants between mutants 5s")
        var stopped = plain
        stopped.wholeSelectionStopped = 4
        #expect(stopped.line.contains("mutants run alone against all tests 12s (6; 4 stopped at the first failing test)"))
        // Every suite reaches them (#187): not taken for tests that are not known
        var allSuites = plain
        allSuites.wholeSelectionReasons = ["allSuites": 5, "unnarrowed": 1]
        #expect(allSuites.line.contains("mutants run alone against all tests 12s (6: 5 reached by every suite, 1 tests not known)"))
    }

    /// A run of all selected tests that the driver stopped at its first failing test: Killed on the same conditions as
    /// a run to the end (the switch evaluated as active, a failing test), and nothing else is taken from it.
    @Test func aRunStoppedAtItsFirstFailureIsKilledOnTheSameEvidence() {
        let failed = TestSummary(result: "Failed", totalTestCount: 312, passedTests: 311, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                 failures: [.init(test: "CartTests/testTotal()", message: "failed with the mutant on; the run was stopped here")])
        var observation = MutantObservation(key: "k", id: 3, attempt: 1, exitStatus: 1, timedOut: false, summary: failed, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 40, timeoutSeconds: 900)
        let baseline = BaselineEvidence(testCount: 6904, passedTests: 6904, skippedTests: 0)
        // Without the mark, fewer tests than the baseline's is not a verdict
        #expect(Judgement.classify(observation, baseline: baseline).status == .runnerError)
        observation.stoppedAtFirstFailure = true
        let judged = Judgement.classify(observation, baseline: baseline)
        #expect(judged.status == .killed)
        #expect(judged.killedBy == ["CartTests/testTotal()"])
        #expect(judged.detail == "CartTests/testTotal() failed; the run of all selected tests was stopped at its first failing test (312 of 6904 tests had run)")
        // The switch was not evaluated as active: not the mutant's doing
        var inactive = observation
        inactive.activated = false
        #expect(Judgement.classify(inactive, baseline: baseline).status != .killed)
        // A run that ran out of time is not a stopped failure
        var timedOut = observation
        timedOut.timedOut = true
        #expect(Judgement.classify(timedOut, baseline: baseline).status != .killed)
    }

    /// The heartbeat of a quiet phase, and what a log shows of a build and of a run of tests.
    @Test func aQuietPhaseSaysHowFarItHasGot() throws {
        #expect(RunProgress.heartbeatLine(phase: "build", elapsed: 482, hint: "1,204 source files compiled so far") == "build: still running after 8m02s (1,204 source files compiled so far)")
        #expect(RunProgress.heartbeatLine(phase: "baseline", elapsed: 59.6, hint: nil) == "baseline: still running after 1m00s")
        let directory = Scratch.unique("xcmutate-progress")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let build = directory.appendingPathComponent("build.log")
        try """
        SwiftCompile normal arm64 Compiling\\ Cart.swift /src/App/Cart.swift (in target 'App' from project 'App')
        SwiftCompile normal arm64 /src/App/Cart.swift (in target 'App' from project 'App')
        SwiftCompile normal arm64 /src/App/Price.swift (in target 'App' from project 'App')
        CompileC /dd/Legacy.o /src/App/Legacy.m normal arm64 objective-c com.apple.compilers.llvm.clang.1_0.compiler
        Ld /dd/App normal
        """.write(to: build, atomically: true, encoding: .utf8)
        #expect(RunProgress.compiledFiles(inLog: build.path) == 3)
        #expect(RunProgress.buildHint(inLog: build.path, swiftPM: false) == "3 source files compiled so far")
        // swift build writes no SwiftCompile lines: its last [n / m] line (with or without spaces) gives the steps
        let swiftBuild = directory.appendingPathComponent("swift-build.log")
        try "Building for debugging...\n".write(to: swiftBuild, atomically: true, encoding: .utf8)
        #expect(RunProgress.buildHint(inLog: swiftBuild.path, swiftPM: true) == nil)
        try """
        [0/1] Planning build
        Building for debugging...
        [12/2868] Compiling NIOCore ByteBuffer.swift
        [2860 / 2868] VaporTests-product
        warning: 'vapor': something
        [Pre-planning 1 / 653]
        [Computing dependencies]
        """.write(to: swiftBuild, atomically: true, encoding: .utf8)
        #expect(RunProgress.buildSteps(inLog: swiftBuild.path)! == (2860, 2868))
        #expect(RunProgress.buildHint(inLog: swiftBuild.path, swiftPM: true) == "2860 of 2868 build steps done so far")
        #expect(RunProgress.buildHint(inLog: directory.appendingPathComponent("none.log").path, swiftPM: true) == nil)
        let tests = directory.appendingPathComponent("baseline.log")
        try """
        Test Case '-[AppTests.CartTests testTotal]' started.
        Test Case '-[AppTests.CartTests testTotal]' passed (0.003 seconds).
        Test Case '-[AppTests.CartTests testEmpty]' failed (0.010 seconds).
        ◇ Test totals() started.
        \u{200B}✔ Test totals() passed after 0.001 seconds.
        ✘ Test empty() recorded an issue at CartTests.swift:3:5: Expectation failed
        ✘ Test empty() failed after 0.002 seconds with 1 issue.
        ✔ Test run with 2 tests in 0 suites passed after 0.004 seconds.
        """.write(to: tests, atomically: true, encoding: .utf8)
        #expect(RunProgress.testProgress(inLogs: [tests.path])?.ended == 4)
        #expect(RunProgress.testProgress(inLogs: [tests.path])?.text("so far") == "4 tests ended so far")
        // swift test --parallel: one line when a test's process has ended, with the number of XCTest tests
        let parallel = directory.appendingPathComponent("parallel.log")
        try """
        [0/1] Planning build
        [1/8321] Testing SwiftFormatTests.ArgumentsTests/testParseArguments
        [2/8321] Testing SwiftFormatTests.ArgumentsTests/testParseFlags
        [4743/8321] Testing SwiftFormatTests.RedundantParensTests/testNoDoubleSpaceWhenRemovingParens2
        """.write(to: parallel, atomically: true, encoding: .utf8)
        let measured = RunProgress.testProgress(inLogs: [parallel.path])
        #expect(measured?.ended == 4743)
        #expect(measured?.text("so far") == "4743 of 8321 tests ended so far")
        #expect(measured?.text("when it was stopped") == "4743 of 8321 tests had ended when it was stopped")
        // With Swift Testing beside it (the logs of --select-tests reach), and a log that does not exist
        let traced = RunProgress.testProgress(inLogs: [parallel.path, tests.path, directory.appendingPathComponent("missing.log").path])
        #expect(traced?.text("so far") == "4745 tests ended so far, 4743 of the 8321 XCTest tests among them")
        // A log that names no test yet is not a measured zero; one that names a test that has not ended is
        let starting = directory.appendingPathComponent("starting.log")
        try "[0/1] Planning build\n◇ Test run started.\n↳ Testing Library Version: 2403\n".write(to: starting, atomically: true, encoding: .utf8)
        #expect(RunProgress.testProgress(inLogs: [starting.path])?.text("so far") == "no test is named in the log yet")
        #expect(RunProgress.testProgress(inLogs: [starting.path])?.text("when it was stopped") == "no test was named in the log")
        try "Test Case '-[AppTests.CartTests testTotal]' started.\n".write(to: starting, atomically: true, encoding: .utf8)
        #expect(RunProgress.testProgress(inLogs: [starting.path])?.text("so far") == "0 tests ended so far")
        #expect(RunProgress.testProgress(inLogs: [directory.appendingPathComponent("none.log").path]) == nil)
        // The logs of a run: the parts when they exist, else the log; the trace with --select-tests reach
        let log = directory.appendingPathComponent("run.log").path
        #expect(RunProgress.testLogs(log) == [log])
        #expect(RunProgress.testLogs(log, trace: "/w/traces/run.trace") == [log, "/w/traces/run.trace"])
        try "".write(toFile: directory.appendingPathComponent("run.xctest.log").path, atomically: true, encoding: .utf8)
        try "".write(toFile: directory.appendingPathComponent("run.swift-testing.log").path, atomically: true, encoding: .utf8)
        #expect(RunProgress.testLogs(log) == [directory.appendingPathComponent("run.xctest.log").path, directory.appendingPathComponent("run.swift-testing.log").path])
        // XCTest's lines in the trace and SwiftPM's [n/m] lines for the same tests: counted once
        let trace = directory.appendingPathComponent("run.trace")
        try "Test Case '-[A.B testA]' passed (0.001 seconds).\nTest Case '-[A.B testB]' passed (0.001 seconds).\n".write(to: trace, atomically: true, encoding: .utf8)
        try "[1/2] Testing A.B/testA\n[2/2] Testing A.B/testB\n".write(to: parallel, atomically: true, encoding: .utf8)
        #expect(RunProgress.testProgress(inLogs: [parallel.path, trace.path])?.text("so far") == "2 of 2 tests ended so far")
        // xcodebuild's log and a trace that started later, both with XCTest and Swift Testing lines of the same tests:
        // each test once (the log has them all)
        try """
        Test Case '-[A.B testB]' passed (0.001 seconds).
        ✔ Test totals() passed after 0.001 seconds.
        """.write(to: trace, atomically: true, encoding: .utf8)
        #expect(RunProgress.testProgress(inLogs: [tests.path, trace.path])?.text("so far") == "4 tests ended so far")
        #expect(RunProgress.compiledFiles(inLog: directory.appendingPathComponent("none.log").path) == nil)
    }

    /// A host that ended with an uncaught exception while xcodebuild had not yet said that it restarts it (seen on a
    /// busy Mac: the run was stopped by a limit and was a Timeout). The host's own line is evidence of a crash; a line
    /// of another process, or one without the prefix that names the process, is not.
    @Test func theHostsOwnLastWordsMakeACrash() {
        let hosts: Set<String> = ["App"]
        let log = """
        2026-11-26 13:46:18.113582+0900 App[50059:234069179] [Setup] started
        ◇ Test "totals" started.
        ✘ Test "totals" recorded an issue at CalculatorTests.swift:212:20: Expectation failed
        ◇ Test "raw value for an unknown factor" started.
        2026-11-26 13:46:19.126428+0900 App[50059:234069962] *** Terminating app due to uncaught exception 'NSDecimalNumberOverflowException', reason: 'NSDecimalNumber overflow exception'
        *** First throw call stack:
        (
        	0   CoreFoundation                      0x00000001c02896e8 __exceptionPreprocess + 172
        )
        libc++abi: terminating due to uncaught exception of type NSException
        """
        #expect(LogWatch.terminationLine(in: log, hosts: hosts)?.contains("App[50059:234069962] *** Terminating app due to uncaught exception 'NSDecimalNumberOverflowException'") == true)
        // A test that started afterwards: the host went on (the line was another process's, or text a test printed)
        #expect(LogWatch.terminationLine(in: log + "\n◇ Test \"next\" started.", hosts: hosts) == nil)
        #expect(LogWatch.terminationLine(in: log + "\n\u{200B}✔ Test \"next\" passed after 0.001 seconds.", hosts: hosts) == nil)
        // The same line from another process of the same executable (a Swift Testing exit test runs in a child process)
        let child = log.replacingOccurrences(of: "App[50059:234069962] *** Terminating", with: "App[50071:234069990] *** Terminating")
        #expect(LogWatch.terminationLine(in: child, hosts: hosts) == nil)
        // From a process that is not the host, or without the prefix that names the process
        #expect(LogWatch.terminationLine(in: log, hosts: ["Other"]) == nil)
        let unprefixed = """
        2026-11-26 13:46:18.113582+0900 App[50059:234069179] [Setup] started
        ◇ Test "exits" started.
        CalculatorTests.swift:30: Fatal error: the exit test's child stops here
        libc++abi: terminating due to uncaught exception of type NSException
        *** Terminating app due to uncaught exception 'X', reason: 'y'
        """
        #expect(LogWatch.terminationLine(in: unprefixed, hosts: hosts) == nil)
        // The agent that hosts tests without an app
        let agent = "2026-11-26 10:00:00.000 xctest[700:800] *** Terminating app due to uncaught exception 'X', reason: 'y'"
        #expect(LogWatch.terminationLine(in: agent, hosts: ["xctest"]) != nil)
    }

    /// `--shared-process auto`: shared processes when the launches they save (one per mutant) pay for their start
    /// (a launch and two runs of the tests without mutants per unit).
    @Test func sharedProcessesAreChosenWhenTheLaunchesTheySavePayForTheirStart() {
        // The fixture: launches of 5 s, tests of 0.2 s
        #expect(SharedProcessChoice.decide(mutants: 1, launchSeconds: 5, startupRunSeconds: 0.2, units: 1).used == false)
        #expect(SharedProcessChoice.decide(mutants: 2, launchSeconds: 5, startupRunSeconds: 0.2, units: 1).used == true)
        // The load fixture: 31 s of tests, so 13 mutants are not enough and 14 are
        #expect(SharedProcessChoice.decide(mutants: 13, launchSeconds: 5, startupRunSeconds: 31, units: 1).used == false)
        #expect(SharedProcessChoice.decide(mutants: 14, launchSeconds: 5, startupRunSeconds: 31, units: 1).used == true)
        // Four units need four starts
        #expect(SharedProcessChoice.decide(mutants: 14, launchSeconds: 5, startupRunSeconds: 31, units: 4).used == false)
        let choice = SharedProcessChoice.decide(mutants: 33, launchSeconds: 9, startupRunSeconds: 87, units: 1)
        #expect(choice.used == true)
        #expect(choice.reason == "shared processes: the launches they save are expected to outweigh their start (33 mutants × 9.0 s per launch = 297 s ≥ 1 unit × (2 × 87.0 s of tests without mutants + 9.0 s launch) = 183 s)")
        // With --select-tests reach the second run at the start is of the mutants' suites only
        let narrowed = SharedProcessChoice.decide(mutants: 11, launchSeconds: 9, startupRunSeconds: 87, secondRunSeconds: 0.5, units: 1)
        #expect(narrowed.used == true)
        #expect(narrowed.secondRunSeconds == 0.5)
        #expect(narrowed.reason.contains("(87.0 s + 0.5 s of tests without mutants + 9.0 s launch) = 96 s"))
        #expect(SharedProcessChoice.decide(mutants: 10, launchSeconds: 9, startupRunSeconds: 87, secondRunSeconds: 0.5, units: 1).used == false)
        // Without a launch time from the baseline there is nothing to weigh: the default mode
        #expect(SharedProcessChoice.decide(mutants: 100, launchSeconds: nil, startupRunSeconds: 1, units: 1).used == false)
    }

    /// Several units: each unit's shared process runs only its own target's tests at its start, so the tests are
    /// charged once per unit of their target, not the whole selection once per unit.
    @Test func eachUnitIsChargedTheTestsOfItsOwnTarget() throws {
        // One target: the whole selection, as with the rule for one unit
        let one = try #require(SharedProcessChoice.unitStarts(targets: ["T"], suiteSeconds: ["T/A": 2, "T/B": 29], narrowed: nil).starts)
        #expect(one == [.init(target: "T", firstSeconds: 31, secondSeconds: 31)])
        #expect(SharedProcessChoice.decide(mutants: 13, launchSeconds: 5, starts: one, narrowed: false).used
                == SharedProcessChoice.decide(mutants: 13, launchSeconds: 5, startupRunSeconds: 31, units: 1).used)
        #expect(SharedProcessChoice.decide(mutants: 14, launchSeconds: 5, starts: one, narrowed: false).used
                == SharedProcessChoice.decide(mutants: 14, launchSeconds: 5, startupRunSeconds: 31, units: 1).used)

        // Four targets of uneven size, one configuration: 46 s of tests in all
        let suites: [String: Double] = ["A/Small": 1, "B/Small": 2, "C/Medium": 3, "D/Slow": 30, "D/Slower": 10]
        let four = try #require(SharedProcessChoice.unitStarts(targets: ["A", "B", "C", "D"], suiteSeconds: suites, narrowed: nil).starts)
        #expect(four.map(\.firstSeconds) == [1, 2, 3, 40])
        #expect(four.map(\.secondSeconds) == [1, 2, 3, 40])
        // 4 × 5 s + 46 s + 46 s = 112 s: 23 mutants pay for it. Charging each unit the whole selection,
        // 4 × (2 × 46 s + 5 s) = 388 s, asked for 78
        #expect(SharedProcessChoice.decide(mutants: 22, launchSeconds: 5, starts: four, narrowed: false).used == false)
        let chosen = SharedProcessChoice.decide(mutants: 23, launchSeconds: 5, starts: four, narrowed: false)
        #expect(chosen.used == true)
        #expect(chosen.perUnit == true)
        #expect(chosen.units == 4)
        #expect(chosen.startupRunSeconds == 46)
        #expect(chosen.secondRunSeconds == nil)
        #expect(chosen.reason == "shared processes: the launches they save are expected to outweigh their start (23 mutants × 5.0 s per launch = 115 s ≥ 4 units × 5.0 s launch + 46.0 s + 46.0 s of the tests without mutants of each unit's own target = 112 s)")
        #expect(SharedProcessChoice.decide(mutants: 77, launchSeconds: 5, startupRunSeconds: 46, units: 4).used == false)

        // Two configurations of two targets: a suite's time is that of one configuration, so each target is charged
        // once in each configuration's unit
        let configurations = try #require(SharedProcessChoice.unitStarts(targets: ["A", "B", "A", "B"], suiteSeconds: ["A/S": 4, "B/S": 6], narrowed: nil).starts)
        #expect(configurations.map(\.firstSeconds) == [4, 6, 4, 6])
        #expect(SharedProcessChoice.decide(mutants: 12, launchSeconds: 5, starts: configurations, narrowed: false).reason.contains("4 units × 5.0 s launch + 20.0 s + 20.0 s"))

        // The same suite name in two targets: the identifiers name the target
        let twins = try #require(SharedProcessChoice.unitStarts(targets: ["A", "B"], suiteSeconds: ["A/Common": 1, "B/Common": 7], narrowed: nil).starts)
        #expect(twins.map(\.firstSeconds) == [1, 7])

        // A narrowed second run: the reached suites of each target; a target without one still runs all its tests
        // twice (its unit starts once to count them), and a reached suite without a time counts as the whole target
        let narrowed = try #require(SharedProcessChoice.unitStarts(targets: ["A", "B", "C", "D"], suiteSeconds: suites, narrowed: ["C/Medium", "D/Slower"]).starts)
        #expect(narrowed.map(\.secondSeconds) == [1, 2, 3, 10])
        let unknown = try #require(SharedProcessChoice.unitStarts(targets: ["C", "D"], suiteSeconds: ["C/Medium": 3, "D/Slow": 30, "D/Slower": 10], narrowed: ["D/Gone"]).starts)
        #expect(unknown.map(\.secondSeconds) == [3, 40])
        let narrowedChoice = SharedProcessChoice.decide(mutants: 20, launchSeconds: 5, starts: narrowed, narrowed: true)
        #expect(narrowedChoice.secondRunSeconds == 16)
        #expect(narrowedChoice.used == true)

        // Times that cannot be put in the units' targets: none of this, the caller keeps the whole selection per unit
        let missing = SharedProcessChoice.unitStarts(targets: ["A", "B", "E"], suiteSeconds: ["A/S": 1, "B/S": 1], narrowed: nil)
        #expect(missing.starts == nil)
        #expect(missing.unresolved == "the baseline gives no suite time for E")
        #expect(SharedProcessChoice.unitStarts(targets: ["A"], suiteSeconds: ["A/S": 1, "X/S": 1], narrowed: nil).unresolved == "the baseline's suite X/S is in none of the units' targets")
        #expect(SharedProcessChoice.unitStarts(targets: ["A"], suiteSeconds: ["S": 1], narrowed: nil).starts == nil)
        #expect(SharedProcessChoice.unitStarts(targets: [], suiteSeconds: ["A/S": 1], narrowed: nil).starts == nil)
        // Without a launch time there is nothing to weigh
        #expect(SharedProcessChoice.decide(mutants: 100, launchSeconds: nil, starts: four, narrowed: false).used == false)

        // Without suite times: the baseline after its first launch ran the tests of all units together (measured on
        // the fixture's two targets in two configurations with 5 s of tests each: 31.0 s, 6.4 s until the first test)
        let together = SharedProcessChoice.decide(mutants: 9, launchSeconds: 6.4, allUnitsTestSeconds: 24.6, units: 4)
        #expect(together.used == false)
        #expect(together.perUnit == true)
        #expect(together.reason == "one process per mutant: too few mutants for the start of a shared process to pay off (9 mutants × 6.4 s per launch = 58 s < 4 units × 6.4 s launch + 24.6 s + 24.6 s of the tests without mutants of all units together, as long as the baseline after its first launch = 75 s)")
        #expect(SharedProcessChoice.decide(mutants: 12, launchSeconds: 6.4, allUnitsTestSeconds: 24.6, units: 4).used == true)
        // Charged once per unit, the same tests asked for 35 mutants
        #expect(SharedProcessChoice.decide(mutants: 34, launchSeconds: 6.4, startupRunSeconds: 24.6, units: 4).used == false)
    }

    /// With an earlier report (#539): a detected mutant saves its run alone minus its run in a shared process, and a
    /// survivor costs its run in a shared process, since it is run again in a process of its own. The numbers are
    /// those of the load fixture: 2 configurations × 2 targets, 6 s of tests per target, 2.4 s until the first test.
    @Test func detectionsThatAnEarlierReportExpectsAreCounted() throws {
        let targets = ["A", "B", "A", "B"]
        let suites: [String: Double] = ["A/UnitA": 1, "A/LoadA": 5, "B/UnitB": 1, "B/LoadB": 5]
        let times = SharedProcessChoice.UnitTimes(targets: targets, wholeSeconds: 24, suiteSeconds: suites)
        let starts = try #require(SharedProcessChoice.unitStarts(targets: targets, suiteSeconds: suites, narrowed: nil).starts)
        // The start: 4 × 2.4 s + 24 s + 24 s = 57.6 s
        let earlier = SharedProcessChoice.decide(mutants: 15, launchSeconds: 2.4, starts: starts, narrowed: false)
        #expect(SharedProcessChoice.startSeconds(of: earlier) == 4 * 2.4 + 48)

        // A run of the whole selection launches every unit; one narrowed to a suite of A launches A's two units
        let whole = times.cost(alone: nil, shared: nil, launchSeconds: 2.4, chance: 1)
        #expect(whole == .init(alone: 4 * 2.4 + 24, inShared: 24, chance: 1))
        let narrowed = times.cost(alone: ["A/UnitA"], shared: ["A/UnitA"], launchSeconds: 2.4, chance: 0)
        #expect(narrowed == .init(alone: 2 * 2.4 + 2, inShared: 2, chance: 0))
        // A suite without a time, or in none of the targets: the whole selection
        #expect(times.cost(alone: ["A/Gone"], shared: ["X/S"], launchSeconds: 2.4, chance: 1) == whole)

        // Survivors only: each costs its run in a shared process on top of its run alone
        let survivors = try #require(SharedProcessChoice.decide(costs: Array(repeating: times.cost(alone: nil, shared: nil, launchSeconds: 2.4, chance: 0), count: 4),
                                                               earlier: earlier, trustSurvivors: false, source: "base.json"))
        #expect(survivors.used == false)
        #expect(survivors.expectedDetections == 0)
        #expect(abs((survivors.savingSeconds ?? 0) + 96) < 1e-9)
        // Trusted survivors are not run again: each saves its launches, 4 × 9.6 s
        let trusted = try #require(SharedProcessChoice.decide(costs: Array(repeating: times.cost(alone: nil, shared: nil, launchSeconds: 2.4, chance: 0), count: 4),
                                                             earlier: earlier, trustSurvivors: true, source: "base.json"))
        #expect(abs((trusted.savingSeconds ?? 0) - 38.4) < 1e-9)
        #expect(trusted.reason.contains("each mutant's run alone − its run in a shared process ="))

        // Detected mutants against the whole selection (--select-tests none): 9.6 s each, so 5 do not pay for the
        // start of 57.6 s and 6 do (the earlier rule, one launch of 2.4 s per mutant, asked for 24)
        let detected = times.cost(alone: nil, shared: nil, launchSeconds: 2.4, chance: 1)
        #expect(try #require(SharedProcessChoice.decide(costs: Array(repeating: detected, count: 5), earlier: earlier, trustSurvivors: false, source: "b")).used == false)
        #expect(try #require(SharedProcessChoice.decide(costs: Array(repeating: detected, count: 6), earlier: earlier, trustSurvivors: false, source: "b")).used == true)
        let seven = try #require(SharedProcessChoice.decide(costs: Array(repeating: detected, count: 7), earlier: earlier, trustSurvivors: false, source: "base.json"))
        #expect(seven.used == true)
        #expect(seven.expectedDetections == 7)
        #expect(seven.units == 4)
        #expect(seven.reason == "shared processes: what they save on the mutants, with the detections that an earlier report expects, outweighs their start (7 mutants, 7.0 expected to be detected from base.json: each mutant's run alone − its run in a shared process − (1 − its chance of detection) × its run alone again, as a survivor = 67 s ≥ 58 s for the start)")

        // --select-tests reach: 4 mutants that only a shared process narrows (one test reaches each), all detected;
        // a run alone is of the whole selection, a run in a shared process of one suite in two units
        let reach = times.cost(alone: nil, shared: ["B/UnitB"], launchSeconds: 2.4, chance: 1)
        let four = try #require(SharedProcessChoice.decide(costs: Array(repeating: reach, count: 4), earlier: earlier, trustSurvivors: false, source: "b"))
        #expect(four.used == true)
        #expect(abs((four.savingSeconds ?? 0) - 4 * (33.6 - 2)) < 1e-9)
        // Half of them expected to survive: each survivor costs its 2 s in a shared process
        let half = [reach, reach, times.cost(alone: nil, shared: ["B/UnitB"], launchSeconds: 2.4, chance: 0), times.cost(alone: nil, shared: ["B/UnitB"], launchSeconds: 2.4, chance: 0)]
        let mixed = try #require(SharedProcessChoice.decide(costs: half, earlier: earlier, trustSurvivors: false, source: "b"))
        #expect(mixed.used == true)
        #expect(abs((mixed.savingSeconds ?? 0) - (2 * 31.6 - 4)) < 1e-9)

        // Nothing to weigh without a launch
        var noLaunch = earlier
        noLaunch.launchSeconds = 0
        #expect(SharedProcessChoice.decide(costs: [detected], earlier: noLaunch, trustSurvivors: false, source: "b") == nil)
    }

    /// The edges of the rule with chances: a saving equal to the start, and the suites that a unit's time is charged for.
    @Test func theRuleWithChancesAtItsEdges() throws {
        let targets = ["A", "B"]
        let suites: [String: Double] = ["A/S": 1, "B/S": 1]
        let starts = try #require(SharedProcessChoice.unitStarts(targets: targets, suiteSeconds: suites, narrowed: nil).starts)
        let earlier = SharedProcessChoice.decide(mutants: 2, launchSeconds: 0.5, starts: starts, narrowed: false)
        let start = SharedProcessChoice.startSeconds(of: earlier)
        // A saving equal to the start pays for it; one a little smaller does not
        let even = try #require(SharedProcessChoice.decide(costs: [.init(alone: start, inShared: 0, chance: 1)], earlier: earlier, trustSurvivors: false, source: "b"))
        #expect(even.savingSeconds == start)
        #expect(even.used == true)
        let short = try #require(SharedProcessChoice.decide(costs: [.init(alone: start - 0.25, inShared: 0, chance: 1)], earlier: earlier, trustSurvivors: false, source: "b"))
        #expect(short.used == false)

        // One unit: its suites are charged whether or not they carry the target's name
        let one = SharedProcessChoice.UnitTimes(targets: ["A"], wholeSeconds: 10, suiteSeconds: ["Suite": 3])
        #expect(one.narrowed(["Suite"])?.seconds == 3)
        #expect(one.narrowed(["Suite"])?.units == 1)
        // Several units: a suite with a time that is in none of the targets makes the selection the whole one
        let two = SharedProcessChoice.UnitTimes(targets: targets, wholeSeconds: 10, suiteSeconds: ["A/S": 1, "X/S": 2])
        #expect(two.narrowed(["A/S", "X/S"]) == nil)
        #expect(two.cost(alone: ["A/S", "X/S"], shared: ["A/S", "X/S"], launchSeconds: 0.5, chance: 1) == .init(alone: 2 * 0.5 + 10, inShared: 10, chance: 1))
    }

    /// The chance that a mutant is detected, from the verdicts of an earlier report.
    @Test func theChanceOfADetectionComesFromTheEarlierVerdicts() throws {
        func result(_ key: String, _ status: String) -> [String: Any] { ["status": status, "mutant": ["key": key]] }
        var results: [[String: Any]] = [result("a.swift::f()::boundary::1", "Killed"), result("a.swift::f()::boundary::2", "Survived"),
                                        result("a.swift::f()::boundary::3", "Accepted"), result("a.swift::f()::boundary::4", "Crash"),
                                        result("a.swift::f()::boundary::5", "NotReached"), result("a.swift::f()::boundary::6", "RunnerError")]
        let data = try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version, "results": results])
        let few = try #require(SharedProcessChoice.EarlierVerdicts.read(data, source: "base.json"))
        // Only detected and undetected verdicts count
        #expect(few.byKey.count == 4)
        #expect(few.chance(key: "a.swift::f()::boundary::1") == 1)
        #expect(few.chance(key: "a.swift::f()::boundary::2") == 0)
        #expect(few.chance(key: "a.swift::f()::boundary::3") == 0)
        #expect(few.chance(key: "a.swift::f()::boundary::4") == 1)
        // Without its own verdict, fewer than 20 verdicts of its file and in all: no chance
        #expect(few.chance(key: "a.swift::f()::boundary::5") == nil)
        #expect(few.chance(key: "a.swift::g()::boundary::9") == nil)

        // 20 verdicts of b.swift, 15 of them detected; 5 of c.swift, none detected
        for index in 0..<20 { results.append(result("b.swift::h()::boundary::\(index)", index < 15 ? "Killed" : "Survived")) }
        for index in 0..<5 { results.append(result("c.swift::k()::boundary::\(index)", "Survived")) }
        let many = try #require(SharedProcessChoice.EarlierVerdicts.read(try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version, "results": results]), source: "b"))
        #expect(many.chance(key: "b.swift::h()::boundary::new") == 0.75)
        // A file with fewer verdicts, or a new one: the share of the whole report, 17 of 29
        #expect(many.chance(key: "c.swift::k()::boundary::new") == 17.0 / 29)
        #expect(many.chance(key: "d.swift::new()::boundary::1") == 17.0 / 29)

        // Exactly 20 verdicts in all, none of their files with 20: the share of the whole report; 19: no chance
        func spread(_ count: Int) -> [[String: Any]] { (0..<count).map { result("f\($0 % 2).swift::m()::boundary::\($0)", $0 < 5 ? "Killed" : "Survived") } }
        let twenty = try #require(SharedProcessChoice.EarlierVerdicts.read(try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version, "results": spread(20)]), source: "b"))
        #expect(twenty.chance(key: "f0.swift::m()::boundary::new") == 0.25)
        let nineteen = try #require(SharedProcessChoice.EarlierVerdicts.read(try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version, "results": spread(19)]), source: "b"))
        #expect(nineteen.chance(key: "f0.swift::m()::boundary::new") == nil)

        // Not a report, keys of another scheme, or no verdict at all: nothing
        #expect(SharedProcessChoice.EarlierVerdicts.read(Data("{}".utf8), source: "b") == nil)
        #expect(SharedProcessChoice.EarlierVerdicts.read(try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version + 1, "results": results]), source: "b") == nil)
        #expect(SharedProcessChoice.EarlierVerdicts.read(try JSONSerialization.data(withJSONObject: ["keyVersion": MutantKeyScheme.version, "results": [result("x::y::z::1", "NotReached")]]), source: "b") == nil)
    }

    /// The edges of the per-unit rule: a saving equal to the start pays for it, the second run's time is reported only
    /// when it was narrowed, and a launch time of zero or none leaves nothing to weigh.
    @Test func thePerUnitRuleAtItsEdges() throws {
        let starts: [SharedProcessChoice.UnitStart] = [.init(target: "A", firstSeconds: 3, secondSeconds: 1), .init(target: "B", firstSeconds: 5, secondSeconds: 2)]
        // 2 units × 2 s + 8 s + 8 s = 20 s, saved by exactly 10 mutants × 2 s
        let even = SharedProcessChoice.decide(mutants: 10, launchSeconds: 2, starts: starts.map { .init(target: $0.target, firstSeconds: $0.firstSeconds, secondSeconds: $0.firstSeconds) }, narrowed: false)
        #expect(even.used == true)
        #expect(even.reason.contains("= 20 s ≥ 2 units"))
        #expect(even.secondRunSeconds == nil)
        let reached = SharedProcessChoice.decide(mutants: 100, launchSeconds: 2, starts: starts, narrowed: true)
        #expect(reached.used == true)
        #expect(reached.secondRunSeconds == 3)
        #expect(SharedProcessChoice.decide(mutants: 1, launchSeconds: 2, starts: starts, narrowed: true).secondRunSeconds == 3)
        #expect(SharedProcessChoice.decide(mutants: 1, launchSeconds: 2, starts: starts, narrowed: false).secondRunSeconds == nil)

        // No launch to weigh: one process per mutant, still marked as charged per unit
        for launch in [nil, 0.0] as [Double?] {
            let none = SharedProcessChoice.decide(mutants: 100, launchSeconds: launch, starts: starts, narrowed: false)
            #expect(none.used == false)
            #expect(none.perUnit == true)
            #expect(none.secondRunSeconds == nil)
            #expect(none.reason.contains("does not show what a launch of the test host costs"))
            #expect(SharedProcessChoice.decide(mutants: 100, launchSeconds: launch, starts: starts, narrowed: true).secondRunSeconds == 3)
        }

        // Without suite times nothing is narrowed, so no second run is reported
        #expect(SharedProcessChoice.decide(mutants: 100, launchSeconds: 6.4, allUnitsTestSeconds: 24.6, units: 4).secondRunSeconds == nil)

        // No unit at all: nothing to charge, with the reason
        let empty = SharedProcessChoice.unitStarts(targets: [], suiteSeconds: [:], narrowed: nil)
        #expect(empty.starts == nil)
        #expect(empty.unresolved == "no unit is known")
    }

    /// A choice that an earlier version wrote (without `perUnit`) is still read on --resume.
    @Test func aSavedChoiceWithoutPerUnitIsRead() throws {
        let old = #"{"used":true,"mutants":3,"launchSeconds":5,"startupRunSeconds":1,"units":1,"reason":"r"}"#
        let choice = try JSONDecoder().decode(RunDurations.SharedProcessChoice.self, from: Data(old.utf8))
        #expect(choice.used == true)
        #expect(choice.perUnit == nil)
        #expect(choice.secondRunSeconds == nil)
    }

    /// A host that the tool started and that a test sent to the background: runningboardd ends it when a background
    /// task has not finished (seen on an app with 6,900 tests: the code without a number in parentheses was not
    /// recognized, and the warning said only that simctl does not say how the app ended).
    @Test func aHostEndedInTheBackgroundIsNamedAsSuch() {
        let log = """
        2026-11-26 14:27:55.331 Df SpringBoard[66366:dfada32] [com.apple.FrontBoard:Process] [app<dev.example.App>:71837] Setting process visibility to: Background
        2026-11-26 14:30:11.329 Df runningboardd[66381:dfb2e43] [com.apple.runningboard:process] [app<dev.example.App((null))>:71837] Terminating with context: <RBSTerminateContext| code:0x2182BAD2 explanation:Timed-out waiting for process [app<dev.example.App((null))>:71837] to invalidate assertion with identifier 66381-71837-3581 and explanation 'Shared Background Assertion 0 for dev.example.App'.>
        2026-11-26 14:30:11.343 Df SpringBoard[66366:dfac20d] [com.apple.FrontBoard:Process] [app<dev.example.App>:71837] Process exited: <RBSProcessExitContext| specific, status:<RBSProcessExitStatus| domain:runningboard(15) code:0x2182bad2>>.
        """
        let lines = SharedProcess.exitLines(inLog: log, processID: 71837)
        #expect(lines.count == 3)
        #expect(SharedProcess.exitReason(in: lines) == "domain:runningboard(15) code:0x2182bad2 (the system ended the app because a background task did not complete in time)")

        var events = SharedProcess.Events()
        for line in ["HELLO 71837 1", "NOTE foreground 1795671916.8\t-[ATests testOpen]", "CONTROL 1 ok 26 50.3", "NOTE background 1795671967.1\t-[ATests testOpen]", "NOTE activities: allowed"] {
            events.consume(line)
        }
        #expect(events.appStates.map(\.state) == ["foreground", "background"])
        #expect(events.appStates.last?.test == "-[ATests testOpen]")
        #expect(events.appStates.last?.time == Date(timeIntervalSince1970: 1795671967.1))
        let cause = SharedProcess.backgroundCause(events.appStates)
        #expect(cause?.contains("went to the background at ") == true)
        #expect(cause?.contains("while -[ATests testOpen] ran") == true)
        #expect(cause?.contains("0x2182bad2") == true)
        // Back in front at the end: not the cause
        events.consume("NOTE foreground 1795671970.0")
        #expect(SharedProcess.backgroundCause(events.appStates) == nil)
        #expect(SharedProcess.backgroundCause([]) == nil)
    }

    /// What an agent that followed the guide asked for: the result of every key in the report for agents (a run
    /// with --only gave counts only), the candidates that were left out with the reason, the scope as it is, and no
    /// line about files that were not mutated when those are only tests.
    /// A report of part of the selection says so (#91): an empty gap list of a shard, a sample or a run that was cut
    /// short must not be read as a clean run.
    @Test func theReportForAgentsSaysWhenItCoversOnlyPartOfTheSelection() throws {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        var agent = AgentReport(report: report)
        #expect(agent.complete && agent.incompleteReasons == nil && agent.sampling == nil && agent.shard == nil)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
        #expect(json["complete"] as? Bool == true)
        #expect(json["incompleteReasons"] == nil && json["sampling"] == nil && json["shard"] == nil)

        report.shard = RunReport.Shard(index: 2, count: 3, candidates: 9, candidatesDigest: "x")
        agent = AgentReport(report: report)
        #expect(!agent.complete && agent.incompleteReasons == ["shard"])
        #expect(agent.shard?.index == 2 && agent.shard?.count == 3 && agent.shard?.candidates == 9)
        json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
        #expect(json["complete"] as? Bool == false)
        #expect((json["shard"] as? [String: Any])?["candidates"] as? Int == 9)
        #expect(json["shard"].flatMap { ($0 as? [String: Any])?["candidatesDigest"] } == nil)

        report.shard = nil
        report.sampling = RunReport.Sampling(limit: 1, candidates: 4, omittedKeys: ["a", "b", "c"])
        agent = AgentReport(report: report)
        #expect(agent.incompleteReasons == ["sampled"])
        #expect(agent.sampling?.limit == 1 && agent.sampling?.candidates == 4 && agent.sampling?.omittedCount == 3)

        report.sampling = nil
        report.interrupted = true
        report.pendingKeys = ["a"]
        #expect(AgentReport(report: report).incompleteReasons == ["interrupted"])
        report.timeLimitReached = true
        #expect(AgentReport(report: report).incompleteReasons == ["timeLimit"])
        report.timeLimitReached = nil
        report.gateDecidedEarly = true
        #expect(AgentReport(report: report).incompleteReasons == ["gateDecided"])

        report.interrupted = false
        report.gateDecidedEarly = nil
        report.pendingKeys = []
        report.results[0].status = .runnerError
        #expect(AgentReport(report: report).incompleteReasons == ["unevaluated"])
        // The other conditions under which a gate ends with exit code 7 (`RunReport.unexamined`)
        report.results[0].status = .compileError
        report.results[0].collateral = true
        #expect(AgentReport(report: report).incompleteReasons == ["collateral"])
        report.results[0].status = .killed
        report.results[0].collateral = nil
        report.skippedFiles = ["App/Broken.swift": "does not parse"]
        #expect(AgentReport(report: report).incompleteReasons == ["skippedFiles"])
        report.skippedFiles = [:]
        report.warnings = [RunWarning(kind: "unknownKey", message: "x")]
        #expect(AgentReport(report: report).incompleteReasons == ["unknownKeys"])
        report.warnings = []
        #expect(AgentReport(report: report).complete)
    }

    @Test func theReportForAgentsNamesEveryMutantByKey() throws {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        report.scope = "only"
        report.ignored = [IgnoredMutant(operator: .boundary, file: "App/Cart.swift", enclosingDecl: "f()", point: ByteRange(start: 0, end: 1),
                                        start: SourcePosition(line: 2, column: 5), original: "<", replacement: "<=", reason: .pattern)]
        let agent = AgentReport(report: report)
        #expect(agent.version == 7)
        #expect(agent.scope == "only")
        #expect(agent.results.map(\.status) == ["Killed", "Survived"])
        #expect(agent.results.map(\.key) == report.results.map(\.mutant.key))
        #expect(agent.ignoredCount == 1)
        #expect(agent.ignored.first?.reason == "pattern" && agent.ignored.first?.line == 2)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
        #expect(json["selection"] == nil)
        #expect((json["results"] as? [[String: Any]])?.first?["key"] as? String == report.results[0].mutant.key)

        report.excluded.counts = ["test-code": 2]
        #expect(!TextReport.render(report).contains("files not mutated"))
        report.excluded.counts = ["test-code": 2, "generated": 1]
        #expect(TextReport.render(report).contains("  files not mutated: generated 1, test-code 2"))
    }

    /// The two limits, on real processes: one that never writes the line of a test that starts, one that writes it
    /// and goes on for too long, and one that ends in time.
    @Test func theLimitsStopAProcessThatDoesNotStartOrDoesNotEnd() async throws {
        try await withTemporaryDirectory { directory in
            let outcomes = try await Self.sideBySide([
                ("echo launching; sleep 30", LogWatch(startupLimit: 1, afterStart: 60)),
                ("echo \"Test Suite 'All tests' started\"; sleep 30", LogWatch(startupLimit: 20, afterStart: 1)),
                ("sleep 1; echo \"\u{25C7} Test run started.\"; sleep 1", LogWatch(startupLimit: 20, afterStart: 20)),
            ], in: directory)
            let (silent, endless, fine) = (outcomes[0], outcomes[1], outcomes[2])
            #expect(silent.timedOut)
            #expect(silent.watchLimit == "startup")
            #expect(silent.firstMarkerAfter == nil)
            #expect(silent.duration < 10)

            #expect(endless.timedOut)
            #expect(endless.watchLimit == "afterStart")
            #expect((endless.firstMarkerAfter ?? 99) < 5)
            #expect(endless.duration < 10)

            #expect(!fine.timedOut)
            #expect(fine.watchLimit == nil)
            #expect((fine.firstMarkerAfter ?? 0) >= 0.9)
        }
    }

    /// On a slow runner a host that had trapped 1 to 2 s into its tests took so long to go down that the limit after
    /// the first test was reached before xcodebuild wrote that it restarts the host: a Timeout in one run, a Crash in
    /// the other (#596). When a limit is reached and the log shows the host going down, the run gets as long again
    /// as that limit for the restart line; the Crash still rests on that line.
    @Test func aHostThatIsGoingDownWhenALimitIsReachedGetsTheLimitAgainForTheRestartLine() async throws {
        let start = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; "
        let fatal = "echo 'App/Tab.swift:95: Fatal error: Non paragraphStyle held in NSParagraphStyleAttributeName.'; "
        let restart = "echo \"Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\"; "
        try await withTemporaryDirectory { directory in
            let outcomes = try await Self.sideBySide([
                // The restart line comes 3 s after the trap, 1 s after the limit
                (start + fatal + "sleep 3; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // It does not come: stopped when the limit has run out a second time
                (start + fatal + "sleep 30", LogWatch(startupLimit: 20, afterStart: 1.5, stopAtCrash: true)),
                // A test started after the line: the host went on, and the limit applies as before
                (start + fatal + "echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; sleep 4; " + restart + "sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 1, stopAtCrash: true)),
                // The limit for one test
                (start + fatal + "sleep 3; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 2, stopAtCrash: true)),
                // Without stopping at a crash, nothing is waited for
                (start + fatal + "sleep 4; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 1)),
                // A test starts during the time given once more, and another such line follows: the first line was not
                // the host's end, the run is stopped, and it is not given more time for the second one
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; echo 'Fatal error: second'; sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // A byte that is not UTF-8 in the log does not hide the line
                ("printf 'binary \\377\\n'; " + start + fatal + "sleep 3; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 60, stallLimit: 2, stopAtCrash: true)),
                // The process ends on its own in the time given once more: as if stopped at the limit
                (start + fatal + "sleep 2.5; exit 0", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // A test starts after the line and the process ends right after it: stopped at the limit all the same
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; exit 0",
                 LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // A test starts after the line and then the host restarts: the limit had stopped the run before this crash
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; " + restart + "sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // The limit for one test, then a test ends after the line (the limit is set back) and the restart comes
                // only after the time given once more: stopped when that time ran out
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testSave]' passed (2.5 seconds).\"; sleep 3; " + restart + "sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 60, stallLimit: 2, stopAtCrash: true)),
                // The host restarts and the new host starts a test at once: still a crash (the log after the restart
                // line is the new host's)
                (start + fatal + "sleep 2.5; " + restart + "echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; exit 0",
                 LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // The restart line after a test exceeded the execution time allowance of a test plan: not the host going down
                (start + fatal + "sleep 2.5; echo \"<unknown>:0: error: -[AppTests.FormTests testSave] : Test exceeded execution time allowance of 1 minute\"; " + restart + "sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // The same with XCTest's and Swift Testing's own lines (#598)
                (start + fatal + "sleep 2.5; echo \"\(Self.xctestAllowance)\"; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                (start + fatal + "sleep 2.5; echo \"\(Self.swiftTestingAllowance)\"; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
            ], in: directory)
            for allowance in outcomes[13...15] {
                #expect(allowance.timedOut)
                #expect(allowance.watchLimit == "afterStart")
                #expect(allowance.hostEnding?.withdrawn == true)
            }
            let stallRanOut = outcomes[11]
            #expect(stallRanOut.timedOut)
            #expect(stallRanOut.watchLimit == "stall")
            #expect(stallRanOut.hostEnding?.withdrawn == false)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(stallRanOut, limit: 2))
            #expect(stallRanOut.duration > 3.9 && stallRanOut.duration < 5)
            let restartedAndWentOn = outcomes[12]
            #expect(restartedAndWentOn.watchLimit == "crash")
            #expect(restartedAndWentOn.hostEnding?.withdrawn == false)
            for (outcome, what) in [(outcomes[9], "ends"), (outcomes[10], "restarts")] {
                #expect(outcome.timedOut, "\(what)")
                #expect(outcome.watchLimit == "afterStart", "\(what)")
                #expect(outcome.hostEnding?.withdrawn == true, "\(what)")
                #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(outcome, limit: 2), "\(what)")
            }
            let ended = outcomes[8]
            #expect(ended.timedOut)
            #expect(ended.watchLimit == "afterStart")
            #expect(ended.hostEnding?.endedOnItsOwn == true)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(ended, limit: 2))
            #expect(RunSession.exceededLimit(ended, timeout: 60) == 2)
            let (late, never, wentOn, stall, plain) = (outcomes[0], outcomes[1], outcomes[2], outcomes[3], outcomes[4])
            let (resumed, binary, stallResumed) = (outcomes[5], outcomes[6], outcomes[7])
            // The extension that the limit for one test began is withdrawn when a test starts: that test had not ended
            // in time, and the run is stopped where the limit was reached
            #expect(stallResumed.timedOut)
            #expect(stallResumed.watchLimit == "stall")
            #expect(stallResumed.hostEnding?.withdrawn == true)
            // Stopped before the time given once more ran out. Measured from where the limit was reached, not from the
            // start: how late a busy runner sees the first test line does not count (#679)
            #expect(stallResumed.duration > 2.4 && (stallResumed.hostEnding?.afterLimit ?? 9) < 2)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(stallResumed, limit: 2))
            #expect(resumed.timedOut)
            #expect(resumed.watchLimit == "afterStart")
            #expect(resumed.hostEnding?.withdrawn == true)
            #expect(resumed.hostEnding?.line.hasSuffix("NSParagraphStyleAttributeName.") == true)
            #expect(resumed.duration > 2.4 && (resumed.hostEnding?.afterLimit ?? 9) < 2)
            // Without the limit for one test only the look at the line, once a second, sees the test that started
            #expect((resumed.hostEnding?.afterLimit ?? 0) >= 1)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(resumed, limit: 2))
            #expect(binary.watchLimit == "crash")
            #expect(binary.hostEnding != nil)
            #expect(late.watchLimit == "crash")
            #expect(late.crashedIn == "FormTests/testSave()")
            #expect(late.hostEnding?.limit == "afterStart")
            #expect(late.hostEnding?.line == "App/Tab.swift:95: Fatal error: Non paragraphStyle held in NSParagraphStyleAttributeName.")
            #expect((late.hostEnding?.afterLimit ?? 0) > 0.5 && (late.hostEnding?.afterLimit ?? 9) < 2)
            #expect(late.duration < 10)

            #expect(never.timedOut)
            #expect(never.watchLimit == "afterStart")
            #expect(never.hostEnding?.limit == "afterStart")
            #expect(never.duration > 2.9 && never.duration < 10)
            #expect((never.hostEnding?.afterLimit ?? 0) >= 1.5)

            #expect(wentOn.timedOut)
            #expect(wentOn.watchLimit == "afterStart")
            #expect(wentOn.hostEnding == nil)
            #expect(wentOn.duration < 3)

            #expect(stall.watchLimit == "crash")
            #expect(stall.hostEnding?.limit == "stall")

            #expect(plain.timedOut)
            #expect(plain.watchLimit == "afterStart")
            #expect(plain.hostEnding == nil)
            #expect(plain.duration < 3)
        }
        // The limit of the whole run
        try await withTemporaryDirectory { directory in
            let whole = try Subprocess.run(["/bin/sh", "-c", start + fatal + "sleep 3; " + restart + "sleep 30"],
                                           logPath: directory.appendingPathComponent("whole.log").path, timeout: 2, stop: .immediate,
                                           interruptedBy: nil, watch: LogWatch(stopAtCrash: true))
            #expect(whole.watchLimit == "crash")
            #expect(whole.hostEnding != nil)
            #expect(whole.hostEnding?.limit == nil)
            #expect(whole.duration < 10)
            // An extension of the limit after the first test that the check of the whole run's limit finds withdrawn:
            // stopped by the limit that was extended, where it was reached
            let noticed = try Subprocess.run(["/bin/sh", "-c", start + fatal + "sleep 4.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; sleep 30"],
                                             logPath: directory.appendingPathComponent("noticed.log").path, timeout: 4, stop: .immediate,
                                             interruptedBy: nil, watch: LogWatch(startupLimit: 20, afterStart: 3, stopAtCrash: true))
            #expect(noticed.watchLimit == "afterStart")
            #expect(noticed.hostEnding?.withdrawn == true)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(noticed, limit: 3))
        }

        #expect(LogWatch.hostEndingLine(in: "Test Case '-[T a]' started.\nlibc++abi: terminating due to uncaught exception\n") == "libc++abi: terminating due to uncaught exception")
        #expect(LogWatch.hostEndingLine(in: "Test Case '-[T a]' started.\nFatal error: one\nPrecondition failed: two\n") == "Fatal error: one")
        #expect(LogWatch.hostEndingLine(in: "\u{200B}Fatal error: x\n\u{25C7} Test load() started.\n") == nil)
        #expect(LogWatch.hostEndingLine(in: "Test Case '-[T a]' started.\nall well\n") == nil)
        #expect(LogWatch.hostEnding(in: "Test Case '-[T a]' started.\n\nFatal error: x\n")?.number == 2)
        // A test that ends after the line does not show that the host went on (Swift Testing runs tests side by side); one that starts does
        #expect(LogWatch.hostEndingLine(in: "\u{25C7} Test a() started.\nFatal error: x\n\u{2714} Test b() passed after 0.1 seconds.\n") == "Fatal error: x")
        #expect(LogWatch.hostEndingLine(in: "Fatal error: x\nTest Suite 'More' started at 2026-12-29 10:00:00.000.\n") == nil)

        // After a withdrawn extension, only the crash reports written by the time the limit was reached
        try withTemporaryDirectory { directory in
            let early = directory.appendingPathComponent("App-1.ips").path
            let late = directory.appendingPathComponent("App-2.ips").path
            let reached = Date()
            for (path, date) in [(early, reached.addingTimeInterval(-3)), (late, reached.addingTimeInterval(5))] {
                FileManager.default.createFile(atPath: path, contents: Data("{}".utf8))
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
            }
            #expect(RunSession.reports([early, late], writtenBy: reached) == [early])
        }

        // What the report says
        let watch = LogWatch(startupLimit: 48, afterStart: 35, stopAtCrash: true)
        let line = "App/Tab.swift:95: Fatal error: boom"
        #expect(RunSession.hostEndingNote(ProcessOutcome.HostEnding(line: line, limit: "afterStart", afterLimit: 12.4), crashed: true, watch: watch, timeout: 53, limitNote: nil)
                == "xcodebuild wrote that it starts the host again 12 s after the limit after the first test, 35 s had been reached; the log had \"App/Tab.swift:95: Fatal error: boom\" with no test started after it (a line that can mean that the host is going down), and the run was given as long again as that limit")
        #expect(RunSession.hostEndingNote(ProcessOutcome.HostEnding(line: line, limit: "stall", afterLimit: 20), crashed: true,
                                              watch: LogWatch(stallLimit: 20, stopAtCrash: true), timeout: 53, limitNote: nil)?.hasPrefix("xcodebuild wrote that it starts the host again 20 s after the limit for one test, 20 s had been reached;") == true)
        #expect(RunSession.hostEndingNote(ProcessOutcome.HostEnding(line: line, limit: nil, afterLimit: 53.2), crashed: false, watch: nil, timeout: 53, limitNote: nil)
                == "the run went on for more than the limit of the run, 53 s; the log had \"App/Tab.swift:95: Fatal error: boom\" with no test started after it, and in the 53 s the run was given after that, xcodebuild did not write that it starts the host again")
        #expect(RunSession.hostEndingNote(ProcessOutcome.HostEnding(line: line, limit: "afterStart", afterLimit: 35), crashed: false, watch: watch, timeout: 53, limitNote: "the note")?.hasPrefix("the note; the log had") == true)
        #expect(RunSession.hostEndingNote(ProcessOutcome.HostEnding(line: line, limit: "afterStart", afterLimit: 3, endedOnItsOwn: true), crashed: false,
                                          watch: watch, timeout: 53, limitNote: "the note")
                == "the note; the log had \"App/Tab.swift:95: Fatal error: boom\" with no test started after it, and the run, given as long again as that limit for the host to end, ended 3 s later without xcodebuild writing that it starts the host again; it counts as stopped at the limit")
        let withdrawn = ProcessOutcome.HostEnding(line: line, limit: "afterStart", afterLimit: 30.2, withdrawn: true)
        #expect(RunSession.hostEndingNote(withdrawn, crashed: true, watch: watch, timeout: 53, limitNote: nil) == nil)
        #expect(RunSession.hostEndingNote(withdrawn, crashed: false, watch: watch, timeout: 53, limitNote: "the note")
                == "the note; when it was reached, the log had \"App/Tab.swift:95: Fatal error: boom\" with no test started after it, and the run was given more time for the host to end, until the log showed 30 s later that the run went on (a test that started after that line, or a test that exceeded the execution time allowance of a test plan)")

        // The verdict: a Crash, from the restart line, whose detail says why it came after the limit
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 137, timedOut: false, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 37, timeoutSeconds: 35)
        observation.crashedIn = "FormTests/testSave()"
        observation.crashEvidence = "xcodebuild wrote that it starts the host again 2 s after the limit after the first test, 35 s had been reached; …"
        let judged = Judgement.classify(observation, baseline: BaselineEvidence(testCount: 9, passedTests: 9, skippedTests: 0))
        #expect(judged.status == .crash)
        #expect(judged.killedBy == ["FormTests/testSave()"])
        #expect(judged.detail?.hasPrefix("Crash: the test host ended unexpectedly in FormTests/testSave(): xcodebuild wrote that it starts the host again") == true)
        observation.failedBeforeCrash = true
        #expect(Judgement.classify(observation, baseline: nil).status == .killed)
    }

    /// The details of the time given once more for a host that is going down (#596): which lines show that the host
    /// went on, where the lines after the host-ending line are counted from, when the time given once more runs out
    /// with no limit exceeded any more, and which crash reports belong to the run.
    @Test func theTimeGivenOnceMoreEndsWhereItsRulesSay() async throws {
        // Only the start of a test or suite resets the line: not another line with "' started", a line that ends in
        // " started." without being a Swift Testing test, or a Swift Testing line about a test that is not its start
        #expect(LogWatch.hostEndingLine(in: "Fatal error: x\nLaunching 'Host' started\n") == "Fatal error: x")
        #expect(LogWatch.hostEndingLine(in: "Fatal error: x\nServer started.\n") == "Fatal error: x")
        #expect(LogWatch.hostEndingLine(in: "Fatal error: x\n\u{25C7} Test run with 3 tests in 1 suite\n") == "Fatal error: x")
        #expect(LogWatch.hostEndingLine(in: "Fatal error: x\n\u{25C7} Test load() started.\n") == nil)

        // A crash report written exactly one second after the run ended still belongs to it; one written later does not
        try withTemporaryDirectory { directory in
            let end = Date(timeIntervalSince1970: 1_800_000_000)
            let atTheEdge = directory.appendingPathComponent("App-1.ips").path
            let after = directory.appendingPathComponent("App-2.ips").path
            for (path, date) in [(atTheEdge, end.addingTimeInterval(1)), (after, end.addingTimeInterval(1.5))] {
                FileManager.default.createFile(atPath: path, contents: Data("{}".utf8))
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
            }
            #expect(RunSession.reports([atTheEdge, after], writtenBy: end) == [atTheEdge])
        }

        let start = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; "
        let fatal = "echo 'App/Tab.swift:95: Fatal error: boom'; "
        let restart = "echo \"Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\"; "
        let allowance = "echo \"<unknown>:0: error: -[AppTests.FormTests testSave] : Test exceeded execution time allowance of 1 minute\"; "
        try await withTemporaryDirectory { directory in
            let outcomes = try await Self.sideBySide([
                // Empty lines before the host-ending line: the line of the allowance after it is still found
                (start + "echo; echo; echo; " + fatal + "sleep 2.5; " + allowance + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // The limit for one test, then a test ends after the line (the limit is set back, and is exceeded again
                // only at about 5.5 s): stopped when the time given once more runs out, at about 4.3 s, by the limit for
                // one test, as a stop and not as a run that ended on its own
                (start + fatal + "sleep 3.5; echo \"Test Case '-[AppTests.FormTests testSave]' passed (3.5 seconds).\"; sleep 3; " + restart + "sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 60, stallLimit: 2, stopAtCrash: true)),
                // The restart line comes in the time given once more
                (start + fatal + "sleep 3; " + restart + "sleep 30", LogWatch(startupLimit: 20, afterStart: 2, stopAtCrash: true)),
                // It does not come
                (start + fatal + "sleep 30", LogWatch(startupLimit: 20, afterStart: 1.5, stopAtCrash: true)),
                // Without a limit for one test nothing is quiet, and a log without a test is not quiet either
                (start + "sleep 0.5", LogWatch(startupLimit: 20, afterStart: 20)),
                ("echo hi; sleep 0.5", LogWatch(startupLimit: 20, afterStart: 20, stallLimit: 5)),
                // A test starts after the line while the limit for one test is not reached: the look for progress, four
                // times a second, withdraws the time given once more, before the look at the line a second after it began
                (start + fatal + "sleep 2.5; echo \"Test Case '-[AppTests.FormTests testLoad]' started.\"; sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 2, stallLimit: 30, stopAtCrash: true)),
            ] + ["0", "0.005", "0.01", "0.015", "0.02", "0.025"].map { delay in (
                // The restart line in the time that the limit for one test gave once more, and the process ends at
                // once (the line is read only after the loop) or a pass of the loop after it, before the look that
                // follows the one that read the line: still a crash (a pass takes about 20 ms)
                start + fatal + "sleep 2.6; " + restart + "sleep \(delay); exit 0", LogWatch(startupLimit: 20, afterStart: 60, stallLimit: 2, stopAtCrash: true)
            ) }, in: directory)
            let (blank, setBack, late, never) = (outcomes[0], outcomes[1], outcomes[2], outcomes[3])
            #expect(outcomes[4].firstMarkerAfter != nil)
            #expect(outcomes[4].longestQuiet == nil)
            #expect(outcomes[5].firstMarkerAfter == nil)
            #expect(outcomes[5].longestQuiet == nil)
            let progressed = outcomes[6]
            #expect(progressed.watchLimit == "afterStart")
            #expect(progressed.hostEnding?.withdrawn == true)
            #expect((progressed.hostEnding?.afterLimit ?? 9) < 1)
            for restartedAndEnded in outcomes[7...] {
                #expect(restartedAndEnded.watchLimit == "crash")
                #expect(restartedAndEnded.hostEnding?.endedOnItsOwn == false)
            }
            #expect(blank.timedOut)
            #expect(blank.watchLimit == "afterStart")
            #expect(blank.hostEnding?.withdrawn == true)

            #expect(setBack.timedOut)
            #expect(setBack.watchLimit == "stall")
            #expect(setBack.hostEnding?.withdrawn == false)
            #expect(setBack.hostEnding?.endedOnItsOwn == false)
            #expect(Self.reachedWhereTheTimeGivenOnceMoreBegan(setBack, limit: 2))
            #expect(setBack.duration > 3.9 && setBack.duration < 5.2)

            #expect(late.watchLimit == "crash")
            #expect(late.hostEnding?.endedOnItsOwn == false)
            #expect(never.watchLimit == "afterStart")
            #expect(never.hostEnding?.endedOnItsOwn == false)
        }
    }

    /// Under xcodebuild a host that crashes is started again for every test that
    /// is left, and a test that waits forever was waited for as long as all tests may take. The run is stopped at
    /// the first restart (a Crash, with the test that had started last), and when one test does not end within the
    /// time that a single test may take (repeated once before it is a Timeout).
    @Test func aRunIsStoppedAtTheFirstCrashAndWhenOneTestDoesNotEnd() async throws {
        try await withTemporaryDirectory { directory in
            let crash = "echo \"Test Case '-[AppTests.FormTests testSave]' started.\"; sleep 1; echo \"Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.\"; sleep 30"
            let outcomes = try await Self.sideBySide([
                (crash, LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 30, stopAtCrash: true)),
                // Without the option the restart is waited through
                (crash.replacingOccurrences(of: "sleep 30", with: "sleep 1"), LogWatch(startupLimit: 20, afterStart: 40)),
                ("echo \"\u{25C7} Test load() started.\"; sleep 1; echo \"\u{2714} Test load() passed after 1 seconds.\"; echo \"\u{25C7} Test wait() started.\"; sleep 30",
                 LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 2)),
                // Tests that go on starting and ending are not stuck, however long the run is
                ("for i in 1 2 3 4; do echo \"Test Case '-[T t$i]' started.\"; sleep 1; done", LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 2.5)),
            ], in: directory)
            let (crashed, waited, stuck, busy) = (outcomes[0], outcomes[1], outcomes[2], outcomes[3])
            #expect(crashed.watchLimit == "crash")
            #expect(crashed.crashedIn == "FormTests/testSave()")
            #expect(crashed.runningAtStop == ["FormTests/testSave()"])
            #expect(crashed.duration < 10)
            #expect(waited.watchLimit == nil)

            #expect(stuck.watchLimit == "stall")
            #expect(stuck.crashedIn == "wait()")
            #expect(stuck.duration > 2.5 && stuck.duration < 10)
            #expect(busy.watchLimit == nil)
            #expect((busy.longestQuiet ?? 0) > 0.5 && (busy.longestQuiet ?? 9) < 2.5)
        }
        // The verdict of a run that was stopped at a crash
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 137, timedOut: false, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 12, timeoutSeconds: 71)
        observation.crashedIn = "FormTests/testSave()"
        let judged = Judgement.classify(observation, baseline: BaselineEvidence(testCount: 9, passedTests: 9, skippedTests: 0))
        #expect(judged.status == .crash)
        #expect(judged.killedBy == ["FormTests/testSave()"])
        observation.activated = false
        #expect(Judgement.classify(observation, baseline: nil).status == .runnerError)
        // A test that fails an assertion and then ends the host is Killed, as its result bundle would say
        observation.activated = true
        observation.failedBeforeCrash = true
        #expect(Judgement.classify(observation, baseline: nil).status == .killed)

        // The test that is named is one that had started and not ended where
        // the log stops, and only if it is the only one: Swift Testing runs tests side by side, and by the time the
        // log is read, tests of the restarted host have started
        let log = """
        Test Suite 'All tests' started at 2026-11-23
        Test Case '-[AppTests.A testOne]' started.
        /src/A.swift:3: error: -[AppTests.A testOne] : XCTAssertEqual failed: ("1") is not equal to ("2")
        Test Case '-[AppTests.A testOne]' failed (0.1 seconds).
        Test Case '-[AppTests.A testTwo]' started.
        """
        #expect(LogWatch.runningTests(in: log) == ["A/testTwo()"])
        #expect(!LogWatch.failed("A/testTwo()", in: log))
        #expect(LogWatch.failed("A/testOne()", in: log))
        #expect(LogWatch.failed("A/testTwo()", in: log + "\n/src/A.swift:9: error: -[AppTests.A testTwo] : XCTAssertEqual failed: (\"-1\") is not equal to (\"2\")\n"))
        #expect(LogWatch.runningTests(in: log + "\nTest Case '-[AppTests.A testTwo]' passed (0.1 seconds).\n").isEmpty)
        let sideBySide = """
        \u{25C7} Test run started.
        \u{25C7} Test load() started.
        \u{25C7} Test save() started.
        \u{2718} Test save() recorded an issue at A.swift:3:5: Expectation failed
        \u{2714} Test load() passed after 0.001 seconds.
        \u{25C7} Test wait() started.
        """
        #expect(LogWatch.runningTests(in: sideBySide) == ["save()", "wait()"])
        #expect(LogWatch.failed("save()", in: sideBySide))
        #expect(!LogWatch.failed("wait()", in: sideBySide))
    }

    /// [second round, 4] The limit for one test ends where the tests end: what xcodebuild does after the last test
    /// (collecting results, the host going down) is not a test that is stuck, however long it takes.
    @Test func theLimitForOneTestDoesNotApplyAfterTheTestsHaveEnded() async throws {
        try await withTemporaryDirectory { directory in
            let script = "echo \"Test Case '-[T t]' started.\"; echo \"Test Case '-[T t]' passed (0.001 seconds).\"; echo \"Test Suite 'All tests' passed at 2026\"; sleep 4"
            // Swift Testing's run after XCTest's suites: tests are running again, and one that is stuck is found
            let second = script.replacingOccurrences(of: "sleep 4", with: "echo \"\u{25C7} Test wait() started.\"; sleep 30")
            let outcomes = try await Self.sideBySide([
                (script, LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 1.5)),
                (second, LogWatch(startupLimit: 20, afterStart: 40, stallLimit: 1.5)),
            ], in: directory)
            let (slowEnd, stuck) = (outcomes[0], outcomes[1])
            #expect(!slowEnd.timedOut)
            #expect(slowEnd.watchLimit == nil)
            // … and the time after the end is not what the baseline takes for "the longest time without a line of a test"
            #expect((slowEnd.longestQuiet ?? 9) < 1.5)
            #expect(stuck.watchLimit == "stall")
            #expect(stuck.runningAtStop == ["wait()"])
        }
        // [second round, 5] A Timeout says which limit stopped the run
        var observation = MutantObservation(key: "k", id: 1, attempt: 2, exitStatus: 137, timedOut: true, summary: nil, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 36, timeoutSeconds: 36)
        observation.limitNote = "one test did not end: no test or suite started or ended for 31 s"
        #expect(Judgement.classify(observation, baseline: nil).detail == observation.limitNote)
        observation.limitNote = nil
        #expect(Judgement.classify(observation, baseline: nil).detail == "exceeded 36s")
    }

    /// [second round, 3] Suites that are all the suites there are do not make a narrowed selection: nothing is marked
    /// as resting on narrowed tests, and nothing is run again against "the whole selection".
    @Test func aSelectionOfEverySuiteIsNotNarrowed() {
        var reach = TestReach()
        reach.reached = [0, 1]
        reach.suites = [0: ["A", "B"], 1: ["A"]]
        reach.tests = [0: ["A/one()", "B/one()"], 1: ["A/one()", "A/two()"]]
        let selector = ReachSelector(reach: reach, suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                                                           TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 1)], totalTestCount: 4)
        #expect(selector.selection(for: 0) == nil)
        #expect(selector.selection(for: 1)?.onlyTesting == ["T/A"])
    }

    /// The edges of the watch: a first test that starts just before the limit for starting is still seen (the log is
    /// not read at every turn), and so is one that starts in a process that ends at once.
    @Test func aStartIsSeenAtTheLimitAndAfterTheEnd() throws {
        try withTemporaryDirectory { directory in
            let log = directory.appendingPathComponent("out.log").path
            // The limit comes before the first regular look at the log
            let late = try Subprocess.run(["/bin/sh", "-c", "echo \"Test Case '-[T t]' started.\"; sleep 2"], logPath: log, timeout: 60, stop: .immediate,
                                          interruptedBy: nil, watch: LogWatch(startupLimit: 0.1, afterStart: 30))
            #expect(!late.timedOut)
            #expect((late.firstMarkerAfter ?? 99) < 1.5)

            let quick = try Subprocess.run(["/bin/sh", "-c", "echo \"Test Suite 'All tests' started\""], logPath: log, timeout: 60, stop: .immediate, interruptedBy: nil, watch: LogWatch())
            #expect(!quick.timedOut)
            #expect(quick.firstMarkerAfter != nil)
            let nothing = try Subprocess.run(["/bin/sh", "-c", "echo launching"], logPath: log, timeout: 60, stop: .immediate, interruptedBy: nil, watch: LogWatch())
            #expect(nothing.firstMarkerAfter == nil)

            // A log that is not there is a log without a marker
            #expect(!LogWatch.Reader(path: directory.appendingPathComponent("missing.log").path, markers: LogWatch.testStartMarkers).sawMarker())
        }
    }

    /// The report names the limit that stopped a run.
    @Test func theLimitThatStoppedARunIsTheOneReported() {
        #expect(RunSession.exceededLimit(ProcessOutcome(status: 137, timedOut: true, duration: 165.4), timeout: 165) == 165)
        #expect(RunSession.exceededLimit(ProcessOutcome(status: 137, timedOut: true, duration: 90.7, watchLimit: "startup"), timeout: 165) == 90)
        // Given the limit once more for a host that was going down (#596): the limit was exceeded when that began
        var extended = ProcessOutcome(status: 137, timedOut: true, duration: 83.6, watchLimit: "afterStart")
        extended.hostEnding = ProcessOutcome.HostEnding(line: "Fatal error: x", limit: "afterStart", afterLimit: 35.2)
        extended.limitReachedAt = 48.4
        #expect(RunSession.exceededLimit(extended, timeout: 53) == 48)
    }

    /// The counts that the driver writes for the switches that were not evaluated equally often: a switch that was not
    /// evaluated before the tests, and more often in the first run than in the second (an app's first rendering of a
    /// screen that calls the code), is told apart from one that only the first run evaluated (a value computed once
    /// per process) and from one evaluated before the tests. Only the mutants that went alone for uneven counts are
    /// named in the warning.
    @Test func switchesEvaluatedMoreOftenInTheFirstRunAreNamedInAWarning() {
        let classes = SharedProcess.Classes.parse("launch 5\nuneven 0 1 3 4\neven 2\ncounts 0:0/3/2 1:0/3/2 3:0/4/0 4:0/1/2 5:1/2/2 bad 6:1/2\n")
        #expect(classes.uneven == [0, 1, 3, 4] && classes.launch == [5] && classes.even == [2])
        #expect(classes.moreInFirstRun == [0, 1])
        var other = SharedProcess.Classes()
        other.moreInFirstRun = [7]
        var merged = classes
        merged.merge(other)
        #expect(merged.moreInFirstRun == [0, 1, 7])
        // A file of an earlier version, without counts
        #expect(SharedProcess.Classes.parse("launch \nuneven 0\neven \n").moreInFirstRun.isEmpty)

        let mutants = (0..<6).map { ConfigJournalAndReportTests.mutant($0, line: 10 + $0) }
        let sentBack = [0: "uneven", 1: "uneven", 3: "uneven", 4: "uneven", 5: "launch"]
        let warning = MutantExecutor.moreInFirstRunWarning(sentBack: sentBack, classes: [0: classes], mutants: mutants)
        #expect(warning?.kind == "moreInFirstRun")
        #expect(warning?.message.hasPrefix("2 mutants were run alone against all selected tests") == true)
        #expect(warning?.message.contains("(App/Cart.swift:10, App/Cart.swift:11)") == true)
        #expect(warning?.message.contains("docs/speed.md") == true)
        // Killed in a shared process (not sent back), or sent back for another reason: nothing to say
        #expect(MutantExecutor.moreInFirstRunWarning(sentBack: [5: "launch", 3: "uneven"], classes: [0: classes], mutants: mutants) == nil)
        #expect(MutantExecutor.moreInFirstRunWarning(sentBack: [0: "uneven"], classes: [:], mutants: mutants) == nil)
        // Places are named once, up to three
        var many = SharedProcess.Classes()
        many.moreInFirstRun = Set(0..<6)
        let sameLine = (0..<6).map { ConfigJournalAndReportTests.mutant($0, line: 10 + $0 / 2) }
        let all = Dictionary(uniqueKeysWithValues: (0..<6).map { ($0, "uneven") })
        #expect(MutantExecutor.moreInFirstRunWarning(sentBack: all, classes: [0: many], mutants: Array(sameLine.prefix(4)))?.message
            .contains("(App/Cart.swift:10, App/Cart.swift:11).") == true)
        #expect(MutantExecutor.moreInFirstRunWarning(sentBack: all, classes: [0: many], mutants: sameLine)?.message
            .contains("(App/Cart.swift:10, App/Cart.swift:11, App/Cart.swift:12)") == true)
        #expect(MutantExecutor.moreInFirstRunWarning(sentBack: all, classes: [0: many], mutants: mutants)?.message
            .contains("App/Cart.swift:12, …)") == true)
        let one = MutantExecutor.moreInFirstRunWarning(sentBack: [0: "uneven"], classes: [0: classes], mutants: mutants)
        #expect(one?.message.hasPrefix("1 mutant was run alone") == true)
    }

    /// A mutant that is run alone while shared processes are paused is narrowed only when every unit has shown its
    /// switch to be evaluated evenly.
    @Test func whatEarlierSharedProcessesShowedDecidesWhetherARunAloneIsNarrowed() {
        var first = SharedProcess.Classes()
        first.even = [1, 2, 3]
        first.uneven = [4]
        first.launch = [5]
        var second = SharedProcess.Classes()
        second.even = [4, 5]
        second.uneven = [3]
        #expect(MutantExecutor.isKnownEven(1, classes: [0: first], units: 1))
        // Not evaluated in any unit; evaluated unevenly; evaluated before the tests
        #expect(!MutantExecutor.isKnownEven(9, classes: [0: first], units: 1))
        #expect(!MutantExecutor.isKnownEven(4, classes: [0: first], units: 1))
        #expect(!MutantExecutor.isKnownEven(5, classes: [0: first], units: 1))
        // A unit that has not been looked at yet may still say otherwise
        #expect(!MutantExecutor.isKnownEven(1, classes: [0: first], units: 2))
        #expect(MutantExecutor.isKnownEven(1, classes: [0: first, 1: second], units: 2))
        // Even in one unit, uneven or at launch in another
        #expect(!MutantExecutor.isKnownEven(3, classes: [0: first, 1: second], units: 2))
        #expect(!MutantExecutor.isKnownEven(4, classes: [0: first, 1: second], units: 2))
        #expect(!MutantExecutor.isKnownEven(5, classes: [0: first, 1: second], units: 2))
    }

    /// A mutant that one unit sent back (its switch evaluated there before the tests or unequally often) waits for
    /// the other units; a detection there is the verdict, anything else sends it to run alone against all tests.
    @Test func aMutantSentBackByOneUnitIsDecidedByADetectionInAnother() {
        let back = SharedProcess.Verdict.alone("its switch was not evaluated equally often")
        let killed = SharedProcess.Verdict.killed(failed: ["BTests/testFare()"], tests: 2, seconds: 0.1)
        let passed = SharedProcess.Verdict.survived(tests: 2, seconds: 0.1)
        #expect(MutantExecutor.afterSendingBack([0: killed], sentBackBy: [], units: 2) == .notSentBack)
        // Either order of the units
        #expect(MutantExecutor.afterSendingBack([0: back], sentBackBy: [0], units: 2) == .wait)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: killed], sentBackBy: [0], units: 2) == .detected)
        #expect(MutantExecutor.afterSendingBack([0: killed], sentBackBy: [], units: 2) == .notSentBack)
        #expect(MutantExecutor.afterSendingBack([0: killed, 1: back], sentBackBy: [1], units: 2) == .detected)
        // No detection, or units that do not reach it: run alone
        #expect(MutantExecutor.afterSendingBack([0: back, 1: passed], sentBackBy: [0], units: 2) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: .unreached], sentBackBy: [0], units: 2) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: back], sentBackBy: [0, 1], units: 2) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: back], sentBackBy: [0], units: 1) == .alone)
        // Another unit that could not judge it keeps the run alone, whatever a third one says
        #expect(MutantExecutor.afterSendingBack([0: back, 1: .alone("the shared process ended while this mutant was on")], sentBackBy: [0], units: 3) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: .timedOut(seconds: 9, limit: 8), 2: killed], sentBackBy: [0], units: 3) == .alone)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: passed, 2: killed], sentBackBy: [0], units: 3) == .detected)
        #expect(MutantExecutor.afterSendingBack([0: back, 1: passed], sentBackBy: [0], units: 3) == .wait)
    }

    /// The detail of such a Killed names the units that did not run the mutant, and why.
    @Test func theDetailOfAKillElsewhereNamesTheUnitsThatSentItBack() {
        #expect(MutantExecutor.sentBackNote([("AFareTests", "uneven")])
            == "AFareTests did not run it (its switch was evaluated there unequally often in two runs without mutants); detected by the tests of another target, so it was not run alone against all tests")
        #expect(MutantExecutor.sentBackNote([("A", "launch"), ("B", "uneven")])
            == "A did not run it (its switch is evaluated there before the tests start); B did not run it (its switch was evaluated there unequally often in two runs without mutants); detected by the tests of another target, so it was not run alone against all tests")
    }

    /// A host that the tool starts gets the language and region of its test-plan configuration.
    /// Xcode 27 writes them into the `.xctestrun` file as arguments, which are handed on as they are; where only
    /// `TestLanguage` / `TestRegion` are there, the arguments are made from them.
    @Test func aHostStartedByTheToolGetsTheLanguageOfItsConfiguration() {
        let written = ["-AppleLanguages", "(ja)", "-AppleTextDirection", "NO", "-AppleLocale", "ja_JP"]
        #expect(SharedProcess.hostArguments(written, language: "ja", region: "JP") == written)
        #expect(SharedProcess.hostArguments(["-flag"], language: "ja", region: "JP") == ["-flag", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"])
        #expect(SharedProcess.hostArguments([], language: nil, region: nil) == [])
        #expect(SharedProcess.hostArguments([], language: "en", region: nil) == ["-AppleLanguages", "(en)"])
    }

    // MARK: --max-mutants

    /// The sample depends on the keys alone: not on their order, and a new mutant moves at most one mutant out.
    @Test func theSampleIsDecidedByTheKeys() {
        let keys = (0..<200).map { "Sources/A.swift::f(\($0))::boundary::0" }
        let sample = MutantSample.choose(keys, limit: 20)
        #expect(sample.count == 20)
        #expect(sample == MutantSample.choose(keys.reversed(), limit: 20))
        #expect(sample == MutantSample.choose(keys.shuffled(), limit: 20))
        let grown = MutantSample.choose(keys + ["Sources/B.swift::g()::negation::0"], limit: 20)
        #expect(sample.subtracting(grown).count <= 1)
        #expect(grown.subtracting(sample).isSubset(of: ["Sources/B.swift::g()::negation::0"]))
        // A sample of a larger limit holds the sample of a smaller one
        #expect(sample.isSuperset(of: MutantSample.choose(keys, limit: 5)))
        #expect(MutantSample.choose(keys, limit: 500) == Set(keys))
        // Not the first twenty in file order
        #expect(sample != Set(keys.prefix(20)))
    }

    /// The sample is spread over the files in proportion to their mutants, and a change in one file moves few mutants
    /// of the others.
    @Test func theSampleIsSpreadOverTheFiles() {
        let sizes = ["A": 300, "B": 100, "C": 50, "D": 50]
        let keys = sizes.flatMap { file, count in (0..<count).map { "Sources/\(file).swift::f(\($0))::boundary::0" } }
        let sample = MutantSample.choose(keys, limit: 100)
        #expect(sample.count == 100)
        func share(_ file: String, _ set: Set<String>) -> Int { set.filter { $0.hasPrefix("Sources/\(file).swift::") }.count }
        // 60, 20, 10, 10, each within one
        for (file, count) in sizes { #expect(abs(share(file, sample) - count * 100 / 500) <= 1, "\(file)") }
        #expect(MutantSample.choose(keys.shuffled(), limit: 100) == sample)
        #expect(sample.isSuperset(of: MutantSample.choose(keys, limit: 40)))
        // Twenty new mutants in A: B, C and D keep their sample but for the mutants at its edge
        let grown = MutantSample.choose(keys + (300..<320).map { "Sources/A.swift::f(\($0))::boundary::0" }, limit: 100)
        let others = sample.filter { !$0.hasPrefix("Sources/A.swift::") }
        #expect(others.subtracting(grown).count <= 2)
    }

    /// A sampled run with a time limit runs its mutants in the order of their priorities: every prefix of that order is spread over the
    /// files like a sample of its length, so a run that a time limit cuts short has not examined the first files alone.
    @Test func theOrderOfASampleAlternatesBetweenTheFiles() {
        let sizes = ["A": 300, "B": 100, "C": 50, "D": 50]
        let keys = sizes.flatMap { file, count in (0..<count).map { "Sources/\(file).swift::f(\($0))::boundary::0" } }
        let order = MutantSample.ordered(keys, limit: 100)
        #expect(order.count == 100)
        #expect(Set(order) == MutantSample.choose(keys, limit: 100))
        #expect(MutantSample.ordered(keys.shuffled(), limit: 100) == order)
        // The first k are the sample of the limit k
        for k in [1, 10, 17, 40] { #expect(Set(order.prefix(k)) == MutantSample.choose(keys, limit: k), "\(k)") }
        // The first 20 (as far as a run cut short at a fifth of the sample gets) hold every file, about in its share
        func share(_ file: String) -> Int { order.prefix(20).filter { $0.hasPrefix("Sources/\(file).swift::") }.count }
        for (file, count) in sizes { #expect(abs(share(file) - count * 20 / 500) <= 1, "\(file)") }
        // Not file by file, as the files come in the selection
        #expect(order != keys.filter(Set(order).contains))
        // With a limit of all keys, all of them, in an order that alternates as well
        #expect(Set(MutantSample.ordered(keys, limit: 500)) == Set(keys))
        #expect(Array(MutantSample.ordered(keys, limit: 500).prefix(100)) == order)
    }

    /// The mutants of a sampled run with a time limit are handed to the workers in that order; a mutant without a place keeps its order
    /// after the others.
    @Test func theMutantsOfASampleRunInItsOrder() {
        let mutants = [("A", 0), ("A", 1), ("A", 2), ("B", 3), ("B", 4), ("C", 5)].map {
            ConfigJournalAndReportTests.mutant($0.1, file: "Sources/\($0.0).swift")
        }
        let ranks = Dictionary(uniqueKeysWithValues: MutantSample.ordered(Array(mutants.prefix(5)).map(\.key), limit: 5).enumerated().map { ($1, $0) })
        let queue = MutantSample.inRunOrder(mutants, ranks: ranks)
        #expect(queue.map(\.key) == MutantSample.ordered(Array(mutants.prefix(5)).map(\.key), limit: 5) + [mutants[5].key])
        #expect(Set(queue.map(\.id)) == Set(mutants.map(\.id)))
    }

    /// Every key has the same chance, whatever the size of its file: one large file and many files of three mutants
    /// give the sample in proportion (a start taken from each key's own hash chose the small files about twice as often).
    @Test func smallFilesAreNotChosenMoreOftenThanTheirShare() {
        var keys = (0..<1000).map { "Sources/Big.swift::f(\($0))::boundary::0" }
        for file in 0..<200 { keys += (0..<3).map { "Sources/Small\(file).swift::f(\($0))::boundary::0" } }
        let sample = MutantSample.choose(keys, limit: 80)
        let big = sample.filter { $0.hasPrefix("Sources/Big.swift::") }.count
        // 1,000 of 1,600: 50 of 80, within one
        #expect(abs(big - 50) <= 1)
    }

    /// The interval of a sample's score: Wilson's, narrowed by the share of the selection that was examined.
    @Test func aSampleGivesAnIntervalForTheScore() throws {
        let interval = try #require(RunReport.ScoreInterval.wilson(detected: 40, judged: 50, population: 500))
        #expect(abs(interval.low - 0.676) < 0.005 && abs(interval.high - 0.885) < 0.005)
        // Without the correction (a very large selection), the plain Wilson interval: 0.670 to 0.888
        let wide = try #require(RunReport.ScoreInterval.wilson(detected: 40, judged: 50, population: 1e9))
        #expect(abs(wide.low - 0.670) < 0.002 && abs(wide.high - 0.888) < 0.002)
        // Every mutant examined: the score itself
        #expect(RunReport.ScoreInterval.wilson(detected: 40, judged: 50, population: 50) == .init(low: 0.8, high: 0.8, confidence: 0.95))
        #expect(RunReport.ScoreInterval.wilson(detected: 0, judged: 0, population: 10) == nil)
        // 0 of 20 detected: the interval still reaches above 0
        #expect((RunReport.ScoreInterval.wilson(detected: 0, judged: 20, population: 200)?.high ?? 0) > 0.1)
    }

    @Test func aSampleIsNamedInTheReports() throws {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        report.sampling = RunReport.Sampling(limit: 2, candidates: 40)
        #expect(TextReport.render(report).contains("sample: 2 of 40 mutants, chosen by their stable keys and spread over the files (--max-mutants); the others were not examined"))
        #expect(MarkdownReport.render(report).contains("> **Sample**: 2 of 40 mutants were examined"))
        // The score of the whole selection, with its interval: 1 of 2 detected among 40
        let interval = try #require(report.scoreInterval)
        #expect(interval.low < 0.5 && interval.high > 0.5 && interval.confidence == 0.95)
        let line = "Score of the whole selection, estimated from the sample: 50%, 95% interval \(Int((interval.low * 100).rounded()))% to \(Int((interval.high * 100).rounded()))%."
        #expect(TextReport.render(report).contains(line))
        #expect(MarkdownReport.render(report).contains(line))
        // Read back with JSONDecoder: on Linux, JSONSerialization does not give every number back as a Double
        struct WithInterval: Decodable { let scoreInterval: RunReport.ScoreInterval }
        struct AgentSampling: Decodable { let sampling: WithInterval }
        let agent = try JSONDecoder().decode(AgentSampling.self, from: JSONEncoder().encode(AgentReport(report: report)))
        #expect(agent.sampling.scoreInterval == interval)
        // A sample that was cut short is no longer the sample: no interval
        var cut = report
        cut.pendingKeys = ["App/Cart.swift::x::boundary::9"]
        #expect(cut.scoreInterval == nil)
        #expect(TextReport.render(cut).contains("The score of the whole selection is not estimated: the sample was cut short."))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect((json?["sampling"] as? [String: Any])?["limit"] as? Int == 2)
        #expect((json?["sampling"] as? [String: Any])?["candidates"] as? Int == 40)
        #expect(try JSONDecoder().decode(WithInterval.self, from: JSONEncoder().encode(JSONReport(report: report))).scoreInterval == interval)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: ConfigJournalAndReportTests.report([(.killed, "A.swift")])))) as? [String: Any]
        #expect(plain?["sampling"] == nil && plain?["scoreInterval"] == nil)
        #expect(plain?["timeLimitReached"] == nil)
    }

    /// A report of a sample as `--baseline-report`: the mutants that the sample left out are not
    /// known to it, and are not new gaps. A report that cannot say what it left out is refused, and so is a report
    /// of changed lines or of named mutants. A mutant in a file that the earlier run did not examine is not new.
    @Test func aBaselineKnowsWhatItDidNotExamine() throws {
        func baseline(_ extra: [String: Any]) throws -> Data {
            var json: [String: Any] = ["keyVersion": MutantKeyScheme.version, "scope": "files", "files": ["App/Cart.swift"], "results": [
                ["status": "Killed", "mutant": ["key": "App/Cart.swift::Cart.total()::boundary::0"]],
            ]]
            for (key, value) in extra { json[key] = value }
            return try JSONSerialization.data(withJSONObject: json)
        }
        let sampled = try Gate.earlierReport(baseline(["sampling": ["limit": 1, "candidates": 2, "omittedKeys": ["App/Cart.swift::Cart.total()::boundary::1"]]]))
        #expect(sampled.unknown == ["App/Cart.swift::Cart.total()::boundary::1"])
        #expect(sampled.files == ["App/Cart.swift"])

        // Now: mutant 0 killed, mutant 1 survived (left out of the baseline's sample), mutant 2 survived (new code), a
        // survivor in a file that the baseline did not examine
        let report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.survived, "App/Cart.swift"), (.survived, "App/Other.swift")])
        var gate = Gate(earlierUndetected: sampled.undetected.union(sampled.unknown))
        gate.earlierFiles = sampled.files
        // A file that the baseline does not hold and that is not known to have existed then is new: its gaps count
        // (a new file with untested code must not pass the gate)
        #expect(gate.filesOutsideEarlier(report) == ["App/Other.swift"])
        #expect(gate.evaluate(report).first?.message.contains("2 mutants are not detected") == true)
        #expect(gate.outsideEarlierFiles(report).isEmpty)
        // The file existed when the baseline was made, and that run was limited to other files: not known, not new
        gate.filesLeftOutThen = ["App/Other.swift"]
        let failures = gate.evaluate(report)
        #expect(failures.map(\.exitCode) == [ExitCodes.newSurvivors])
        #expect(failures.first?.message.contains("1 mutants are not detected") == true)
        #expect(failures.first?.message.contains("boundary::2") == true)
        #expect(gate.outsideEarlierFiles(report).map(\.mutant.file) == ["App/Other.swift"])

        // The baseline's commit is not in this clone (a shallow clone): whether the file is new cannot be told. Not a
        // new gap, and not a pass: the gate cannot be confirmed
        var shallow = Gate(earlierUndetected: sampled.undetected.union(sampled.unknown).union(["App/Cart.swift::Cart.total()::boundary::2"]))
        shallow.earlierFiles = sampled.files
        shallow.undeterminedFiles = ["App/Other.swift"]
        shallow.undeterminedReason = "the commit of the earlier report is not in this clone"
        #expect(shallow.evaluate(report).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(shallow.evaluate(report).first?.message.contains("not in this clone") == true)

        #expect(throws: Gate.GateError.self) { try Gate.earlierReport(baseline(["sampling": ["limit": 1, "candidates": 2]])) }
        #expect(throws: Gate.GateError.self) { try Gate.earlierReport(baseline(["scope": "diff"])) }
        #expect(throws: Gate.GateError.self) { try Gate.earlierReport(baseline(["scope": "only"])) }
        #expect(try Gate.earlierReport(baseline(["scope": "all"])).unknown.isEmpty)
        // A report that the time limit cut short lists what it did not run
        #expect(try Gate.earlierReport(baseline(["interrupted": true, "timeLimitReached": true, "pendingKeys": ["k"]])).unknown == ["k"])
    }

    // MARK: --time-limit

    @Test(arguments: [("90", 90.0), ("90s", 90), ("45m", 2700), ("2h", 7200), ("1h30m", 5400), ("1.5h", 5400), ("1m30s", 90)])
    func durationsAreParsed(text: String, seconds: Double) {
        #expect(TimeLimit.parse(text) == seconds)
    }

    @Test(arguments: ["", "0", "0m", "m", "10x", "1h30", "-5", "5 m", "abc"])
    func whatIsNotADurationIsRefused(text: String) {
        #expect(TimeLimit.parse(text) == nil)
    }

    /// A run that the time limit cut short: a gate that the results already fail still fails with its own code; a
    /// gate that they do not fail, whatever the mutants not run turn out to be, cannot be confirmed (exit code 7).
    @Test func aGateIsNotConfirmedByARunThatTheTimeLimitCutShort() {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.killed, "App/Cart.swift")])
        report.interrupted = true
        report.timeLimitReached = true
        report.pendingKeys = ["App/Cart.swift::Cart.total()::boundary::7", "App/Cart.swift::Cart.total()::boundary::8"]
        let gate = Gate(failOnSurvived: true)
        #expect(gate.evaluate(report).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(gate.evaluate(report).first?.message.contains("2 mutants were not run before the time limit") == true)
        // Without a gate there is nothing to fail
        #expect(Gate().evaluate(report).isEmpty)

        var failing = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift"), (.survived, "App/Cart.swift")])
        failing.interrupted = true
        failing.timeLimitReached = true
        failing.pendingKeys = report.pendingKeys
        #expect(gate.evaluate(failing).map(\.exitCode) == [ExitCodes.survived])
        // --fail-under: the score so far (1 of 2) fails only when the mutants not run could not lift it to the
        // threshold even if each were detected (3 of 4 at most): a resumed run runs the earlier detections again (#491)
        #expect(Gate(failUnder: 70).evaluate(failing).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(Gate(failUnder: 75).evaluate(failing).map(\.exitCode) == [ExitCodes.incomplete])
        #expect(Gate(failUnder: 80).evaluate(failing).map(\.exitCode) == [ExitCodes.belowThreshold])
        // Not for a run that a decided gate cut short, whose decision rests on the score so far
        var decided = failing
        decided.timeLimitReached = nil
        decided.gateDecidedEarly = true
        #expect(Gate(failUnder: 70).evaluate(decided).map(\.exitCode) == [ExitCodes.belowThreshold])
        var finished = failing
        finished.interrupted = false
        finished.timeLimitReached = nil
        finished.pendingKeys = []
        #expect(Gate(failUnder: 70).evaluate(finished).map(\.exitCode) == [ExitCodes.belowThreshold])

        #expect(TextReport.render(report).contains("TIME LIMIT REACHED, 2 not run"))
        #expect(MarkdownReport.render(report).contains("> **Time limit reached**: 2 mutants were not run."))
        #expect(GitHubReport.render(report, workspace: nil) == "::notice title=\(ToolInfo.name)::The time limit was reached: 2 mutants were not run.")
        let json = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect(json?["timeLimitReached"] as? Bool == true)
        #expect(json?["interrupted"] as? Bool == true)
    }
}

extension ImpactMap.Selection {
    /// Whether the whole selection runs and its last reason is this one.
    func reasonsEnd(with reason: String) -> Bool {
        guard case let .all(reasons) = self else { return false }
        return reasons.last == reason
    }
}
