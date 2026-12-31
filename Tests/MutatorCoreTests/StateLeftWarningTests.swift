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
