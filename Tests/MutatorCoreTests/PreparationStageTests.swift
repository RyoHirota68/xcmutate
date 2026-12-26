import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The stages of a run between the selection and the mutants: the build (`RunSession.buildMutants`) and the baseline
/// (`RunSession.runBaseline`), with a fake in place of xcodebuild and `swift test`.
@Suite struct PreparationStageTests {
    private static let source = """
    func isPositive(_ x: Int) -> Bool { x > 0 }
    func less(_ a: Int, _ b: Int) -> Bool { a < b }
    func both(_ a: Bool, _ b: Bool) -> Bool { a && b }
    func same(_ a: Int, _ b: Int) -> Bool { a == b }
    """

    /// Builds that fail while one of `breaking` is in them, with `log` as their log; runs of the tests that give
    /// `outcome` and `summary` and leave `trace` as the record of the switches.
    final class Fake: PreparationRunner {
        let session: RunSession
        var breaking: Set<Int> = []
        var log = "/elsewhere/Other.swift:1:1: error: cannot find 'missing' in scope\n"
        /// The switches in each build, in order.
        var builds: [Set<Int>] = []
        var xctestrunFiles: (chosen: URL?, others: [URL])
        var outcome = ProcessOutcome(status: 0, timedOut: false, duration: 10)
        var summary: TestSummary? = Fake.passed(3)
        var trace = "R 0\nA 1\n"
        var testRuns = 0

        init(session: RunSession) {
            self.session = session
            xctestrunFiles = (session.derivedData.appendingPathComponent("Build/Products/S.xctestrun"), [])
        }

        static func passed(_ count: Int, failed: Int = 0) -> TestSummary {
            TestSummary(result: failed == 0 ? "Passed" : "Failed", totalTestCount: count, passedTests: count - failed, failedTests: failed, skippedTests: 0,
                        expectedFailures: 0, failures: failed == 0 ? [] : [.init(test: "T/testA()", message: "XCTAssertEqual failed")], runningAtCrash: nil)
        }

        func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome {
            let built = Set(session.branchMaps.values.flatMap(\.branches.keys))
            builds.append(built)
            let fails = !built.isDisjoint(with: breaking)
            try (fails ? self.log : "Build succeeded\n").write(to: log, atomically: true, encoding: .utf8)
            return ProcessOutcome(status: fails ? 65 : 0, timedOut: false, duration: 2)
        }

        func xctestrun(since: Date) -> (chosen: URL?, others: [URL]) { xctestrunFiles }

        func testWithoutBuilding(_ xcode: Xcode, xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL,
                                 timeout: TimeInterval?, watch: LogWatch?) throws -> ProcessOutcome {
            testRuns += 1
            if let path = environment["TEST_RUNNER_\(session.names.trace)"] { try trace.write(toFile: path, atomically: true, encoding: .utf8) }
            try "".write(to: log, atomically: true, encoding: .utf8)
            return outcome
        }

        func summary(of bundle: URL) -> TestSummary? { summary }
    }

    /// A session over one file of four functions, with its work copy, logs and journal in place, and its selection.
    private func withSession(_ change: (inout RunConfiguration) -> Void = { _ in },
                             beforeJournal: (RunSession) throws -> Void = { _ in },
                             _ body: (RunSession, SelectedMutants) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreparationStageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.source.write(to: root.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: root, files: ["Calc.swift"], changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: root.appendingPathComponent(".xcmutate-work"))
        change(&config)
        let session = RunSession(config: config)
        for directory in [session.sourceDirectory, session.logsDirectory, session.resultsDirectory, session.tracesDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Self.source.write(to: session.sourceDirectory.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        try beforeJournal(session)
        if config.resume {
            #expect(session.journal.load())
        } else {
            try session.journal.start(fingerprint: "test")
        }
        defer { session.journal.close() }
        let selection = try SelectedMutants.make(config) { _ in }
        #expect(selection.selected.count >= 3)
        try body(session, selection)
    }

    private func build(_ session: RunSession, _ selection: SelectedMutants, _ fake: Fake) throws -> BuiltMutants {
        try session.buildMutants(selection.selected, sources: selection.sources, removedBesidePackage: [], runner: fake)
    }

    /// The stage and message of the `RunError` that `body` throws.
    private func refusal(_ body: () throws -> Void) -> (stage: String, message: String)? {
        do {
            try body()
            return nil
        } catch let RunError.stage(stage, message, log: _) {
            return (stage, message)
        } catch {
            return ("other", "\(error)")
        }
    }

    // MARK: - The build

    @Test func aBuildThatPassesKeepsEveryMutant() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            let built = try build(session, selection, fake)
            #expect(built.active.map(\.id) == selection.selected.map(\.id))
            #expect(built.compileErrors.isEmpty && built.warnings.isEmpty)
            #expect(built.buildCount == 1 && built.buildSeconds == 2)
            #expect(fake.builds == [Set(selection.selected.map(\.id))])
            #expect(built.xctestrun == fake.xctestrunFiles.chosen)
        }
    }

    /// An error that points at no mutant: bisection finds the one that breaks the build, which gets a CompileError in
    /// the result and in the journal, and the build is repeated without it.
    @Test func aMutantThatBreaksTheBuildIsFoundByBisectionAndLeftOut() throws {
        try withSession { session, selection in
            let culprit = selection.selected[1]
            let fake = Fake(session: session)
            fake.breaking = [culprit.id]
            let built = try build(session, selection, fake)
            #expect(built.active.map(\.id) == selection.selected.map(\.id).filter { $0 != culprit.id })
            #expect(built.compileErrors.map(\.mutant.key) == [culprit.key])
            #expect(built.compileErrors.first?.status == .compileError)
            #expect(built.compileErrors.first?.detail?.hasPrefix("found by bisection: /elsewhere/Other.swift:1: cannot find 'missing' in scope") == true)
            #expect(session.journal.compileErrors[culprit.key] != nil)
            // The first build, the one without the suspects, the bisection, and the build that passed
            #expect(fake.builds.first == Set(selection.selected.map(\.id)) && fake.builds.dropFirst().first == [])
            #expect(fake.builds.last == Set(built.active.map(\.id)))
            #expect(built.buildCount == fake.builds.count && built.buildSeconds == Double(2 * fake.builds.count))
        }
    }

    @Test func aBuildThatFailsWithoutACompilerErrorBlamesNoMutant() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.breaking = Set(selection.selected.map(\.id))
            fake.log = "Command PhaseScriptExecution failed with a nonzero exit code\n"
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build")
            #expect(fake.builds.count == 1)
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    @Test func theRebuildsStopAtTheirLimit() throws {
        try withSession({ $0.maxRebuilds = 0 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[0].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == "build still fails after 0 rebuilds")
            #expect(fake.builds.count == 1)
        }
    }

    @Test func theBisectionStopsAtItsLimit() throws {
        try withSession({ $0.maxBisectBuilds = 1 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[2].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == "bisect build limit (1) reached")
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    /// With `--resume`, the mutants that the journal knows not to compile are never built, and come first.
    @Test func resumingLeavesOutTheKnownCompileErrorsBeforeTheFirstBuild() throws {
        var known: Mutant?
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let selection = try SelectedMutants.make(session.config) { _ in }
            known = selection.selected[0]
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(compileError: selection.selected[0].key, detail: "error: earlier", attribution: .direct)
            earlier.close()
        }) { session, selection in
            let known = try #require(known)
            let fake = Fake(session: session)
            let built = try build(session, selection, fake)
            #expect(fake.builds == [Set(selection.selected.map(\.id)).subtracting([known.id])])
            #expect(built.compileErrors.map(\.mutant.key) == [known.key] && built.compileErrors.first?.detail == "error: earlier")
            #expect(!built.active.contains { $0.id == known.id })
        }
    }

    @Test func aBuildWithoutAnXctestrunFileStops() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.xctestrunFiles = (nil, [])
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message.contains("no .xctestrun was found") == true)
        }
    }

    @Test func severalXctestrunFilesWithoutATestPlanAreAWarning() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            let products = session.derivedData.appendingPathComponent("Build/Products")
            fake.xctestrunFiles = (products.appendingPathComponent("S_Unit_macosx.xctestrun"), [products.appendingPathComponent("S_UI_macosx.xctestrun")])
            let built = try build(session, selection, fake)
            #expect(built.warnings.map(\.kind) == ["testPlanChoice"])
            #expect(built.warnings.first?.message.contains("Used: S_Unit_macosx.xctestrun") == true)
            #expect(built.otherXctestruns == fake.xctestrunFiles.others)
        }
    }

    // MARK: - The tests

    /// Without `--select-tests` and test options, every test runs, and the journal records that choice.
    @Test func withoutASelectionEveryTestRunsAndTheChoiceIsRecorded() throws {
        try withSession { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!)
            #expect(chosen.selection?.mode == "all" && chosen.selection?.fallback == false && chosen.xcode.options.onlyTesting.isEmpty)
            #expect(chosen.warnings.isEmpty)
            #expect(session.journal.selection == TestSelectionRecord(mode: "all", onlyTesting: [], fallback: false))
        }
    }

    /// `--resume` continues only a run that chose the same tests.
    @Test func resumingNeedsTheTestsOfTheEarlierRun() throws {
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(selection: TestSelectionRecord(mode: "all", onlyTesting: ["CalcTests"], fallback: false))
            earlier.close()
        }) { session, selection in
            let stopped = refusal { _ = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!) }
            #expect(stopped?.stage == "resume" && stopped?.message.contains("the suites chosen (1 then, 0 now)") == true)
        }
    }

    // MARK: - The baseline

    private func baseline(_ session: RunSession, _ selection: SelectedMutants, _ fake: Fake, mode: String? = "all") throws -> BaselineResult {
        try session.runBaseline(Xcode(options: session.config.xcode, derivedData: session.derivedData), xctestrun: fake.xctestrunFiles.chosen!,
                                active: selection.selected, sampling: nil, shard: nil, testSelectionMode: mode, runner: fake)
    }

    @Test func aBaselineThatPassesGivesTheEvidenceTheReachAndTheTimeout() throws {
        try withSession({ $0.timeoutFactor = 2; $0.timeoutConstant = 5 }) { session, selection in
            let fake = Fake(session: session)
            let result = try baseline(session, selection, fake)
            #expect(fake.testRuns == 1)
            #expect(result.reached == [0, 1] && result.selector == nil)
            #expect(result.evidence == BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
            #expect(session.journal.baseline == result.evidence)
            #expect(result.timeout == 25 && result.report.timeoutSeconds == 25 && result.report.reachedCount == 2 && result.report.testCount == 3)
            #expect(result.warnings.isEmpty)
        }
    }

    @Test func aBaselineThatReachesNoSwitchWarnsWithTheLimitedSelection() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.trace = ""
            let result = try baseline(session, selection, fake, mode: "auto")
            #expect(result.warnings.map(\.kind) == ["noReach"])
            #expect(result.warnings.first?.message.contains("The tests were limited (auto)") == true)
        }
    }

    @Test func aBaselineThatFailsStopsTheRun() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.outcome = ProcessOutcome(status: 65, timedOut: false, duration: 10)
            fake.summary = Fake.passed(3, failed: 1)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.hasPrefix("tests fail with all mutants off (status 65)") == true)
            #expect(stopped?.message.contains("T/testA()") == true)
            #expect(session.journal.baseline == nil)
        }
    }

    @Test func aBaselineThatRunsNoTestStopsTheRun() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.summary = Fake.passed(0)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.hasPrefix("no tests ran") == true)
        }
    }

    @Test func aBaselineThatDoesNotEndInTimeSaysWhatRan() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.outcome = ProcessOutcome(status: 137, timedOut: true, duration: 600)
            fake.summary = nil
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.contains("did not end within") == true)
            #expect(stopped?.message.contains("Command (with the tool's environment variables): xcodebuild test-without-building") == true)
        }
    }

    /// `--resume` continues only a run whose baseline ran the same tests.
    @Test func resumingNeedsTheBaselineOfTheEarlierRun() throws {
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(baseline: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0))
            earlier.close()
        }) { session, selection in
            let fake = Fake(session: session)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "resume" && stopped?.message.hasPrefix("the baseline ran 3 tests (0 skipped); the run being resumed ran 4 (0 skipped)") == true)
            fake.summary = Fake.passed(4)
            let resumed = try baseline(session, selection, fake)
            #expect(resumed.evidence.testCount == 4)
        }
    }
}
