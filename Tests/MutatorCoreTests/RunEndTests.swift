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
                try RunProgress.open(url, append: false)
                RunProgress.exitReason = reason
                defer { RunProgress.exitReason = nil }
                RunProgress.finish(exitCode: exitCode, message: message)
                RunProgress.write("afterTheEnd", [:])
                let lines = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
                let objects = try lines.map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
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
