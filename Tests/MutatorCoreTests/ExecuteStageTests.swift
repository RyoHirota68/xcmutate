import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The stages between the baseline and the mutants (`RunExecute.swift`): what `--reuse` takes over, the workers, the
/// limits of the runs and the processes that run the mutants, on the session of `PreparationStageTests`.
extension PreparationStageTests {
    private func killed(_ mutant: Mutant) -> MutantResult {
        MutantResult(mutant: mutant, status: .killed, killedBy: ["T/testA()"], durationSeconds: 1, attempts: 1, detail: nil)
    }

    // MARK: - --reuse

    /// Without the version of the toolchain nothing is reused, and the tests of the baseline are not listed.
    @Test func reuseWithoutTheToolchainTakesOverNothing() throws {
        let recording = try Recording()
        try withSession({ $0.reuse = true }, progress: recording.recorder) { session, selection in
            var listed = false
            let pass = session.reusePass(selected: selection.selected, active: selection.selected, reached: Set(selection.selected.map(\.id)),
                                         sources: selection.sources, toolchain: nil, baselineTests: { listed = true; return [] })
            #expect(!listed)
            #expect(pass.replayed.isEmpty && pass.reusedIDs.isEmpty && pass.environment.isEmpty)
            #expect(Set(pass.declarations.keys) == Set(selection.selected.map(\.key)))
            #expect(pass.summary.reusedCount == 0 && pass.summary.storedCount == 0)
            #expect(pass.summary.refusal == "the version of the toolchain (xcodebuild -version) could not be read")
            #expect(recording.printed.lines.contains("--reuse: nothing is reused: the version of the toolchain (xcodebuild -version) could not be read"))
        }
        try withSession({ $0.reuse = true; $0.xcode.runner = .swiftpm }) { session, selection in
            let pass = session.reusePass(selected: selection.selected, active: selection.selected, reached: [], sources: selection.sources,
                                         toolchain: nil, baselineTests: { [] })
            #expect(pass.summary.refusal == "the version of the toolchain (swift --version) could not be read")
        }
    }

    /// A reached mutant that an earlier run killed, by a test that the baseline ran and that did not change, is
    /// Killed again without a run; one that was not reached, or whose test the baseline did not run, is run.
    @Test func reuseTakesOverTheKilledOfAReachedMutant() throws {
        let recording = try Recording()
        // The work directory outside the repository, as the store written there would otherwise change the files scanned
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("ExecuteStageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try withSession({ $0.reuse = true; $0.workDirectory = work }, others: ["Tests/TTests.swift": "import XCTest\nfinal class T: XCTestCase { func testA() {} }\n"],
                        progress: recording.recorder) { session, selection in
            let m = selection.selected
            let environment = Reuse.environment(config: session.config, toolchain: "toolchain")
            let declarations = Dictionary(uniqueKeysWithValues: m.map { ($0.key, Reuse.declarationHash(source: selection.sources[$0.file] ?? "", mutant: $0)) })
            let stored = session.storeForReuse(state: ReuseState.scan(root: session.layout.copyRoot, interruptedBy: nil), environment: environment, store: nil,
                                               declarations: declarations, results: [killed(m[0]), killed(m[1])], commit: nil, allowed: true,
                                               checksNotRepeated: [], warnings: [])
            #expect(stored.storedCount == 2)
            // m[1] is not reached; m[2] was not killed
            let reached: Set<Int> = [m[0].id, m[2].id]
            let pass = session.reusePass(selected: m, active: m, reached: reached, sources: selection.sources, toolchain: "toolchain",
                                         baselineTests: { ["T/testA()"] })
            #expect(pass.environment == environment)
            #expect(pass.store?.entries.count == 2)
            #expect(pass.reusedIDs == [m[0].id])
            #expect(pass.replayed.map(\.mutant.id) == [m[0].id])
            #expect(pass.replayed.first?.status == .killed && pass.replayed.first?.reused == true && pass.replayed.first?.killedBy == ["T/testA()"])
            #expect(pass.summary.reusedCount == 1 && pass.summary.refusal == nil)
            #expect(recording.printed.lines.contains("--reuse: 1 of 2 reached mutants take over the Killed of an earlier run; 1 are run"))

            let notRun = session.reusePass(selected: m, active: m, reached: reached, sources: selection.sources, toolchain: "toolchain",
                                           baselineTests: { ["T/testB()"] })
            #expect(notRun.reusedIDs.isEmpty && notRun.summary.refusal == nil)
            let otherToolchain = session.reusePass(selected: m, active: m, reached: reached, sources: selection.sources, toolchain: "other",
                                                   baselineTests: { ["T/testA()"] })
            #expect(otherToolchain.reusedIDs.isEmpty)
            #expect(otherToolchain.summary.refusal == "the tool, the toolchain, the runner or the options for building and testing differ from the earlier run")
        }
    }

    /// A Killed that the earlier run did not confirm as the mode of this run asks is run again, and said so.
    @Test func reuseRunsAgainAKilledThatWasNotConfirmed() throws {
        let recording = try Recording()
        // The work directory outside the repository, as the store written there would otherwise change the files scanned
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("ExecuteStageTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try withSession({ $0.reuse = true; $0.workDirectory = work }, others: ["Tests/TTests.swift": "import XCTest\nfinal class T: XCTestCase { func testA() {} }\n"],
                        progress: recording.recorder) { session, selection in
            let m = selection.selected
            let environment = Reuse.environment(config: session.config, toolchain: "toolchain")
            let declarations = Dictionary(uniqueKeysWithValues: m.map { ($0.key, Reuse.declarationHash(source: selection.sources[$0.file] ?? "", mutant: $0)) })
            var narrowed = killed(m[0])
            narrowed.narrowedOnly = true
            _ = session.storeForReuse(state: ReuseState.scan(root: session.layout.copyRoot, interruptedBy: nil), environment: environment, store: nil,
                                      declarations: declarations, results: [narrowed], commit: nil, allowed: true, checksNotRepeated: [], warnings: [])
            var config = session.config
            config.confirmKills = .full
            let full = RunSession(config: config, stop: RunStop(), progress: recording.recorder)
            let pass = full.reusePass(selected: m, active: m, reached: [m[0].id], sources: selection.sources, toolchain: "toolchain",
                                      baselineTests: { ["T/testA()"] })
            #expect(pass.summary.refusal == nil)
            #expect(pass.reusedIDs.isEmpty && pass.replayed.isEmpty)
            #expect(recording.printed.lines.contains("--reuse: 1 earlier Killed are run again: they were not confirmed as --confirm-kills full asks (detected by the tests that reach the mutant alone, another mode, or stored before the mode was recorded)"))
        }
    }

    // MARK: - The workers

    /// One destination and one worker: the run's Xcode, unchanged.
    @Test func oneWorkerRunsOnTheDestinationGiven() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, _ in
            var created: [SimulatorWorkers.Device] = []
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: Fake(session: session).xctestrunFiles.chosen!, created: &created)
            #expect(setup.workers.map(\.index) == [0])
            #expect(setup.workers.first?.xcode.options.destination == "platform=macOS")
            #expect(setup.workers.first?.xcode.testDerivedDataName == "TestDerivedData")
            #expect(!setup.sharedDestination && setup.warnings.isEmpty && created.isEmpty)
            #expect(!recording.phases.contains("workers"))
        }
    }

    /// More workers than destinations on a destination that is not a simulator: they share it, each with test
    /// products of its own, and what they detect is not final.
    @Test func workersBeyondTheDestinationsShareOneThatIsNotASimulator() throws {
        let recording = try Recording()
        try withSession({ $0.workers = 3 }, progress: recording.recorder) { session, _ in
            var created: [SimulatorWorkers.Device] = []
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: Fake(session: session).xctestrunFiles.chosen!, created: &created)
            #expect(setup.workers.map(\.index) == [0, 1, 2])
            #expect(setup.workers.allSatisfy { $0.xcode.options.destination == "platform=macOS" })
            #expect(setup.workers.map(\.xcode.testDerivedDataName) == ["TestDerivedData", "TestDerivedData-w1", "TestDerivedData-w2"])
            #expect(setup.workers.allSatisfy { $0.xcode.scratchName == "SwiftPM" })
            #expect(created.isEmpty)
            #expect(setup.sharedDestination)
            let message = RunSession.sharedDestinationMessage(workers: 3, xcode: session.config.xcode, confirmKills: session.config.confirmKills)
            #expect(setup.warnings == [RunWarning(kind: "sharedDestination", message: message)])
            #expect(recording.printed.lines.contains(message))
            #expect(recording.phases.contains("workers"))
        }
    }

    /// Destinations of their own, one per worker: nothing shared.
    @Test func workersOnDestinationsOfTheirOwnShareNothing() throws {
        try withSession({ $0.additionalDestinations = ["platform=macOS,arch=x86_64"] }) { session, _ in
            var created: [SimulatorWorkers.Device] = []
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: Fake(session: session).xctestrunFiles.chosen!, created: &created)
            #expect(setup.workers.map(\.xcode.options.destination) == ["platform=macOS", "platform=macOS,arch=x86_64"])
            #expect(!setup.sharedDestination && setup.warnings.isEmpty)
        }
    }

    /// With `swift test`, each further worker builds in a copy of the first one's build directory; a copy that cannot
    /// be made stops the run.
    @Test func swiftPMWorkersBuildInCopiesOfTheBuildDirectory() throws {
        try withSession({ $0.workers = 2; $0.xcode.runner = .swiftpm }) { session, _ in
            var created: [SimulatorWorkers.Device] = []
            let xctestrun = Fake(session: session).xctestrunFiles.chosen!
            let refusal = refusal { _ = try session.workerSetup(xcode: session.xcode, xctestrun: xctestrun, created: &created) }
            #expect(refusal?.stage == "workers")
            #expect(refusal?.message.hasPrefix("the build directory could not be copied for a worker: ") == true)
            try FileManager.default.createDirectory(at: session.xcode.scratchPath, withIntermediateDirectories: true)
            try "built".write(to: session.xcode.scratchPath.appendingPathComponent("product"), atomically: true, encoding: .utf8)
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: xctestrun, created: &created)
            #expect(setup.workers.map(\.xcode.scratchName) == ["SwiftPM", "SwiftPM-w1"])
            let copy = setup.workers[1].xcode.scratchPath.appendingPathComponent("product")
            #expect((try? String(contentsOf: copy, encoding: .utf8)) == "built")
        }
    }

    /// A run that was stopped makes no workers.
    @Test func noWorkersAreMadeAfterAStop() throws {
        let stop = RunStop()
        try withSession(stop: stop) { session, _ in
            _ = stop.stop(.interrupted)
            var created: [SimulatorWorkers.Device] = []
            #expect(interrupts { _ = try session.workerSetup(xcode: session.xcode, xctestrun: Fake(session: session).xctestrunFiles.chosen!, created: &created) })
        }
    }

    /// More workers than the Mac carries on simulators is a warning under xcodebuild; not on a destination that is not
    /// a simulator, and not with `swift test`.
    @Test func moreSimulatorWorkersThanTheMacCarriesAreAWarning() throws {
        let destinations = (1..<64).map { "id=W\($0)" }
        let device = SimulatorCheck.Device(udid: "A", name: "A", state: "Booted")
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let memoryGB = Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)
        let expected = try #require(RunSession.workersAboveMachine(workers: 64, cores: cores, memoryGB: memoryGB))
        let recording = try Recording()
        try withSession({ $0.xcode.destination = "id=A"; $0.additionalDestinations = destinations }, progress: recording.recorder) { session, _ in
            var created: [SimulatorWorkers.Device] = []
            let xctestrun = Fake(session: session).xctestrunFiles.chosen!
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: xctestrun, created: &created, simulator: { _ in device })
            #expect(setup.workers.count == 64 && !setup.sharedDestination)
            #expect(setup.warnings == [RunWarning(kind: "workersAboveMachine", message: expected)])
            #expect(recording.printed.lines.contains("warning: " + expected))
            let notASimulator = try session.workerSetup(xcode: session.xcode, xctestrun: xctestrun, created: &created, simulator: { _ in nil })
            #expect(notASimulator.warnings.isEmpty)
        }
        try withSession({ $0.xcode.destination = "id=A"; $0.additionalDestinations = destinations; $0.xcode.runner = .swiftpm }) { session, _ in
            try FileManager.default.createDirectory(at: session.xcode.scratchPath, withIntermediateDirectories: true)
            var created: [SimulatorWorkers.Device] = []
            let setup = try session.workerSetup(xcode: session.xcode, xctestrun: Fake(session: session).xctestrunFiles.chosen!, created: &created,
                                                simulator: { _ in device })
            #expect(setup.workers.count == 64 && setup.warnings.isEmpty)
        }
    }

    // MARK: - The limits

    /// The limit of a run grows by a quarter for each further worker; without a line that shows when the tests start,
    /// the limits inside a run are not in use, which is a warning under xcodebuild only.
    @Test func theLimitOfARunGrowsWithTheWorkers() throws {
        let recording = try Recording()
        try withSession({ $0.timeoutFactor = 2; $0.timeoutConstant = 30 }, progress: recording.recorder) { session, _ in
            let log = session.logsDirectory.appendingPathComponent("baseline.log")
            let trace = session.tracesDirectory.appendingPathComponent("baseline.trace")
            let baseline = ProcessOutcome(status: 0, timedOut: false, duration: 100)
            let one = session.workerTimeouts(workers: 1, baseline: baseline, suiteSeconds: nil, log: log, trace: trace)
            #expect(one.timeout == 230)
            let three = session.workerTimeouts(workers: 3, baseline: baseline, suiteSeconds: nil, log: log, trace: trace)
            #expect(three.timeout == 330)
            #expect(three.warning?.kind == "limitsNotInUse")
            #expect(three.warning?.message == three.policy.limitsNotInUse)
            #expect(recording.printed.lines.contains("warning: " + (three.policy.limitsNotInUse ?? "")))
        }
        try withSession({ $0.xcode.runner = .swiftpm }) { session, _ in
            let limits = session.workerTimeouts(workers: 1, baseline: ProcessOutcome(status: 0, timedOut: false, duration: 100), suiteSeconds: nil,
                                                log: session.logsDirectory.appendingPathComponent("baseline.log"),
                                                trace: session.tracesDirectory.appendingPathComponent("baseline.trace"))
            #expect(limits.policy.limitsNotInUse != nil)
            #expect(limits.warning == nil)
        }
    }

    /// The limit of one test comes from the longest test of the baseline's log or trace, or from its longest quiet
    /// time, whichever is longest; the limits in use are said.
    @Test func theLimitOfOneTestIsTheLongestOfTheBaseline() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, _ in
            let log = session.logsDirectory.appendingPathComponent("baseline.log")
            let trace = session.tracesDirectory.appendingPathComponent("baseline.trace")
            func line(_ seconds: Double) -> String { "Test Case '-[App.T testA]' passed (\(String(format: "%.3f", seconds)) seconds).\n" }
            var baseline = ProcessOutcome(status: 0, timedOut: false, duration: 100)
            baseline.firstMarkerAfter = 4
            func expected(_ longest: Double?) -> String? {
                TimeoutPolicy.make(baselineSeconds: 100, suiteSeconds: nil, factor: session.config.timeoutFactor, constant: session.config.timeoutConstant,
                                   startupSeconds: 4, longestTestSeconds: longest).limitsInUse
            }
            for (fromLog, fromTrace, quiet) in [(20.0, 5.0, 3.0), (5.0, 20.0, 3.0), (5.0, 3.0, 20.0)] {
                try line(fromLog).write(to: log, atomically: true, encoding: .utf8)
                try line(fromTrace).write(to: trace, atomically: true, encoding: .utf8)
                baseline.longestQuiet = quiet
                let limits = session.workerTimeouts(workers: 1, baseline: baseline, suiteSeconds: nil, log: log, trace: trace)
                #expect(limits.warning == nil)
                #expect(limits.policy.limitsInUse == expected(20))
                #expect(limits.policy.limitsInUse != expected(5))
                #expect(recording.printed.lines.last == expected(20))
            }
        }
    }

    // MARK: - The processes

    /// Without shared processes or `--launch-directly`: every mutant in a process of its own under xcodebuild.
    @Test func withoutSharingTheMutantsRunUnderXcodebuild() throws {
        try withSession { session, selection in
            let setup = try processSetup(session, selection)
            #expect(setup.shared == nil && setup.launchDirectly == nil && setup.choice == nil && setup.cleanup == nil && setup.warnings.isEmpty)
        }
        try withSession({ $0.removeCrashReports = true }) { session, selection in
            let setup = try processSetup(session, selection)
            #expect(setup.cleanup != nil)
        }
    }

    /// Shared processes that cannot be used are a warning, and so is `--launch-directly` beside them.
    @Test func sharedProcessesThatCannotBeUsedAreAWarning() throws {
        let recording = try Recording()
        try withSession({ $0.sharedProcess = true; $0.launchDirectly = true }, progress: recording.recorder) { session, selection in
            let setup = try processSetup(session, selection)
            #expect(setup.shared == nil && setup.launchDirectly == nil)
            #expect(setup.warnings.map(\.kind) == ["sharedProcessUnavailable", "launchDirectlyUnavailable"])
            // Asked for: the message does not call them the default
            #expect(setup.warnings.first?.message.hasPrefix("Shared processes were not used: ") == true)
            let launchDirectly = "--launch-directly was not used: shared processes run the mutants, and they start the test host themselves already."
            #expect(setup.warnings.last?.message == launchDirectly)
            #expect(recording.printed.lines.contains { $0.hasPrefix("shared processes cannot be used (") && $0.hasSuffix("); running every mutant in a process of its own") })
            #expect(recording.printed.lines.contains(launchDirectly))
        }
    }

    /// `--launch-directly` that cannot be used is a warning, with what its attempt took.
    @Test func launchDirectlyThatCannotBeUsedIsAWarning() throws {
        let recording = try Recording()
        try withSession({ $0.launchDirectly = true }, progress: recording.recorder) { session, selection in
            let setup = try processSetup(session, selection)
            #expect(setup.shared == nil)
            let statistics = try #require(setup.launchDirectly)
            let reason = try #require(statistics.unavailable)
            let message = "--launch-directly was not used: \(reason). Every mutant was run under xcodebuild."
            #expect(setup.warnings == [RunWarning(kind: "launchDirectlyUnavailable", message: message)])
            #expect(recording.printed.lines.contains(message))
        }
    }

    /// `--shared-process auto` weighs the choice and says it.
    @Test func sharedProcessAutoWeighsTheChoice() throws {
        let recording = try Recording()
        try withSession({ $0.sharedProcessAuto = true; $0.sharedProcessByDefault = true }, progress: recording.recorder) { session, selection in
            let setup = try processSetup(session, selection)
            let choice = try #require(setup.choice)
            #expect(recording.printed.lines.contains("--shared-process auto (the default; --shared-process off: one process per mutant): \(choice.reason)"))
            if !choice.used { #expect(setup.shared == nil && setup.warnings.isEmpty) }
        }
    }

    /// With `--select-tests reach`, `--shared-process auto` weighs the second run at the start of a shared process with
    /// the suites that reach the mutants, unless the gate is not narrowed (`--no-narrow-gate`).
    @Test func sharedProcessAutoWeighsTheNarrowedGateOnlyWhenItIsNarrowed() throws {
        var reasons: [Bool: String] = [:]
        for narrowGate in [true, false] {
            try withSession({ $0.sharedProcessAuto = true; $0.narrowGate = narrowGate }) { session, selection in
                var reach = TestReach()
                for mutant in selection.selected {
                    reach.reached.insert(mutant.id)
                    reach.suites[mutant.id] = ["A"]
                    reach.tests[mutant.id] = ["A/one()", "A/two()"]
                }
                let selector = ReachSelector(reach: reach, suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                                                                    TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 30)],
                                             totalTestCount: 4)
                #expect(selector.usable)
                let setup = try processSetup(session, selection, selector: selector)
                let choice = try #require(setup.choice)
                let limits = session.workerTimeouts(workers: 1, baseline: ProcessOutcome(status: 0, timedOut: false, duration: 100), suiteSeconds: selector.suiteSeconds,
                                                    log: session.logsDirectory.appendingPathComponent("baseline.log"),
                                                    trace: session.tracesDirectory.appendingPathComponent("baseline.trace"))
                let suites = Set(selection.selected.flatMap { selector.selection(for: $0.id, evenlyEvaluated: true)?.onlyTesting ?? [] }).sorted()
                let expected = session.sharedProcessChoice(targets: [], toRun: selection.selected, timeouts: limits.policy, baselineSeconds: 100,
                                                           secondRun: narrowGate ? limits.policy.testSeconds(of: suites) : nil,
                                                           reachedSuites: narrowGate ? suites : nil, suitesNamed: true, selector: selector)
                #expect(choice.reason == expected.reason)
                reasons[narrowGate] = choice.reason
            }
        }
        #expect(reasons[true] != reasons[false])
    }

    /// `--shared-process auto` charges each unit its own target's tests only when there are several units: one unit
    /// keeps the rule of one start, with the narrowed second run, whether or not the baseline gave suite times.
    @Test func sharedProcessAutoChargesUnitsTheirOwnTargetsOnlyWhenThereAreSeveral() throws {
        try withSession { session, selection in
            func policy(_ suiteSeconds: [String: Double]) -> TimeoutPolicy {
                TimeoutPolicy(full: 300, overheadSeconds: 5, factor: 2, constant: 10, suiteSeconds: suiteSeconds, startupSeconds: 5, longestTestSeconds: nil)
            }
            // One unit without suite times: the baseline's tests after its launch (100 s - 5 s), and the narrowed second run
            let alone = session.sharedProcessChoice(targets: ["T"], toRun: selection.selected, timeouts: policy([:]), baselineSeconds: 100, secondRun: 10,
                                                    reachedSuites: nil, suitesNamed: true, selector: nil)
            #expect(alone.units == 1)
            #expect(alone.perUnit == nil)
            #expect(alone.launchSeconds == 5)
            #expect(alone.startupRunSeconds == 95)
            #expect(alone.secondRunSeconds == 10)
            #expect(alone.reason.contains("1 unit × (95.0 s + 10.0 s of tests without mutants + 5.0 s launch) = 110 s"))

            // One unit with suite times: their sum, twice, and no reason that the units' tests are not known
            let timed = session.sharedProcessChoice(targets: ["T"], toRun: selection.selected, timeouts: policy(["T/A": 20, "T/B": 30]), baselineSeconds: 100,
                                                    secondRun: nil, reachedSuites: nil, suitesNamed: true, selector: nil)
            #expect(timed.units == 1)
            #expect(timed.perUnit == nil)
            #expect(timed.startupRunSeconds == 50)
            #expect(timed.secondRunSeconds == nil)
            #expect(timed.reason.contains("1 unit × (2 × 50.0 s of tests without mutants + 5.0 s launch) = 105 s"))
            #expect(!timed.reason.contains("each unit is charged"))

            // Two units with suite times: each its own target's suites (10 s and 30 s), not the whole selection each
            let units = session.sharedProcessChoice(targets: ["A", "B"], toRun: selection.selected, timeouts: policy(["A/S": 10, "B/S": 30]), baselineSeconds: 100,
                                                    secondRun: nil, reachedSuites: nil, suitesNamed: true, selector: nil)
            #expect(units.units == 2)
            #expect(units.perUnit == true)
            #expect(units.startupRunSeconds == 40)
            #expect(units.secondRunSeconds == nil)
            #expect(units.reason.contains("2 units × 5.0 s launch + 40.0 s + 40.0 s of the tests without mutants of each unit's own target = 90 s"))
        }
    }

    /// A mutant that one test reaches is narrowed in a shared process (the driver runs it only once its switch was
    /// evaluated equally often), so `--shared-process auto` weighs the narrowed second run for it too.
    @Test func sharedProcessAutoWeighsTheNarrowedGateForMutantsThatOneTestReaches() throws {
        try withSession({ $0.sharedProcessAuto = true; $0.narrowGate = true }) { session, selection in
            var reach = TestReach()
            for mutant in selection.selected {
                reach.reached.insert(mutant.id)
                reach.suites[mutant.id] = ["A"]
                reach.tests[mutant.id] = ["A/one()"]
            }
            let selector = ReachSelector(reach: reach, suites: [TestSuiteInfo(bundle: "T", name: "A", identifier: "A", testCount: 2, seconds: 1),
                                                                TestSuiteInfo(bundle: "T", name: "B", identifier: "B", testCount: 2, seconds: 30)],
                                         totalTestCount: 4)
            let setup = try processSetup(session, selection, selector: selector)
            let choice = try #require(setup.choice)
            let limits = session.workerTimeouts(workers: 1, baseline: ProcessOutcome(status: 0, timedOut: false, duration: 100), suiteSeconds: selector.suiteSeconds,
                                                log: session.logsDirectory.appendingPathComponent("baseline.log"),
                                                trace: session.tracesDirectory.appendingPathComponent("baseline.trace"))
            func expected(narrowed: Bool) -> String {
                session.sharedProcessChoice(targets: [], toRun: selection.selected, timeouts: limits.policy, baselineSeconds: 100,
                                            secondRun: narrowed ? limits.policy.testSeconds(of: ["T/A"]) : nil, reachedSuites: narrowed ? ["T/A"] : nil,
                                            suitesNamed: true, selector: selector).reason
            }
            #expect(selector.selection(for: selection.selected[0].id, evenlyEvaluated: true)?.onlyTesting == ["T/A"])
            #expect(choice.reason == expected(narrowed: true))
            #expect(choice.reason != expected(narrowed: false))
        }
    }

    /// The starts of the units are weighed with the suites' times only when every suite has an identifier.
    @Test func suitesAreNamedOnlyWhenEachHasAnIdentifier() {
        func selector(_ identifiers: [String]) -> ReachSelector {
            ReachSelector(reach: TestReach(), suites: identifiers.enumerated().map { TestSuiteInfo(bundle: "T", name: "S\($0.offset)", identifier: $0.element,
                                                                                                  testCount: 1, seconds: 1) },
                          totalTestCount: identifiers.count)
        }
        #expect(RunSession.suitesNamed(selector(["A", "B"])))
        #expect(!RunSession.suitesNamed(selector(["A", ""])))
        #expect(!RunSession.suitesNamed(nil))
    }

    private func processSetup(_ session: RunSession, _ selection: SelectedMutants, selector: ReachSelector? = nil) throws -> ProcessSetup {
        let xctestrun = Fake(session: session).xctestrunFiles.chosen!
        var created: [SimulatorWorkers.Device] = []
        let workers = try session.workerSetup(xcode: session.xcode, xctestrun: xctestrun, created: &created)
        let limits = session.workerTimeouts(workers: 1, baseline: ProcessOutcome(status: 0, timedOut: false, duration: 100), suiteSeconds: selector?.suiteSeconds,
                                            log: session.logsDirectory.appendingPathComponent("baseline.log"),
                                            trace: session.tracesDirectory.appendingPathComponent("baseline.trace"))
        return try session.processSetup(toRun: selection.selected, selector: selector, timeouts: limits, baselineSeconds: 100, xcode: session.xcode,
                                        xctestrun: xctestrun, workers: workers, expectedTests: 3, switchCount: selection.switchCount)
    }
}
