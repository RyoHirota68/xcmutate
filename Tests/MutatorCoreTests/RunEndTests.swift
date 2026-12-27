import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// Decisions of a whole run and of its end that only the tests of the built executable used to reach (#203):
/// self-mutation leaves those tests out, so the mutants of these decisions were NotReached there.
@Suite struct RunEndTests {
    // MARK: The exit code

    /// A run that was stopped ends with the code for an interrupt; one that --time-limit cut short, or one cut short
    /// because the gates' result was decided, ends like a run that finished.
    @Test func onlyARunThatWasStoppedEndsAsInterrupted() {
        var report = ConfigJournalAndReportTests.report([(.killed, "App/Cart.swift")])
        #expect(!report.endsAsInterrupted)
        report.interrupted = true
        #expect(report.endsAsInterrupted)
        report.timeLimitReached = false
        report.gateDecidedEarly = false
        #expect(report.endsAsInterrupted)
        report.timeLimitReached = true
        #expect(!report.endsAsInterrupted)
        report.timeLimitReached = nil
        report.gateDecidedEarly = true
        #expect(!report.endsAsInterrupted)
    }

    /// The exit code is the first failed gate's; the reason names every failure with that code, and no other.
    @Test func theExitOfFailedGatesIsTheFirstFailure() {
        #expect(Gate.exit(of: []) == nil)
        let survived = Gate.Failure(exitCode: ExitCodes.survived, message: "--fail-on-survived: 2 mutants were not detected")
        let below = Gate.Failure(exitCode: ExitCodes.belowThreshold, message: "--fail-under: the mutation score is 50.0%, below 80.0%")
        let one = Gate.exit(of: [survived, below])
        #expect(one?.code == ExitCodes.survived)
        #expect(one?.reason == survived.message)
        let incomplete = Gate.Failure(exitCode: ExitCodes.incomplete, message: "the report is incomplete: a")
        let again = Gate.Failure(exitCode: ExitCodes.incomplete, message: "the report is incomplete: b")
        let two = Gate.exit(of: [incomplete, below, again])
        #expect(two?.code == ExitCodes.incomplete)
        #expect(two?.reason == "the report is incomplete: a\nthe report is incomplete: b")
    }

    // MARK: The end of the progress file

    /// `runEnd` has the exit code, and a message: the one given, else for a code other than 0 the reason the run
    /// set before it ended. Then the file is closed: nothing is written after it.
    @Test func theProgressFileEndsWithTheExitCodeAndItsReason() throws {
        try withTemporaryDirectory { directory in
            func ends(exitCode: Int32, message: String?, reason: String?) throws -> [String: Any] {
                let url = directory.appendingPathComponent("progress-\(UUID().uuidString).jsonl")
                let recorder = ProgressRecorder(heartbeat: .manual)
                try recorder.open(url, append: false)
                recorder.exitReason = reason
                recorder.finish(exitCode: exitCode, message: message)
                recorder.write("afterTheEnd", [:])
                let objects = try ProgressRecorderTests.events(url)
                #expect(!objects.contains { $0["event"] as? String == "afterTheEnd" })
                return try #require(objects.last { $0["event"] as? String == "runEnd" })
            }
            let failed = try ends(exitCode: ExitCodes.survived, message: nil, reason: "--fail-on-survived: 1 mutants were not detected")
            #expect(failed["exitCode"] as? Int == Int(ExitCodes.survived))
            #expect(failed["message"] as? String == "--fail-on-survived: 1 mutants were not detected")
            // A reason left from before does not explain a run that ended with 0
            let passed = try ends(exitCode: 0, message: nil, reason: "stale")
            #expect(passed["exitCode"] as? Int == 0)
            #expect(passed["message"] == nil)
            // The message given wins over the reason
            let given = try ends(exitCode: 64, message: "--progress-file: cannot write", reason: "other")
            #expect(given["message"] as? String == "--progress-file: cannot write")
        }
    }

    /// The calls of `RunProgress` that callers of the library used before `ProgressRecorder` act on
    /// `ProgressRecorder.process`. Other tests' sessions may write lines into the same recorder meanwhile; only the end
    /// is checked.
    @Test func theCallsOfRunProgressActOnTheProcessRecorder() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("progress.jsonl")
            try RunProgress.open(url, append: false)
            RunProgress.exitReason = "--fail-on-survived: 1 mutants were not detected"
            #expect(ProgressRecorder.process.exitReason == "--fail-on-survived: 1 mutants were not detected")
            RunProgress.finish(exitCode: ExitCodes.survived)
            #expect(RunProgress.exitReason == nil)
            let ends = try ProgressRecorderTests.events(url).filter { $0["event"] as? String == "runEnd" }
            #expect(ends.count == 1)
            #expect(ends.first?["exitCode"] as? Int == Int(ExitCodes.survived))
            #expect(ends.first?["message"] as? String == "--fail-on-survived: 1 mutants were not detected")
        }
    }

    /// What the command line throws, as `runEnd` gives it: the code of a failed gate, an error of the options, any
    /// other error.
    struct GateFailed: Error { let code: Int32 }
    struct Invalid: Error { let message: String }
    static func exit(_ error: Error) -> (code: Int32, message: String?) {
        switch error {
        case let gate as GateFailed: (gate.code, nil)
        case let invalid as Invalid: (64, invalid.message)
        default: (1, "\(error)")
        }
    }

    /// Each invocation ends its file with exactly one `runEnd`, whether it stopped before any phase, ended well, or
    /// ended on a failed gate; with `append` (`--resume`) the next invocation's lines follow the earlier ones, and the
    /// earlier invocation's reason does not explain the later end.
    @Test func everyInvocationEndsWithOneRunEnd() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("progress.jsonl")
            func invocation(append: Bool, _ body: (ProgressRecorder) throws -> Void) {
                let recorder = ProgressRecorder(heartbeat: .manual)
                do {
                    try recorder.open(url, append: append)
                    try recorder.recording(exit: Self.exit) { try body(recorder) }
                } catch {}
            }
            // An early error: thrown before any phase began
            invocation(append: false) { _ in throw Invalid(message: "--only: no mutant has the key k") }
            var events = try ProgressRecorderTests.events(url)
            #expect(events.map { $0["event"] as? String } == ["runEnd"])
            #expect(events.last?["exitCode"] as? Int == 64)
            #expect(events.last?["message"] as? String == "--only: no mutant has the key k")

            // A failed gate: the reason set where it was printed explains the code
            invocation(append: false) { recorder in
                recorder.begin("mutants")
                recorder.end()
                #expect(recorder.openPhase == nil)
                recorder.exitReason = "--fail-under: the mutation score is 50.0%, below 80.0%"
                throw GateFailed(code: ExitCodes.belowThreshold)
            }
            events = try ProgressRecorderTests.events(url)
            #expect(events.map { $0["event"] as? String } == ["phaseStart", "phaseEnd", "runEnd"])
            #expect(events.last?["exitCode"] as? Int == Int(ExitCodes.belowThreshold))
            #expect(events.last?["message"] as? String == "--fail-under: the mutation score is 50.0%, below 80.0%")

            // Resumed, and ended well: appended after the failed gate's lines, with an end of its own and no message
            invocation(append: true) { recorder in
                recorder.begin("mutants")
                recorder.print("resumed")
            }
            events = try ProgressRecorderTests.events(url)
            #expect(events.map { $0["event"] as? String } == ["phaseStart", "phaseEnd", "runEnd", "phaseStart", "message", "phaseEnd", "runEnd"])
            #expect(events.last?["exitCode"] as? Int == 0)
            #expect(events.last?["message"] == nil)

            // Any other error after a phase began: the phase ends, then the one runEnd
            invocation(append: true) { recorder in
                recorder.begin("build")
                throw CocoaError(.fileNoSuchFile)
            }
            events = try ProgressRecorderTests.events(url)
            #expect(events.filter { $0["event"] as? String == "runEnd" }.count == 3)
            #expect(events.suffix(3).map { $0["event"] as? String } == ["phaseStart", "phaseEnd", "runEnd"])
            #expect(events.last?["exitCode"] as? Int == 1)
        }
    }

    // MARK: Decisions of RunSession.run()

    /// A build that failed on package macros that xcodebuild was not allowed to use stops the run with the message
    /// that says what to do; any other failed build goes on to find the mutants that do not compile.
    @Test func untrustedPackageMacrosStopTheRun() {
        let message = RunSession.untrustedMacroStop(inLog: InitAndTimingTests.untrustedMacrosLog)
        #expect(message?.contains("Macro “CasePathsMacros” from package “swift-case-paths” must be enabled before it can be used") == true)
        #expect(message?.contains("-skipMacroValidation") == true)
        #expect(RunSession.untrustedMacroStop(inLog: "/w/App/Cart.swift:3:2: error: cannot find 'x' in scope\n** TEST BUILD FAILED **\n") == nil)
        #expect(RunSession.untrustedMacroStop(inLog: "") == nil)
    }

    /// The warning that workers share a destination names it (with --runner swiftpm, the machine), and says what
    /// --confirm-kills makes of a failure that comes from the other workers.
    @Test func theWarningAboutASharedDestination() {
        var options = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil,
                                   extraBuildArguments: [], extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let xcodebuild = RunSession.sharedDestinationMessage(workers: 3, xcode: options, confirmKills: .auto)
        #expect(xcodebuild.hasPrefix("3 workers run on one destination (platform=macOS), so their test processes can disturb each other. "))
        #expect(xcodebuild.hasSuffix("is run again alone at the end, and that run decides; --workers therefore saves time only on the mutants that survive."))
        options.runner = .swiftpm
        let swiftPM = RunSession.sharedDestinationMessage(workers: 2, xcode: options, confirmKills: .none)
        #expect(swiftPM.hasPrefix("2 workers run on one destination (swift test on this machine), "))
        #expect(swiftPM.hasSuffix("With --confirm-kills none, a test that fails for that reason is reported as a detection."))
    }

    /// The executor's warnings that were taken before the destinations were settled are taken again (settling may
    /// have added to one of them), and those that settling added are appended after the run's own.
    @Test func warningsOfSettlingReplaceTheirEarlierCopies() {
        let own = RunWarning(kind: "own", message: "before the mutants")
        let leak = RunWarning(kind: "stateLeak", message: "after mutant #1", key: "k1")
        var warnings = [own, leak, RunWarning(kind: "later", message: "the run's, after the executor's")]
        var grown = leak
        grown.message += " The tests failed once more."
        let added = RunWarning(kind: "stateLeak", message: "after mutant #2", key: "k2")
        RunSession.takeSettlingWarnings([grown, added], into: &warnings, start: 1, taken: 1)
        #expect(warnings.map(\.message) == ["before the mutants", "after mutant #1 The tests failed once more.", "the run's, after the executor's", "after mutant #2"])
        // Nothing added by settling, the same count: the warning that grew is still taken again
        var same = [own, leak]
        RunSession.takeSettlingWarnings([grown], into: &same, start: 1, taken: 1)
        #expect(same.map(\.message) == ["before the mutants", "after mutant #1 The tests failed once more."])
        // Fewer than were taken (cannot happen; nothing is lost or made up)
        var fewer = [own, leak]
        RunSession.takeSettlingWarnings([], into: &fewer, start: 1, taken: 1)
        #expect(fewer.map(\.message) == ["before the mutants", "after mutant #1"])
    }

    /// Warnings name the worker on which something happened only when there are several.
    @Test func warningsNameTheWorkerOnlyWhenThereAreSeveral() {
        #expect(RunSession.finalBaselinePlace(worker: 0, description: "platform=macOS") == "")
        #expect(RunSession.finalBaselinePlace(worker: 2, description: "platform=iOS Simulator,id=B") == " on worker 3 (platform=iOS Simulator,id=B)")
        let options = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil,
                                   extraBuildArguments: [], extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let worker = MutantExecutor.Worker(index: 1, xcode: Xcode(options: options, derivedData: URL(fileURLWithPath: "/tmp")))
        #expect(MutantExecutor.workerPlace(worker, of: 1) == "")
        #expect(MutantExecutor.workerPlace(worker, of: 2) == " on worker 2 (platform=macOS)")
    }
}

// MARK: The end of the required work (#474)

extension RunEndTests {
    /// Where a stop is injected into the part of a run after its mutants, which has two workers.
    enum StopAt { case nowhere, afterLastResult, duringSettling, secondFinalBaseline, afterSecondResult, readingFirstResult, duringMutants }

    struct Failed: Error {}

    /// The steps after the mutants, driven by `RunEnd.finish` with controlled functions instead of destinations.
    struct Drive {
        var end: RunEnd
        var settled = false
        var finalBaselines: [Int] = []
        var stops: [RunEnd.Phase] = []
        /// The workers given to `beforeFinalBaselines`, once per call.
        var before: [[Int]] = []
    }

    final class Flags {
        var stopped = false
        var drive = Drive(end: .completed(stateLeak: false))
    }

    static func drive(_ at: StopAt, settledWorkers: Set<Int> = [], droppedBySettling: Int? = nil, leakOn: Int? = nil,
                      throwOn: Int? = nil) throws -> Drive {
        let flags = Flags()
        flags.stopped = at == .afterLastResult || at == .duringMutants
        let end = try RunEnd.finish(
            stopped: flags.stopped, pending: at == .duringMutants ? 2 : 0, workers: [0, 1], isStopped: { flags.stopped },
            settle: {
                flags.drive.settled = true
                if at == .duringSettling { flags.stopped = true }
                return (settledWorkers, [0, 1].filter { $0 != droppedBySettling })
            },
            beforeFinalBaselines: { flags.drive.before.append($0) },
            finalBaseline: { index in
                flags.drive.finalBaselines.append(index)
                if index == throwOn { throw Failed() }
                // As RunSession's: a run or a reading of its result that the stop ended gives no result
                if at == .secondFinalBaseline, index == 1 { flags.stopped = true; return .stopped }
                if at == .readingFirstResult, index == 0 { flags.stopped = true; return .stopped }
                if at == .afterSecondResult, index == 1 { flags.stopped = true }
                return index == leakOn ? .stateLeak : .passed
            },
            onStop: { flags.drive.stops.append($0) })
        flags.drive.end = end
        return flags.drive
    }

    /// Each stop after the mutants is noticed where it happens, once, and leaves the checks that have no outcome.
    @Test func theEndOfARunIsDecidedWhereItWasStopped() throws {
        let whole = try Self.drive(.nowhere)
        #expect(whole.end == .completed(stateLeak: false) && whole.settled && whole.finalBaselines == [0, 1] && whole.stops.isEmpty)

        let duringMutants = try Self.drive(.duringMutants)
        #expect(duringMutants.end == .stopped(.mutants) && !duringMutants.settled && duringMutants.stops == [.mutants])
        #expect(duringMutants.end.stoppedCheck == nil)

        // A stop right after the last result, with no mutant pending, is a stop of the check that was to follow
        let afterLast = try Self.drive(.afterLastResult)
        #expect(afterLast.end == .stopped(.settlingDestinations, unchecked: [0, 1]))
        #expect(!afterLast.settled && afterLast.finalBaselines.isEmpty && afterLast.stops == [.settlingDestinations])

        let settling = try Self.drive(.duringSettling)
        #expect(settling.end == .stopped(.settlingDestinations, unchecked: [0, 1]) && settling.finalBaselines.isEmpty)
        #expect(settling.stops == [.settlingDestinations] && settling.before.isEmpty)
        // The workers that get a final baseline are announced once, before the first
        #expect(whole.before == [[0, 1]])

        let second = try Self.drive(.secondFinalBaseline)
        #expect(second.end == .stopped(.finalBaseline, unchecked: [1]) && second.finalBaselines == [0, 1] && second.stops == [.finalBaseline])
        #expect(second.end.stoppedCheck == .finalBaseline && second.end.uncheckedWorkers == [1])

        // A stop while the first result is read leaves both workers unchecked, and the second gets no final baseline
        let reading = try Self.drive(.readingFirstResult)
        #expect(reading.end == .stopped(.finalBaseline, unchecked: [0, 1]) && reading.finalBaselines == [0])
        // A stop after the last final baseline gave its result: every check has its outcome
        let afterSecond = try Self.drive(.afterSecondResult)
        #expect(afterSecond.end == .completed(stateLeak: false) && afterSecond.stops.isEmpty)

        // A worker whose last run was a passing run without mutants gets no final baseline
        let one = try Self.drive(.nowhere, settledWorkers: [0])
        #expect(one.finalBaselines == [1] && one.before == [[1]])
        // Every worker settled: no final baseline, and nothing announced
        let none = try Self.drive(.nowhere, settledWorkers: [0, 1])
        #expect(none.finalBaselines.isEmpty && none.before.isEmpty && none.end == .completed(stateLeak: false))
        // Nor does a worker that settling gave up
        let dropped = try Self.drive(.nowhere, droppedBySettling: 1)
        #expect(dropped.finalBaselines == [0] && dropped.end == .completed(stateLeak: false))
        let droppedThenStopped = try Self.drive(.duringSettling, droppedBySettling: 1)
        #expect(droppedThenStopped.end == .stopped(.settlingDestinations, unchecked: [0]))

        // A check that found state left behind completes the run, and keeps its results out of --reuse
        let leaked = try Self.drive(.nowhere, leakOn: 1)
        #expect(leaked.end == .completed(stateLeak: true) && leaked.end.writesFinished && !leaked.end.allowsReuse)
        // Found on the first worker, it is not undone by a second that passes
        #expect(try Self.drive(.nowhere, leakOn: 0).end == .completed(stateLeak: true))
        #expect(whole.end.allowsReuse && !second.end.allowsReuse && !afterLast.end.allowsReuse)

        // A final baseline that could not be run ends the run with its error
        #expect(throws: Failed.self) { try Self.drive(.nowhere, throwOn: 0) }
    }

    /// How a run ends as the command line ends it: interrupted (130), else the first failed gate's code, else 0.
    static func exitCode(_ report: RunReport, gate: Gate) -> Int32 {
        if report.endsAsInterrupted { return ExitCodes.interrupted }
        return Gate.exit(of: gate.evaluate(report))?.code ?? ExitCodes.success
    }

    /// The journal on disk, the lookup of a default work directory for --resume, the report, the gate and --reuse,
    /// together, for each way that the part after the mutants ends.
    @Test func theJournalTheLookupTheReportAndTheExitAgree() throws {
        try withTemporaryDirectory { base in
            let cache = base.appendingPathComponent("cache")
            let root = base.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let directory = WorkDirectoryInfo.defaultDirectory(forRoot: root, cacheRoot: cache)

            func run(_ at: StopAt, leakOn: Int? = nil) throws -> (end: RunEnd, journal: Journal) {
                let journal = Journal(url: directory.appendingPathComponent("journal/observations.jsonl"))
                try journal.start(fingerprint: "f", components: ["root": RunFingerprint.rootComponent(root), "tool": ToolInfo.version])
                for id in 0..<2 {
                    try journal.record(ConfigJournalAndReportTests.settled(MutantObservation(
                        key: "k\(id)", id: id, attempt: 1, exitStatus: 1, timedOut: false, summary: nil, activated: true,
                        runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60), status: .killed))
                }
                let end = try Self.drive(at, leakOn: leakOn).end
                #expect(RunSession.recordEnd(end, in: journal) == nil)
                journal.close()
                let read = Journal(url: journal.url)
                #expect(read.load())
                return (end, read)
            }
            func report(_ end: RunEnd, timeLimit: Bool, gateDecision: String? = nil, survived: Bool = false) -> RunReport {
                FinalReportTests.inputs {
                    $0.results = [FinalReportTests.result(0, .killed), FinalReportTests.result(1, survived ? .survived : .killed)]
                    $0.interrupted = end.interrupted
                    $0.timeLimitReached = timeLimit
                    $0.gateDecision = gateDecision
                    $0.stoppedCheck = end.stoppedCheck
                }.build()
            }
            let gate = Gate(failOnSurvived: true)

            // Completed: finished on disk, --resume refused, a passing gate passes
            let whole = try run(.nowhere)
            #expect(whole.journal.finished && whole.journal.stoppedChecks.isEmpty && whole.journal.settled.count == 2)
            #expect { try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache, resume: true) } throws: { error in
                (error as? WorkDirectoryInfo.NothingToResume)?.finished != nil
            }
            #expect(Self.exitCode(report(whole.end, timeLimit: false), gate: gate) == ExitCodes.success)

            // Stopped in the second worker's final baseline: not finished, the unchecked worker recorded, --resume finds it
            let late = try run(.secondFinalBaseline)
            #expect(!late.journal.finished && late.journal.stoppedChecks == [.init(phase: .finalBaseline, workers: [1])])
            #expect(late.journal.settled.count == 2)
            let resumed = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache, resume: true)
            #expect(resumed.directory.path == directory.path)
            resumed.lock.release()

            // The time limit with every mutant detected and nothing pending: the gate cannot be confirmed (7), and the
            // reason names the check
            let deadline = report(late.end, timeLimit: true)
            #expect(deadline.pendingKeys.isEmpty && deadline.stoppedCheck == "finalBaseline")
            #expect(Self.exitCode(deadline, gate: gate) == ExitCodes.incomplete)
            #expect(Gate.exit(of: gate.evaluate(deadline))?.reason.contains("the check for state left by earlier runs (the final baseline) was not completed before the time limit") == true)
            // A gate that the results already fail keeps its code
            #expect(Self.exitCode(report(late.end, timeLimit: true, survived: true), gate: gate) == ExitCodes.survived)
            #expect(Self.exitCode(report(late.end, timeLimit: true, survived: true), gate: Gate(failUnder: 90)) == ExitCodes.belowThreshold)
            // Without a gate the time limit is a budget: 0
            #expect(Self.exitCode(deadline, gate: Gate()) == ExitCodes.success)
            // A signal: 130
            #expect(Self.exitCode(report(late.end, timeLimit: false), gate: gate) == ExitCodes.interrupted)
            // An intentional stop of a decided gate ends with that decision, not 7
            let decided = report(late.end, timeLimit: false, gateDecision: "fails: --fail-on-survived", survived: true)
            #expect(decided.gateDecidedEarly == true && Self.exitCode(decided, gate: gate) == ExitCodes.survived)

            // Right after the last result, and during settling: the same, for the first check
            for at in [StopAt.afterLastResult, .duringSettling] {
                let stopped = try run(at)
                #expect(!stopped.journal.finished && stopped.journal.stoppedChecks == [.init(phase: .settlingDestinations, workers: [0, 1])])
                let early = report(stopped.end, timeLimit: true)
                #expect(early.stoppedCheck == "settlingDestinations" && Self.exitCode(early, gate: gate) == ExitCodes.incomplete)
            }

            // A check that found state left behind is a completed run that is not a source for --reuse
            let leaked = try run(.nowhere, leakOn: 1)
            #expect(leaked.journal.finished && !leaked.end.allowsReuse)
            #expect(Self.exitCode(report(leaked.end, timeLimit: false), gate: gate) == ExitCodes.success)

            // A run that starts anew discards what the stopped run recorded
            _ = try run(.secondFinalBaseline)
            let fresh = Journal(url: late.journal.url)
            #expect(fresh.load() && !fresh.stoppedChecks.isEmpty)
            try fresh.start(fingerprint: "other")
            #expect(fresh.stoppedChecks.isEmpty && fresh.settled.isEmpty && !fresh.finished)
            fresh.close()
        }
    }

    /// A journal that cannot be written: the run says so, and it is not marked finished.
    @Test func aJournalThatCannotBeWrittenIsReported() throws {
        try withTemporaryDirectory { base in
            let journal = Journal(url: base.appendingPathComponent("missing/observations.jsonl"))
            let message = RunSession.recordEnd(.completed(stateLeak: false), in: journal)
            #expect(message?.hasPrefix("The end of the run could not be written to the journal") == true)
            #expect(!journal.finished)
            #expect(RunSession.recordEnd(.stopped(.mutants), in: journal) == nil)
        }
    }

    /// --resume of a run stopped in its last check: no worker's check can be repeated (the work copy is made anew, the
    /// simulators made for workers are gone), and the warnings stateLeak that the run had given come back. A resumed
    /// run keeps every settled result once.
    @Test func aResumeRepeatsOnlyTheChecksItCan() throws {
        #expect(RunEnd.checksNotRepeatable(recorded: []) == [])
        #expect(RunEnd.checksNotRepeatable(recorded: [[0]]) == [0])
        #expect(RunEnd.checksNotRepeatable(recorded: [[0, 1], [1, 2]]) == [0, 1, 2])
        #expect(RunSession.checksNotRepeated([.init(phase: .finalBaseline, workers: [1])]) == ["worker 2"])


        try withTemporaryDirectory { base in
            let url = base.appendingPathComponent("journal/observations.jsonl")
            let first = Journal(url: url)
            try first.start(fingerprint: "f")
            for id in 0..<3 {
                try first.record(ConfigJournalAndReportTests.settled(MutantObservation(
                    key: "k\(id)", id: id, attempt: 1, exitStatus: 0, timedOut: false, summary: nil, activated: true,
                    runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)))
            }
            try first.record(checksStarted: [0, 1])
            #expect(first.stoppedChecks == [.init(phase: nil, workers: [0, 1])])
            let leak = RunWarning(kind: "stateLeak", message: "The tests failed once without mutants after mutant #2.", key: "k2")
            #expect(RunSession.recordEnd(.stopped(.finalBaseline, unchecked: [0]), in: first, stateLeaks: [leak]) == nil)
            #expect(first.stoppedChecks == [.init(phase: .finalBaseline, workers: [0], stateLeaks: [leak])])
            first.close()
            // The resumed run takes the results over, runs no mutant, completes its checks and finishes
            let resumed = Journal(url: url)
            #expect(resumed.load() && resumed.settled.count == 3 && !resumed.finished)
            #expect(RunSession.checksNotRepeated(resumed.stoppedChecks) == ["worker 1"])
            #expect(resumed.stoppedChecks.flatMap { $0.stateLeaks ?? [] } == [leak])
            #expect(RunSession.recordEnd(.completed(stateLeak: false), in: resumed) == nil)
            resumed.close()
            let after = Journal(url: url)
            #expect(after.load() && after.finished && after.settled.count == 3)
            #expect(after.settled.keys.sorted() == ["k0", "k1", "k2"])
        }

        // A run that died in its last checks (a second Ctrl-C, SIGKILL, an error) left no end: the workers whose checks
        // had started count as unchecked
        try withTemporaryDirectory { base in
            let url = base.appendingPathComponent("journal/observations.jsonl")
            let died = Journal(url: url)
            try died.start(fingerprint: "f")
            let leak = RunWarning(kind: "stateLeak", message: "After mutant #4, the tests failed once without mutants.", key: "k4")
            try died.record(checksStarted: [0, 1, 2], stateLeaks: [leak])
            died.close()
            let read = Journal(url: url)
            #expect(read.load() && !read.finished)
            #expect(read.stoppedChecks == [.init(phase: nil, workers: [0, 1, 2], stateLeaks: [leak])])
            #expect(RunSession.checksNotRepeated(read.stoppedChecks) == ["worker 1", "worker 2", "worker 3"])
            // A resumed run that starts its checks and completes them: the earlier run's unchecked workers stay recorded
            try read.record(checksStarted: [0, 1, 2])
            // In the running journal too: the earlier start is closed, not replaced by the new one
            #expect(read.stoppedChecks == [.init(phase: nil, workers: [0, 1, 2], stateLeaks: [leak]), .init(phase: nil, workers: [0, 1, 2])])
            try read.recordFinished()
            #expect(read.stoppedChecks == [.init(phase: nil, workers: [0, 1, 2], stateLeaks: [leak])])
            read.close()
            let again = Journal(url: url)
            #expect(again.load() && again.finished && again.stoppedChecks == [.init(phase: nil, workers: [0, 1, 2], stateLeaks: [leak])])
        }
    }

    /// The log that a warning stateLeak names is copied next to the journal, and the warning names the copy: the next
    /// run moves the logs away. A run that starts anew removes the copies.
    @Test func theLogsOfAStoppedRunAreKeptForItsResume() throws {
        try withTemporaryDirectory { base in
            let log = base.appendingPathComponent("logs/baseline-final-w1.log")
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("failed".utf8).write(to: log)
            let kept = base.appendingPathComponent("journal/stopped-logs")
            let second = base.appendingPathComponent("logs/control 3.log")
            try Data("again".utf8).write(to: second)
            let warnings = [RunWarning(kind: "stateLeak", message: "The baseline failed when run again after all mutants on worker 2 (T/t()). Log: \(log.path)"),
                            RunWarning(kind: "stateLeak", message: "After mutant #1, the tests failed once without mutants."),
                            RunWarning(kind: "stateLeak", message: "After mutant #2, the tests failed. Log: \(log.path) The tests failed once more. Log: \(second.path)")]
            let copied = RunSession.keepingLogs(of: warnings, in: kept, stamp: "1")
            let copy = kept.appendingPathComponent("1-baseline-final-w1.log")
            let secondCopy = kept.appendingPathComponent("1-control 3.log")
            #expect(copied[0].message.hasSuffix("Log: \(copy.path) (a copy kept for --resume)"))
            #expect(copied[1] == warnings[1])
            // Each of several logs, also one whose path has a space, followed by a sentence
            #expect(copied[2].message == "After mutant #2, the tests failed. Log: \(copy.path) (a copy kept for --resume) The tests failed once more. Log: \(secondCopy.path) (a copy kept for --resume)")
            #expect(try String(contentsOf: secondCopy, encoding: .utf8) == "again")
            // A path that names a directory is not a log: the message stays as it was
            // (`logs`, which a copy could be made of, as the copies are kept elsewhere)
            let logs = base.appendingPathComponent("logs")
            let folder = RunWarning(kind: "stateLeak", message: "After mutant #3, the tests failed. Log: \(logs.path) was removed.")
            #expect(RunSession.keepingLogs(of: [folder], in: kept, stamp: "2") == [folder])
            #expect(!FileManager.default.fileExists(atPath: kept.appendingPathComponent("2-logs").path))
            // A log that is gone does not stop the search: a log named after it is still copied
            let gone = base.appendingPathComponent("logs/gone.log")
            let after = RunWarning(kind: "stateLeak", message: "After mutant #4, the tests failed. Log: \(gone.path) The tests failed once more. Log: \(second.path)")
            #expect(RunSession.keepingLogs(of: [after], in: kept, stamp: "3")[0].message
                == "After mutant #4, the tests failed. Log: \(gone.path) The tests failed once more. Log: \(kept.appendingPathComponent("3-control 3.log").path) (a copy kept for --resume)")
            #expect(try String(contentsOf: copy, encoding: .utf8) == "failed")
            let journal = Journal(url: base.appendingPathComponent("journal/observations.jsonl"))
            try journal.start(fingerprint: "f")
            journal.close()
            #expect(!FileManager.default.fileExists(atPath: kept.path))
        }
    }

    /// The report says which check was stopped only when the run was stopped, and the destinations whose check cannot
    /// be repeated make a gate incomplete and the agent report not complete.
    @Test func theReportNamesTheStoppedCheckAndTheChecksNotRepeated() throws {
        let whole = FinalReportTests.inputs { $0.stoppedCheck = .finalBaseline }.build()
        #expect(whole.stoppedCheck == nil)
        let cut = FinalReportTests.inputs { $0.interrupted = true; $0.timeLimitReached = true; $0.stoppedCheck = .finalBaseline }.build()
        #expect(try FinalReportTests.json(cut).contains("\"stoppedCheck\":\"finalBaseline\""))
        var continued = FinalReportTests.inputs {
            $0.results = [FinalReportTests.result(0, .killed), FinalReportTests.result(1, .killed)]
            $0.checksNotRepeated = ["worker 2"]
        }.build()
        #expect(try FinalReportTests.json(continued).contains("\"checksNotRepeated\":[\"worker 2\"]"))
        // mutation.json (JSONReport) writes both
        let written = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: cut))) as? [String: Any])
        #expect(written["stoppedCheck"] as? String == "finalBaseline")
        let continuedWritten = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: continued))) as? [String: Any])
        #expect(continuedWritten["checksNotRepeated"] as? [String] == ["worker 2"])
        #expect(Self.exitCode(continued, gate: Gate(failOnSurvived: true)) == ExitCodes.incomplete)
        #expect(Self.exitCode(continued, gate: Gate()) == ExitCodes.success)
        #expect(AgentReport(report: continued).incompleteReasons == ["checkNotRepeated"])
        continued.checksNotRepeated = nil
        #expect(AgentReport(report: continued).complete)
        // The comparison of the tests before and after a change does not compare such runs
        #expect(DetectionComparison.compare(before: continued, after: continued, sourceDifference: { _ in nil }, selectedTests: []).problems.isEmpty)
        let problems = DetectionComparison.compare(before: continued, after: cut, sourceDifference: { _ in nil }, selectedTests: []).problems
        #expect(problems == ["the run after the change was stopped in its check for state left by earlier runs (finalBaseline)"])
        continued.checksNotRepeated = ["worker 2"]
        #expect(DetectionComparison.compare(before: continued, after: whole, sourceDifference: { _ in nil }, selectedTests: []).problems
                == ["the run before the change continued one whose check for state left by earlier runs cannot be repeated (worker 2)"])
    }
}
