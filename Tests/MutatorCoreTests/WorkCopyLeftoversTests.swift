import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// What tests leave in the work copy after the baseline, and what the executor does with it.
@Suite("Files left in the work copy")
struct WorkCopyLeftoversTests {
    @Test func whatAppearedSinceTheSnapshotIsFoundAndRemoved() throws {
        try withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("src")
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("Sources/A"), withIntermediateDirectories: true)
            try Data("a".utf8).write(to: root.appendingPathComponent("Sources/A/a.swift"))
            let outside = directory.appendingPathComponent("outside")
            try fm.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: outside.appendingPathComponent("keep.txt"))
            let snapshot = WorkCopyLeftovers.snapshot(root)
            #expect(snapshot.appeared().isEmpty)

            // A new directory with files in it, a new file in a known directory, a changed known file, and a link
            // to a directory outside the work copy
            try fm.createDirectory(at: root.appendingPathComponent("public/Suite"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: root.appendingPathComponent("public/Suite/file.jpg"))
            try Data("y".utf8).write(to: root.appendingPathComponent("Sources/A/left.tmp"))
            try Data("changed".utf8).write(to: root.appendingPathComponent("Sources/A/a.swift"))
            try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
            #expect(snapshot.appeared() == ["Sources/A/left.tmp", "link", "public"])

            let (removed, failed) = snapshot.removeAppeared()
            #expect(removed == ["Sources/A/left.tmp", "link", "public"])
            #expect(failed.isEmpty)
            #expect(snapshot.appeared().isEmpty)
            // A changed file stays, and nothing behind the link is touched
            #expect(try String(contentsOf: root.appendingPathComponent("Sources/A/a.swift"), encoding: .utf8) == "changed")
            #expect(fm.fileExists(atPath: outside.appendingPathComponent("keep.txt").path))
        }
        #expect(WorkCopyLeftovers.describe(["a", "b"]) == "a, b")
        #expect(WorkCopyLeftovers.describe(["a", "b", "c"], limit: 2) == "a, b and 1 more")
        #expect(WorkCopyLeftovers.describe(["a", "b"], limit: 2) == "a, b")
    }

    /// A model of a project whose test leaves a file in the work copy when a mutant's run fails, and fails while
    /// that file is there. Without the removal, every run without mutants fails after mutant 0, and the destination
    /// is given up.
    final class Leaving: MutantRunning, @unchecked Sendable {
        let file: URL
        let lock = NSLock()
        var log: [String] = []
        init(file: URL) { self.file = file }

        private var present: Bool { FileManager.default.fileExists(atPath: file.path) }

        func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
            lock.lock(); log.append("m\(mutant.id)"); lock.unlock()
            let failing = mutant.id == 0 || present
            if mutant.id == 0 { try Data("left".utf8).write(to: file) }
            let summary = failing
                ? TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                              failures: [.init(test: "T/t()", message: "failed")])
                : TestSummary(result: "Passed", totalTestCount: 3, passedTests: 3, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
            return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: failing ? 65 : 0, timedOut: false, summary: summary,
                                      activated: true, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
        }

        func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) {
            lock.lock(); log.append("c"); lock.unlock()
            return present ? (false, ["T/t()"], "log", 0.1) : (true, [], "log", 0.1)
        }
    }

    private func run(workers count: Int, in directory: URL) throws -> (MutantExecutor, Leaving) {
        let runner = Leaving(file: try workCopy(in: directory).appendingPathComponent("left.jpg"))
        return (try run(runner, workers: count, in: directory), runner)
    }

    private func workCopy(in directory: URL) throws -> URL {
        let src = directory.appendingPathComponent("work/src")
        if !FileManager.default.fileExists(atPath: src.path) {
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            try Data("let a = 1".utf8).write(to: src.appendingPathComponent("A.swift"))
        }
        return src
    }

    private func run(_ runner: any MutantRunning, workers count: Int, mutants: Int = 3, in directory: URL) throws -> MutantExecutor {
        let leftovers = WorkCopyLeftovers.snapshot(try workCopy(in: directory))
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        let journal = Journal(url: directory.appendingPathComponent("journal.jsonl"))
        try journal.start(fingerprint: "test")
        let invocation = Xcode(options: xcode, derivedData: directory)
        let executor = MutantExecutor(
            inputs: .init(session: RunSession(config: config), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0), selector: nil, timeout: 60,
                          baselineTimeout: 60, shared: nil, switchCount: mutants, confirmation: .auto, sharedDestination: count > 1, runner: runner,
                          leftovers: leftovers),
            workers: (0..<count).map { MutantExecutor.Worker(index: $0, xcode: invocation) })
        try executor.run(active: (0..<mutants).map { ConfigJournalAndReportTests.mutant($0) }, reached: Set(0..<mutants))
        journal.close()
        return executor
    }

    /// One worker: the file is removed after the first run without mutants fails, the next one passes, and the
    /// other mutants get their verdicts from runs that start where the baseline passed.
    @Test func oneWorkerRemovesWhatATestLeftAndGoesOn() throws {
        try withTemporaryDirectory { directory in
            let (executor, runner) = try run(workers: 1, in: directory)
            #expect((0..<3).map { executor.results[$0]?.status } == [.killed, .survived, .survived])
            #expect(!executor.warnings.contains { $0.kind == "workerDropped" })
            let leak = executor.warnings.first { $0.kind == "stateLeak" }
            #expect(leak?.message.contains("were removed before the next run: left.jpg") == true, "\(leak?.message ?? "none")")
            #expect(!FileManager.default.fileExists(atPath: runner.file.path))
            // A run without mutants failed on the file, the next one passed; then the other two mutants
            #expect(runner.log == ["m0", "c", "c", "m1", "m2"], "\(runner.log)")
        }
    }

    /// Several workers share the work copy: nothing is removed (a test of another worker may be writing there), and
    /// the warnings name what is there.
    @Test func severalWorkersLeaveTheFilesAndNameThem() throws {
        try withTemporaryDirectory { directory in
            let (executor, runner) = try run(workers: 2, in: directory)
            #expect(FileManager.default.fileExists(atPath: runner.file.path))
            // (Which mutants get a verdict depends on the order in which the two workers run them; what is detected
            // while they run side by side is run again alone at the end, where the file is still there.)
            let dropped = executor.warnings.filter { $0.kind == "workerDropped" }
            #expect(!dropped.isEmpty)
            #expect(dropped.contains { $0.message.contains("since the baseline and are still there: left.jpg") }, "\(dropped.map(\.message))")
            // A worker given up after the runs without mutants names itself, and so does the warning about state left
            // behind. (A worker can also be left out at the start, with a message of its own.)
            let givenUp = dropped.filter { $0.message.contains("was not used any further") }
            #expect(!givenUp.isEmpty && givenUp.allSatisfy { $0.message.hasPrefix("Worker 1 (platform=macOS)") || $0.message.hasPrefix("Worker 2 (platform=macOS)") },
                    "\(dropped.map(\.message))")
            #expect(executor.warnings.contains { $0.kind == "stateLeak" && $0.message.contains(" on worker ") && $0.message.contains("left.jpg (not removed: 2 workers use the work copy)") },
                    "\(executor.warnings.map(\.message))")
        }
    }

    /// A run that gives no result (RunnerError) is made once more; what that run left in the work copy is removed
    /// before, so that the second run gives the mutant's result.
    @Test func whatARunWithoutAResultLeftIsRemovedBeforeItIsMadeAgain() throws {
        final class NoResultFirst: MutantRunning, @unchecked Sendable {
            let file: URL
            init(file: URL) { self.file = file }
            func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
                let present = FileManager.default.fileExists(atPath: file.path)
                // The first run fails without the switch being evaluated and leaves the file; a run that finds the
                // file fails in the same way
                if attempt == 1 { try Data().write(to: file) }
                let failing = attempt == 1 || present
                let summary = failing
                    ? TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                  failures: [.init(test: "T/t()", message: "failed")])
                    : TestSummary(result: "Passed", totalTestCount: 3, passedTests: 3, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: failing ? 65 : 0, timedOut: false, summary: summary,
                                          activated: !failing, runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            }
            func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) { (true, [], "log", 0.1) }
        }
        try withTemporaryDirectory { directory in
            let runner = NoResultFirst(file: try workCopy(in: directory).appendingPathComponent("left.db"))
            let executor = try run(runner, workers: 1, mutants: 1, in: directory)
            #expect(executor.results[0]?.status == .survived, "\(executor.results[0]?.detail ?? "")")
        }
    }

    /// The tests keep failing without mutants although what they leave is removed each time: the destination is
    /// given up, and the warning says what was removed between the runs.
    @Test func theDroppedWarningNamesWhatWasRemovedBetweenTheRuns() throws {
        final class AlwaysLeaving: MutantRunning, @unchecked Sendable {
            let file: URL
            init(file: URL) { self.file = file }
            func execute(_ mutant: Mutant, worker: Int, attempt: Int) throws -> (MutantObservation, log: String) {
                let summary = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                          failures: [.init(test: "T/t()", message: "failed")])
                return (MutantObservation(key: mutant.key, id: mutant.id, attempt: attempt, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                          runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 60), "log")
            }
            func control(worker: Int, only: [String]?) -> (passed: Bool, failed: [String], log: String, seconds: Double) {
                try? Data().write(to: file)
                return (false, ["T/t()"], "log", 0.1)
            }
        }
        try withTemporaryDirectory { directory in
            let runner = AlwaysLeaving(file: try workCopy(in: directory).appendingPathComponent("cache.tmp"))
            let executor = try run(runner, workers: 1, mutants: 2, in: directory)
            let dropped = executor.warnings.first { $0.kind == "workerDropped" }
            #expect(dropped?.message.contains("were removed between these runs: cache.tmp") == true, "\(dropped?.message ?? "none")")
        }
    }
}
