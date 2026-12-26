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
