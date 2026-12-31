import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The `stateLeak` warning: which mutant it names, where, and when a failure is added to a warning that names that
/// mutant already instead of making a second one.
@Suite("The warning about state that a mutant left behind")
struct StateLeftWarningTests {
    private func executor(workers count: Int, in directory: URL) throws -> (MutantExecutor, [MutantExecutor.Worker]) {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        let journal = Journal(url: directory.appendingPathComponent("journal.jsonl"))
        let invocation = Xcode(options: xcode, derivedData: directory)
        let workers = (0..<count).map { MutantExecutor.Worker(index: $0, xcode: invocation) }
        let executor = MutantExecutor(
            inputs: .init(session: RunSession(config: config), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60,
                          baselineTimeout: 60, shared: nil, switchCount: 2, confirmation: .auto, sharedDestination: count > 1),
            workers: workers)
        return (executor, workers)
    }

    /// The last run on the destination did not pass: that mutant is named.
    private func failed(_ executor: MutantExecutor, after mutant: Mutant, worker: Int = 0, last: Bool = true) {
        executor.lastNotPassed[worker] = mutant
        executor.justNotPassed[worker] = last ? mutant : nil
    }

    @Test func theWarningNamesTheMutantOfTheLastRunThatDidNotPass() throws {
        try withTemporaryDirectory { directory in
            let (executor, workers) = try executor(workers: 1, in: directory)
            let mutant = ConfigJournalAndReportTests.mutant(4)
            failed(executor, after: mutant)
            executor.warnStateLeft(workers[0], failed: ["T/a()", "T/b()", "T/c()", "T/d()"], log: "/w/c1.log")
            #expect(executor.warnings.map(\.kind) == ["stateLeak"])
            #expect(executor.warnings.first?.key == mutant.key)
            let message = executor.warnings.first?.message ?? ""
            // One worker: no worker is named; three of the failed tests are
            #expect(message.hasPrefix("After the run of mutant #4 (App/Cart.swift:3, \(mutant.key)), the tests failed once without mutants (T/a(), T/b(), T/c())."), "\(message)")
            #expect(!message.contains("on worker") && !message.contains("T/d()") && message.hasSuffix(" Log: /w/c1.log"))
            #expect(!message.contains("were removed before the next run"))
            // Neither cause is stated as a fact: state left behind and a test that does not always pass are both named
            #expect(message.contains("Either that run left state behind (a file, UserDefaults, a database) that fails a test by itself, or a test named here does not always pass (random inputs, the time, the order of tests); the tool cannot tell which."), "\(message)")
            #expect(!message.contains("That run left state behind"))

            // A run without a result, and files that were removed before the next run
            let other = ConfigJournalAndReportTests.mutant(5)
            failed(executor, after: other)
            executor.warnStateLeft(workers[0], failed: [], log: "/w/c2.log", removed: ["left.jpg"])
            #expect(executor.warnings.count == 2)
            let second = executor.warnings.last?.message ?? ""
            #expect(second.contains("the tests failed once without mutants (no result)"))
            #expect(second.contains("Files that had appeared in the work copy since the baseline were removed before the next run: left.jpg. Log: /w/c2.log"))
        }
    }

    /// A run without mutants that ended in a crash of the test process (#629): the warning says so instead of "(?)",
    /// names the test that was running when the runner knows it, and names a test that crashes now and then as a
    /// cause as likely as state left behind.
    @Test func aCrashWithoutMutantsIsSaidAndNamesATestThatCrashesNowAndThen() throws {
        try withTemporaryDirectory { directory in
            let (executor, workers) = try executor(workers: 1, in: directory)
            let mutant = ConfigJournalAndReportTests.mutant(4)
            failed(executor, after: mutant)
            let running = TestSummary.Failure(test: "?", message: "crashed: the Swift Testing process exited with an unexpected signal while 2 of its tests were running (S/a(), S/b()); its output does not tell which of them crashed")
            executor.warnStateLeft(workers[0], failed: ["?"], log: "/w/c1.log", crashes: [running])
            let message = executor.warnings.first?.message ?? ""
            #expect(message.hasPrefix("After the run of mutant #4 (App/Cart.swift:3, \(mutant.key)), the tests failed once without mutants (the test process crashed: the Swift Testing process exited with an unexpected signal while 2 of its tests were running (S/a(), S/b()); its output does not tell which of them crashed)."), "\(message)")
            #expect(!message.contains("(?)") && !message.contains("Either that run left state behind"))
            #expect(message.contains("A test that crashes now and then whatever the mutant (memory that it corrupts, a race, a fault in the runtime or a library) is as likely a cause as state that that run left behind"), "\(message)")
            #expect(message.hasSuffix(" Log: /w/c1.log"))

            // The test that crashed is known, and another test failed in the same run; the same mutant once more
            let named = TestSummary.Failure(test: "S/c()", message: "crashed: the Swift Testing process exited with an unexpected signal")
            executor.warnStateLeft(workers[0], failed: ["S/c()", "T/d()"], log: "/w/c2.log", crashes: [named])
            #expect(executor.warnings.count == 1)
            #expect(executor.warnings[0].message.contains(" The tests failed once more without mutants after a run of this mutant (the test process crashed in S/c(): the Swift Testing process exited with an unexpected signal; tests that failed as well: T/d()). Log: /w/c2.log"), "\(executor.warnings[0].message)")
        }
    }

    /// The words for a run without mutants that did not pass: never "?" (#629).
    @Test func theWordsForARunWithoutMutantsNeverSayAQuestionMark() {
        typealias Failure = TestSummary.Failure
        #expect(MutantExecutor.failureWords(failed: [], crashes: []) == "no result")
        #expect(MutantExecutor.failureWords(failed: ["?"], crashes: []) == "a failure that names no test")
        #expect(MutantExecutor.failureWords(failed: ["?", "T/a()", "T/a()"], crashes: []) == "T/a()")
        #expect(MutantExecutor.failureWords(failed: ["T/a()", "T/b()", "T/c()", "T/d()"], crashes: []) == "T/a(), T/b(), T/c()")
        #expect(MutantExecutor.failureWords(failed: ["?"], crashes: [Failure(test: "?", message: "crashed: a test process exited with an unexpected signal")])
                == "the test process crashed: a test process exited with an unexpected signal")
        // A crash that `xcodebuild` reports for the host: no test is named, the message is quoted as it is
        #expect(MutantExecutor.failureWords(failed: ["App (123) encountered an error"], crashes: [Failure(test: "App (123) encountered an error", message: "Test crashed with signal segv.")])
                == "the test process crashed: Test crashed with signal segv.")
        let long = String(repeating: "x", count: 400)
        #expect(MutantExecutor.failureWords(failed: ["?"], crashes: [Failure(test: "?", message: long)]) == "the test process crashed: " + String(long.prefix(300)) + "…")
        // What is read as a crash: only what a runner writes for one, not an assertion that mentions the word
        #expect(MutantExecutor.isCrashOfTheProcess(Failure(test: "?", message: "crashed: a test process exited with an unexpected signal")))
        #expect(MutantExecutor.isCrashOfTheProcess(Failure(test: "T/a()", message: "Crash: xctest at f()")))
        #expect(MutantExecutor.isCrashOfTheProcess(Failure(test: "App (123) encountered an error", message: "App (123) encountered an error (Crash: App at f())")))
        #expect(!MutantExecutor.isCrashOfTheProcess(Failure(test: "T/testReporter()", message: "XCTAssertEqual failed: (\"0\") is not equal to (\"1\") - crash count")))
        #expect(MutantExecutor.isCrashOfTheProcess(Failure(test: "T/a()", message: "Test crashed with signal segv.")))
        #expect(!MutantExecutor.isCrashOfTheProcess(Failure(test: "T/a()", message: "the signal was lost")))
        // Only the first line of a crash's text: the stack frames after it stay in the log
        #expect(MutantExecutor.failureWords(failed: ["T/a()"], crashes: [Failure(test: "T/a()", message: "Crash: App (123) at f()\n0 libswiftCore\n1 App")])
                == "the test process crashed in T/a(): Crash: App (123) at f()")
        // The run's description in the warning about a destination that is given up
        let crashed: MutantExecutor.ControlResult = (false, ["?"], "/none.log", 12, [Failure(test: "?", message: "crashed: a test process exited with an unexpected signal")])
        #expect(MutantExecutor.describe(failedControl: crashed) == "after 12 s, the test process crashed: a test process exited with an unexpected signal")
        #expect(MutantExecutor.describe(failedControl: (false, ["?"], "/none.log", 12, [])) == "after 12 s, a failure that names no test")
        #expect(MutantExecutor.describe(failedControl: (false, ["T/a()"], "/none.log", 12, [])) == "1 test failed after 12 s (T/a())")
        // A crash in a named test, with no "?" among the failed tests: still said as a crash
        let named: MutantExecutor.ControlResult = (false, ["S/c()"], "/none.log", 12, [Failure(test: "S/c()", message: "crashed: the Swift Testing process exited with an unexpected signal")])
        #expect(MutantExecutor.describe(failedControl: named) == "after 12 s, the test process crashed in S/c(): the Swift Testing process exited with an unexpected signal")
    }

    /// Each kind of entry that is read as a crash, by itself; and the limits of what a warning names (#629).
    @Test func eachSignOfACrashAndTheLimitsOfTheWords() {
        typealias Failure = TestSummary.Failure
        // `swift test`'s entry for a named test: only its "crashed: " says so (the test is named, so the host's rule does not apply)
        #expect(MutantExecutor.isCrashOfTheProcess(Failure(test: "S/c()", message: "crashed: the Swift Testing process exited with an unexpected signal")))
        // An entry for the host whose message says nothing of a crash is not one
        #expect(!MutantExecutor.isCrashOfTheProcess(Failure(test: "App (123) encountered an error", message: "the host ended unexpectedly")))
        let crash = "crashed: the Swift Testing process exited with an unexpected signal"
        // Exactly three tests that crashed, and exactly three others: all named, no "…"
        #expect(MutantExecutor.failureWords(failed: ["A/a()", "B/b()", "C/c()", "D/d()", "E/e()", "F/f()"],
                                            crashes: ["A/a()", "B/b()", "C/c()"].map { Failure(test: $0, message: crash) })
                == "the test process crashed in A/a(), B/b(), C/c(): the Swift Testing process exited with an unexpected signal; tests that failed as well: D/d(), E/e(), F/f()")
        // Four of each: three named, then "…"
        #expect(MutantExecutor.failureWords(failed: ["A/a()", "B/b()", "C/c()", "D/d()", "E/e()", "F/f()", "G/g()", "H/h()"],
                                            crashes: ["A/a()", "B/b()", "C/c()", "D/d()"].map { Failure(test: $0, message: crash) })
                == "the test process crashed in A/a(), B/b(), C/c(), …: the Swift Testing process exited with an unexpected signal; tests that failed as well: E/e(), F/f(), G/g(), …")
        // A detail of exactly 300 characters is quoted whole
        let exact = String(repeating: "y", count: 300)
        #expect(MutantExecutor.failureWords(failed: ["?"], crashes: [Failure(test: "?", message: exact)]) == "the test process crashed: " + exact)
    }

    @Test func severalWorkersNameTheWorker() throws {
        try withTemporaryDirectory { directory in
            let (executor, workers) = try executor(workers: 2, in: directory)
            failed(executor, after: ConfigJournalAndReportTests.mutant(1), worker: 1)
            executor.warnStateLeft(workers[1], failed: ["T/a()"], log: "log")
            #expect(executor.warnings.first?.message.contains("the tests failed once without mutants on worker 2 (platform=macOS) (T/a())") == true,
                    "\(executor.warnings.map(\.message))")
        }
    }

    /// A failure directly after a run of the mutant that a `stateLeak` warning names (its run was made again, as for a
    /// crash) goes into that warning: not into a warning of another kind for the same mutant, nor into the last
    /// `stateLeak` warning, which names another mutant. After a run of another mutant, it is a warning of its own.
    @Test func aFailureAgainAfterTheSameMutantGoesIntoItsWarning() throws {
        try withTemporaryDirectory { directory in
            let (executor, workers) = try executor(workers: 1, in: directory)
            let first = ConfigJournalAndReportTests.mutant(0)
            let second = ConfigJournalAndReportTests.mutant(1)
            failed(executor, after: first)
            executor.warnStateLeft(workers[0], failed: ["T/a()"], log: "l1")
            failed(executor, after: second)
            executor.warnStateLeft(workers[0], failed: ["T/b()"], log: "l2")
            executor.warnings.append(RunWarning(kind: "unconfirmedKill", message: "other", key: first.key))
            let before = executor.warnings

            failed(executor, after: first)
            executor.warnStateLeft(workers[0], failed: ["T/c()"], log: "l3", removed: ["left.jpg"])
            #expect(executor.warnings.map(\.kind) == ["stateLeak", "stateLeak", "unconfirmedKill"])
            #expect(executor.warnings[0].message == before[0].message
                    + " The tests failed once more without mutants after a run of this mutant (T/c()). Removed before the next run: left.jpg. Log: l3")
            #expect(executor.warnings[1...].map { [$0.kind, $0.message, $0.key] } == before[1...].map { [$0.kind, $0.message, $0.key] })

            // Nothing removed: no sentence about it
            failed(executor, after: first)
            executor.warnStateLeft(workers[0], failed: ["T/d()"], log: "l4")
            #expect(executor.warnings[0].message.hasSuffix("(T/c()). Removed before the next run: left.jpg. Log: l3 The tests failed once more without mutants after a run of this mutant (T/d()). Log: l4"))

            // The first mutant's run is not the last one on the destination any more: a warning of its own
            failed(executor, after: first, last: false)
            executor.warnStateLeft(workers[0], failed: ["T/e()"], log: "l5")
            #expect(executor.warnings.map(\.kind) == ["stateLeak", "stateLeak", "unconfirmedKill", "stateLeak"])
            #expect(executor.warnings[3].key == first.key && executor.warnings[3].message.contains("(T/e())"))
        }
    }
}
