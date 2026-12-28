import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// A run of all tests that stops at its first failing test goes through the driver of a shared process, so it needs
/// the run's own `xcodebuild`: with a runner of the tests' own (`MutantRunning`, which the unit tests use) it is not made.
@Suite("Runs stopped at the first failure")
struct FirstFailureRunnerTests {
    private func executor(runner: (any MutantRunning)?, in directory: URL) throws -> (MutantExecutor, Xcode) {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=iOS Simulator,id=X", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: directory, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                      workDirectory: directory.appendingPathComponent("work"))
        let journal = Journal(url: directory.appendingPathComponent("journal-\(UUID().uuidString).jsonl"))
        try journal.start(fingerprint: "test")
        let project = ControlRunTests.Project()
        let invocation = Xcode(options: xcode, derivedData: directory)
        let setup = UnitsAndDirectLaunchTests.setup([UnitsAndDirectLaunchTests.target("T", configuration: nil)], expectedTests: 4)
        let executor = MutantExecutor(
            inputs: .init(session: RunSession(config: config, stop: project.stop), config: config, journal: journal, xctestrun: directory.appendingPathComponent("none.xctestrun"),
                          xcode: invocation, evidence: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0), selector: project.selector, timeout: 60,
                          baselineTimeout: 60, shared: setup, switchCount: 1, confirmation: .auto, restore: nil, sharedDestination: false,
                          recheckSurvivors: false, runner: runner, leftovers: nil, cleanupProgress: nil),
            workers: [MutantExecutor.Worker(index: 0, xcode: invocation)])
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
}
