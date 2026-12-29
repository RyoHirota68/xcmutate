import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// A run of all tests that stops at its first failing test goes through the driver of a shared process, so it needs
/// the run's own `xcodebuild`: with a runner of the tests' own (`MutantRunning`, which the unit tests use) it is not made.
@Suite("Runs stopped at the first failure")
struct FirstFailureRunnerTests {
    private func executor(runner: (any MutantRunning)?, in directory: URL, stopAtFirstFailure: Bool = true, sharedSessions: Bool = true,
                          sharedDestination: Bool = false, randomOrder: Bool = false) throws -> (MutantExecutor, Xcode) {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=iOS Simulator,id=X", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        config.stopAtFirstFailure = stopAtFirstFailure
        let journal = Journal(url: directory.appendingPathComponent("journal-\(UUID().uuidString).jsonl"))
        try journal.start(fingerprint: "test")
        let project = ControlRunTests.Project()
        let invocation = Xcode(options: xcode, derivedData: directory)
        var target = UnitsAndDirectLaunchTests.target("T", configuration: nil)
        target.randomOrder = randomOrder
        let setup = UnitsAndDirectLaunchTests.setup([target], expectedTests: 4)
        var inputs = MutantExecutor.Inputs(session: RunSession(config: config, stop: project.stop), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0), selector: project.selector, timeout: 60,
                          baselineTimeout: 60, shared: setup, switchCount: 1, confirmation: .auto, restore: nil, sharedDestination: false,
                          recheckSurvivors: false, runner: runner, leftovers: nil, cleanupProgress: nil)
        inputs.sharedSessions = sharedSessions
        inputs.sharedDestination = sharedDestination
        let executor = MutantExecutor(inputs: inputs, workers: [MutantExecutor.Worker(index: 0, xcode: invocation)])
        return (executor, invocation)
    }

    @Test func onlyTheRunsOwnXcodebuildStopsAtTheFirstFailure() throws {
        try withTemporaryDirectory { directory in
            let mutant = ConfigJournalAndReportTests.mutant(0)
            let evidence = BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0)
            let (real, xcode) = try executor(runner: nil, in: directory)
            #expect(real.stopsAtFirstFailure(planned: (xcode, evidence, nil), mutant: mutant, provisional: false))
            let (model, xcode2) = try executor(runner: ControlRunTests.Project(), in: directory)
            #expect(!model.stopsAtFirstFailure(planned: (xcode2, evidence, nil), mutant: mutant, provisional: false))
        }
    }

    /// The inputs that turn the run of a mutant alone against all tests away from the driver, with the run's own
    /// `xcodebuild` and one unit: the option that stops at the first failure turned off, a provisional run (one
    /// that waits for the serial phase) unless each such run has a process started by the tool on a simulator of its
    /// own, and tests that run in random order.
    @Test func theRunsOwnXcodebuildStillLeavesTheFirstFailureToTheOptionsAndTheOrderOfTheTests() throws {
        try withTemporaryDirectory { directory in
            let mutant = ConfigJournalAndReportTests.mutant(0)
            let evidence = BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0)
            func stops(provisional: Bool = false, stopAtFirstFailure: Bool = true, sharedSessions: Bool = true, sharedDestination: Bool = false,
                       randomOrder: Bool = false) throws -> (Bool, MutantExecutor) {
                let (made, xcode) = try executor(runner: nil, in: directory, stopAtFirstFailure: stopAtFirstFailure, sharedSessions: sharedSessions,
                                                     sharedDestination: sharedDestination, randomOrder: randomOrder)
                return (made.stopsAtFirstFailure(planned: (xcode, evidence, nil), mutant: mutant, provisional: provisional), made)
            }
            #expect(try !stops(stopAtFirstFailure: false).0)
            // A provisional run: only with --launch-directly, and not when the workers share one destination
            #expect(try !stops(provisional: true).0)
            #expect(try stops(provisional: true, sharedSessions: false).0)
            #expect(try !stops(provisional: true, sharedSessions: false, sharedDestination: true).0)
            #expect(try stops(sharedSessions: false).0)
            // Random order: the driver would run the tests in an order of its own; said once, as a warning
            let (random, randomRun) = try stops(randomOrder: true)
            #expect(!random)
            #expect(randomRun.warnings.map(\.kind) == ["randomTestOrder"])
        }
    }
}
