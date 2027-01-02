import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The stages of a run between the selection and the build: the start of its record or the checks of `--resume`
/// (`RunSession.startJournal`) and the work copy (`RunSession.prepareWorkCopy`); and what `run()` releases on its
/// ways out before the build.
@Suite struct RunStartTests {
    private static let source = "func isPositive(_ x: Int) -> Bool { x > 0 }\n"

    /// A git repository with one source file, its work directory under `.build/` (which git ignores), and the
    /// configuration of a run over that file.
    func withRepository(_ body: (_ root: URL, _ config: RunConfiguration) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RunStartTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.source.write(to: root.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        try ".build/\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let config = RunConfiguration(root: root, files: ["Calc.swift"], changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: root.appendingPathComponent(".build/work"))
        try body(root, config)
    }

    /// A session of `config` with the directory of its journal in place, and the mutants it selects.
    func session(_ config: RunConfiguration, progress: ProgressRecorder = .process) throws -> (RunSession, [Mutant]) {
        let session = RunSession(config: config, progress: progress)
        try FileManager.default.createDirectory(at: session.journal.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let selected = try SelectedMutants.make(config) { _ in }.selected
        #expect(!selected.isEmpty)
        return (session, selected)
    }

    // MARK: - The journal

    @Test func aNewRunStartsItsJournalAndAResumeOfItContinues() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            let started = try first.startJournal(selected: selected)
            #expect(started.checksNotRepeated.isEmpty && started.stateLeaks.isEmpty)
            first.journal.close()
            let earlier = Journal(url: first.journal.url)
            #expect(earlier.load() && earlier.header != nil && !earlier.finished)

            var resuming = config
            resuming.resume = true
            let recording = try PreparationStageTests.Recording()
            let (second, _) = try session(resuming, progress: recording.recorder)
            let resumed = try second.startJournal(selected: selected)
            defer { second.journal.close() }
            #expect(resumed.checksNotRepeated.isEmpty && resumed.stateLeaks.isEmpty)
            #expect(recording.printed.lines.contains { $0.hasPrefix("resuming the run started at ") && $0.hasSuffix(": 0 mutants already observed, 0 known compile errors") })
        }
    }

    @Test func aResumeWithoutAJournalIsRefused() throws {
        try withRepository { _, config in
            var resuming = config
            resuming.resume = true
            let (session, selected) = try session(resuming)
            do {
                _ = try session.startJournal(selected: selected)
                Issue.record("the resume was not refused")
            } catch let RunError.stage(stage, message, log) {
                #expect(stage == "resume")
                #expect(message == "no journal of an earlier run in \(session.journal.url.path); run without --resume")
                #expect(log == nil)
            }
        }
    }

    @Test func aResumeAfterTheSourcesChangedIsRefusedAndSaysWhatChanged() throws {
        try withRepository { root, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try (Self.source + "// changed\n").write(to: root.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
            var resuming = config
            resuming.resume = true
            let (second, again) = try session(resuming)
            do {
                _ = try second.startJournal(selected: again)
                Issue.record("the resume was not refused")
            } catch let RunError.stage(stage, message, _) {
                #expect(stage == "resume")
                #expect(message.contains("the sources, the options or the tool version changed since the run that was started at"))
                #expect(message.contains("What changed: "))
            }
        }
    }

    /// The checks that an earlier run started after its last mutant and that never had an outcome cannot be repeated
    /// by the run that continues it (#474); the warnings `stateLeak` recorded with them stay in the report.
    @Test func aResumeTakesOverTheChecksThatItCannotRepeat() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            let leak = RunWarning(kind: "stateLeak", message: "state left after mutant #1", key: "k1")
            try first.journal.record(checksStarted: [0, 1], stateLeaks: [leak])
            first.journal.close()
            var resuming = config
            resuming.resume = true
            let (second, _) = try session(resuming)
            let resumed = try second.startJournal(selected: selected)
            second.journal.close()
            #expect(resumed.checksNotRepeated == ["worker 1", "worker 2"])
            #expect(resumed.stateLeaks == [leak])
        }
    }

    /// A journal of the form that records one observation per line has the same fingerprint (the form is part of it
    /// only through the tool's version), and is still refused: a line may be half of a mutant's result.
    @Test func aResumeOfAJournalOfTheOlderFormIsRefused() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try Self.appendOlderObservation(to: first.journal.url)
            var resuming = config
            resuming.resume = true
            let (second, _) = try session(resuming)
            do {
                _ = try second.startJournal(selected: selected)
                Issue.record("the resume was not refused")
            } catch let RunError.stage(stage, message, _) {
                #expect(stage == "resume")
                #expect(message.contains("records one observation per line, a form this version does not continue"))
            }
        }
    }

    /// A run started anew over the record of a run with the same sources and options that did not finish says that
    /// it discards those results.
    @Test func aNewRunSaysThatItDiscardsTheResultsOfAnUnfinishedOne() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try Self.appendOlderObservation(to: first.journal.url)
            let recording = try PreparationStageTests.Recording()
            let (second, _) = try session(config, progress: recording.recorder)
            let started = try second.startJournal(selected: selected)
            second.journal.close()
            #expect(started.checksNotRepeated.isEmpty && started.stateLeaks.isEmpty)
            #expect(recording.printed.lines.contains { $0.hasPrefix("note: the run started at ") && $0.hasSuffix(" with the same sources and options did not finish; its 1 results are discarded now. --resume would have continued from them") })
            // The new record replaces the earlier one
            let started2 = Journal(url: second.journal.url)
            #expect(started2.load() && started2.recordedCount == 0)
        }
    }

    /// A run that was stopped before its first result left nothing that --resume would use: starting anew says nothing
    /// about discarding it.
    @Test func aNewRunSaysNothingAboutAnUnfinishedRunWithoutResults() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            let earlier = Journal(url: first.journal.url)
            #expect(earlier.load() && earlier.header != nil && !earlier.finished && earlier.recordedCount == 0)
            let recording = try PreparationStageTests.Recording()
            let (second, _) = try session(config, progress: recording.recorder)
            _ = try second.startJournal(selected: selected)
            second.journal.close()
            #expect(!recording.printed.lines.contains { $0.contains("results are discarded") })
        }
    }

    // MARK: - The files that the run writes (#647)

    /// `withRepository` with a test file, both committed: the state that `--resume` compares starts from a real HEAD
    /// (the fast path of `RunFingerprint.repositoryState`, which reads the untracked files).
    func withCommittedRepository(_ body: (_ root: URL, _ config: RunConfiguration) throws -> Void) throws {
        try withRepository { root, config in
            try Self.testSource.write(to: root.appendingPathComponent("CalcTests.swift"), atomically: true, encoding: .utf8)
            try Self.git(["add", "."], in: root)
            try Self.git(["commit", "-q", "-m", "first"], in: root)
            try body(root, config)
        }
    }

    private static let testSource = "import XCTest\nfinal class CalcTests: XCTestCase { func testPositive() { XCTAssertTrue(isPositive(1)) } }\n"

    @discardableResult
    static func git(_ arguments: [String], in root: URL) throws -> String {
        let result = try Subprocess.capture(["git", "-C", root.path, "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                             "-c", "commit.gpgsign=false"] + arguments, timeout: 60, interruptedBy: nil)
        #expect(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    /// Starts the journal of a run of `config`, lets `change` act on the repository, and resumes with the same inputs:
    /// nil when the resume continues, its message when it is refused.
    func resume(_ config: RunConfiguration, after change: () throws -> Void) throws -> String? {
        let (first, selected) = try session(config)
        _ = try first.startJournal(selected: selected)
        first.journal.close()
        try change()
        var resuming = config
        resuming.resume = true
        let (second, _) = try session(resuming)
        defer { second.journal.close() }
        do {
            _ = try second.startJournal(selected: selected)
            return nil
        } catch let RunError.stage(stage, message, _) {
            #expect(stage == "resume")
            return message
        }
    }

    /// The untracked files that git lists in `root` (neither ignored nor committed).
    static func untracked(in root: URL) throws -> Set<String> {
        Set(try git(["ls-files", "-z", "--others", "--exclude-standard"], in: root).split(separator: "\0").map(String.init))
    }

    /// A progress file that the run appended to, and an impact map that it wrote after its journal started, both
    /// untracked in the tree that is copied: a second invocation with the same inputs continues. The paths are given
    /// as the command line resolves them (relative to a directory, standardized), as the root is spelled and with its
    /// symbolic links resolved, and through a symbolic link to a directory.
    @Test func aResumeContinuesAfterTheRunWroteItsProgressFileAndImpactMap() throws {
        try withCommittedRepository { root, config in
            var outputs = config
            outputs.progressFile = URL(fileURLWithPath: "logs/../progress.jsonl", relativeTo: URL(fileURLWithPath: root.path, isDirectory: true)).standardizedFileURL
            outputs.writeImpactMap = root.appendingPathComponent("impact.json")
            try Data().write(to: try #require(outputs.progressFile))
            var listed: Set<String> = []
            let written = try resume(outputs) {
                try Self.append("{\"event\":\"progress\"}\n", to: try #require(outputs.progressFile))
                try "{}\n".write(to: try #require(outputs.writeImpactMap), atomically: true, encoding: .utf8)
                listed = try Self.untracked(in: root)
            }
            #expect(written == nil)
            // The test shows something only if git lists both files as untracked
            #expect(listed == ["progress.jsonl", "impact.json"])

            // The root's path as written (under a temporary directory that may be a symbolic link) and the output's
            // path with every link resolved
            var resolved = config
            resolved.progressFile = URL(fileURLWithPath: CanonicalPath.of(root)).appendingPathComponent("progress.jsonl")
            #expect(try resume(resolved, after: { try Self.append("{}\n", to: root.appendingPathComponent("progress.jsonl")) }) == nil)

            // Through a link to a directory of the tree: git lists the file by the directory's own path
            try FileManager.default.createDirectory(at: root.appendingPathComponent("out"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("out"))
            try Self.git(["add", "link"], in: root)
            try Self.git(["commit", "-q", "-m", "link"], in: root)
            var linked = config
            linked.progressFile = root.appendingPathComponent("link/progress.jsonl")
            try Data().write(to: root.appendingPathComponent("out/progress.jsonl"))
            let throughLink = try resume(linked) {
                try Self.append("{}\n", to: root.appendingPathComponent("link/progress.jsonl"))
                listed = try Self.untracked(in: root)
            }
            #expect(throughLink == nil)
            #expect(listed.contains("out/progress.jsonl"))
        }
    }

    /// What the run does not write still stops a resume, also next to its outputs: a new untracked source beside the
    /// progress file, an edited test, a changed input map, and a tracked file named as an output.
    @Test func whatTheRunDoesNotWriteStillStopsAResume() throws {
        try withCommittedRepository { root, config in
            var outputs = config
            outputs.progressFile = root.appendingPathComponent("progress.jsonl")
            outputs.writeImpactMap = root.appendingPathComponent("impact.json")
            try Data().write(to: root.appendingPathComponent("progress.jsonl"))
            let source = try resume(outputs) {
                try "func other() {}\n".write(to: root.appendingPathComponent("Other.swift"), atomically: true, encoding: .utf8)
            }
            #expect(source?.contains("the sources") == true)
            try FileManager.default.removeItem(at: root.appendingPathComponent("Other.swift"))

            #expect(try resume(outputs) {
                try (Self.testSource + "// changed\n").write(to: root.appendingPathComponent("CalcTests.swift"), atomically: true, encoding: .utf8)
            }?.contains("the sources") == true)
            try Self.git(["checkout", "--", "CalcTests.swift"], in: root)

            // --impact-map is an input: its contents count, also when the run writes another map
            var input = outputs
            input.impactMap = root.appendingPathComponent("map.json")
            try "{}\n".write(to: root.appendingPathComponent("map.json"), atomically: true, encoding: .utf8)
            #expect(try resume(input) {
                try "{\"changed\":true}\n".write(to: root.appendingPathComponent("map.json"), atomically: true, encoding: .utf8)
            } != nil)
            try FileManager.default.removeItem(at: root.appendingPathComponent("map.json"))

            // A tracked file named as the progress file: its change is a change of the sources
            var tracked = config
            tracked.progressFile = root.appendingPathComponent("CalcTests.swift")
            #expect(try resume(tracked) {
                try Self.append("// appended\n", to: root.appendingPathComponent("CalcTests.swift"))
            }?.contains("the sources") == true)
        }
    }

    /// `--reuse` compares the tree as `--resume` does: the run's untracked outputs are left out, a new source is not;
    /// a tracked file named as the progress file still counts, a tracked report stays left out as before.
    @Test func reuseLeavesOutTheRunsOutputs() throws {
        try withCommittedRepository { root, config in
            func scan(_ config: RunConfiguration) -> ReuseState {
                ReuseState.scan(root: root, ignoring: config.reportPaths.union(config.historyPaths),
                                ignoringUntracked: config.progressAndImpactMapPaths, interruptedBy: nil)
            }
            var outputs = config
            outputs.progressFile = URL(fileURLWithPath: "progress.jsonl", relativeTo: URL(fileURLWithPath: root.path, isDirectory: true)).standardizedFileURL
            outputs.writeImpactMap = URL(fileURLWithPath: CanonicalPath.of(root)).appendingPathComponent("impact.json")
            try Data().write(to: root.appendingPathComponent("progress.jsonl"))
            let before = scan(outputs)
            try Self.append("{}\n", to: root.appendingPathComponent("progress.jsonl"))
            try "{}\n".write(to: root.appendingPathComponent("impact.json"), atomically: true, encoding: .utf8)
            #expect(scan(outputs) == before)
            // Without them left out, the same change is one
            #expect(scan(config).productState != before.productState)

            try "func other() {}\n".write(to: root.appendingPathComponent("Other.swift"), atomically: true, encoding: .utf8)
            #expect(scan(outputs).productState != before.productState)
            try FileManager.default.removeItem(at: root.appendingPathComponent("Other.swift"))

            // A tracked test named as the progress file still counts
            var tracked = outputs
            tracked.progressFile = root.appendingPathComponent("CalcTests.swift")
            let withTest = scan(tracked)
            #expect(withTest.testFiles["CalcTests.swift"] != nil)
            try Self.append("// appended\n", to: root.appendingPathComponent("CalcTests.swift"))
            #expect(scan(tracked).testFiles["CalcTests.swift"] != withTest.testFiles["CalcTests.swift"])

            // A committed report is left out, tracked or not, as before #647
            try "{}\n".write(to: root.appendingPathComponent("mutation.json"), atomically: true, encoding: .utf8)
            try Self.git(["add", "mutation.json"], in: root)
            try Self.git(["commit", "-q", "-m", "report"], in: root)
            var report = config
            report.reportPaths = [root.appendingPathComponent("mutation.json").path]
            let committed = scan(report)
            try "{\"score\":1}\n".write(to: root.appendingPathComponent("mutation.json"), atomically: true, encoding: .utf8)
            #expect(scan(report) == committed)
        }
    }

    /// A file is left out for being untracked only when that is known: listed by git as untracked, or in a tree that
    /// is in no git repository. When git cannot list the files, nothing is.
    @Test func onlyFilesKnownToBeUntrackedAreLeftOut() throws {
        try withCommittedRepository { root, _ in
            try Data().write(to: root.appendingPathComponent("progress.jsonl"))
            let paths: Set<String> = [root.appendingPathComponent("progress.jsonl").path, root.appendingPathComponent("CalcTests.swift").path]
            #expect(RunSession.untrackedFiles(among: paths, root: root, interruptedBy: nil) == ["progress.jsonl"])
            // A damaged index: git fails to list, so neither file is known to be untracked
            try Data("not an index".utf8).write(to: root.appendingPathComponent(".git/index"))
            #expect(RunSession.untrackedFiles(among: paths, root: root, interruptedBy: nil).isEmpty)
            // No git repository: nothing is tracked
            try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))
            #expect(RunSession.untrackedFiles(among: paths, root: root, interruptedBy: nil) == ["progress.jsonl", "CalcTests.swift"])
        }
    }

    /// Before the first commit the state is read from every file: a staged test named as the progress file still
    /// counts, an untracked progress file does not.
    @Test func withoutACommitAStagedFileNamedAsAnOutputCounts() throws {
        try withRepository { root, _ in
            try "import XCTest\n".write(to: root.appendingPathComponent("CalcTests.swift"), atomically: true, encoding: .utf8)
            try Self.git(["add", "CalcTests.swift"], in: root)
            try Data().write(to: root.appendingPathComponent("progress.jsonl"))
            func state(_ paths: Set<String>) -> String? { RunFingerprint.repositoryState(root, ignoringUntracked: paths, interruptedBy: nil) }
            let staged: Set<String> = [root.appendingPathComponent("CalcTests.swift").path]
            let untracked: Set<String> = [root.appendingPathComponent("progress.jsonl").path]
            let before = (staged: try #require(state(staged)), untracked: try #require(state(untracked)))
            try Self.append("// appended\n", to: root.appendingPathComponent("CalcTests.swift"))
            try Self.append("{}\n", to: root.appendingPathComponent("progress.jsonl"))
            #expect(state(staged) != before.staged)
            try Self.git(["add", "CalcTests.swift"], in: root)
            let afterTest = try #require(state(untracked))
            try Self.append("{}\n", to: root.appendingPathComponent("progress.jsonl"))
            #expect(state(untracked) == afterTest)
        }
    }

    /// A progress file that is itself a symbolic link: git lists the link by its own path, and both the link and its
    /// target are the run's; the tree is not dirty, and a resume after the run appended through the link continues.
    @Test func aProgressFileThatIsALinkIsLeftOutByItsOwnPathAndItsTarget() throws {
        try withCommittedRepository { root, config in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("out"), withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent("out/p.jsonl"))
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("progress.jsonl").path, withDestinationPath: "out/p.jsonl")
            var linked = config
            linked.progressFile = root.appendingPathComponent("progress.jsonl")
            let session = RunSession(config: linked)
            #expect(RunSession.commit(of: root, ignoring: session.ownPaths, interruptedBy: nil)?.changes == [])
            var listed: Set<String> = []
            let resumed = try resume(linked) {
                try Self.append("{}\n", to: root.appendingPathComponent("progress.jsonl"))
                listed = try Self.untracked(in: root)
            }
            #expect(resumed == nil)
            #expect(listed == ["progress.jsonl", "out/p.jsonl"])
        }
    }

    /// The untracked files that the run writes are not copied into the work copy, which is built from what --resume
    /// and --reuse compare; a tracked file at such a path is copied.
    @Test func theWorkCopyLeavesOutTheUntrackedOutputs() throws {
        try withCommittedRepository { root, config in
            var outputs = config
            outputs.progressFile = root.appendingPathComponent("progress.jsonl")
            outputs.writeImpactMap = root.appendingPathComponent("Calc.swift")
            outputs.reportPaths = [root.appendingPathComponent("report.json").path]
            for name in ["progress.jsonl", "report.json", "data.json"] {
                try "{}\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            let session = RunSession(config: outputs)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            _ = try session.prepareWorkCopy()
            let files = try FileManager.default.contentsOfDirectory(atPath: session.sourceDirectory.path).sorted()
            #expect(files == [".gitignore", "Calc.swift", "CalcTests.swift", "data.json"])
        }
    }

    // MARK: - A damaged journal (#649)

    /// The result of one mutant, as a line of the journal.
    static func settledLine(_ key: String) throws -> String {
        let settled = ConfigJournalAndReportTests.settled(ConfigJournalAndReportTests.observation(key, id: 0))
        return String(decoding: try JSONEncoder().encode(JournalLine(settled: settled)), as: UTF8.self)
    }

    /// Appends `text` to the file at `url` as it is.
    static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// A refused resume: the stage and the message, with the journal's bytes unchanged.
    func expectRefusal(_ resuming: RunConfiguration, journal url: URL, _ check: (String) -> Void) throws {
        let before = try Data(contentsOf: url)
        let (second, selected) = try session(resuming)
        do {
            _ = try second.startJournal(selected: selected)
            Issue.record("the resume was not refused")
        } catch let RunError.stage(stage, message, _) {
            #expect(stage == "resume")
            check(message)
        }
        second.journal.close()
        #expect(try Data(contentsOf: url) == before)
    }

    /// A resume of a journal whose last line was not written to its end cuts that line off and continues; its mutant
    /// has no result.
    @Test func aResumeRepairsAnUnfinishedLastLineAndContinues() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            let url = first.journal.url
            try Self.append(try Self.settledLine("done") + "\n", to: url)
            let whole = try Data(contentsOf: url)
            try Self.append(String(try Self.settledLine("torn").prefix(30)), to: url)
            var resuming = config
            resuming.resume = true
            let (second, _) = try session(resuming)
            _ = try second.startJournal(selected: selected)
            // Not cut off before the run writes: a later refusal (after the build) would leave the file as it is
            #expect(try Data(contentsOf: url) != whole)
            #expect(Set(second.journal.settled.keys) == ["done"])
            try second.journal.record(checksStarted: [0])
            #expect(try Data(contentsOf: url).prefix(whole.count) == whole)
            second.journal.close()
            let again = Journal(url: url)
            #expect(again.load() && again.loadOutcome == .complete && again.stoppedChecks.count == 1)
        }
    }

    /// The journal of a run with other sources, whose last line was not written to its end: the resume is refused for
    /// the fingerprint, and the half line stays.
    @Test func aRefusedResumeLeavesAnUnfinishedLastLine() throws {
        try withRepository { root, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try Self.append(String(try Self.settledLine("torn").prefix(30)), to: first.journal.url)
            try (Self.source + "// changed\n").write(to: root.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
            var resuming = config
            resuming.resume = true
            try expectRefusal(resuming, journal: first.journal.url) { message in
                #expect(message.contains("the sources, the options or the tool version changed since the run that was started at"))
            }
        }
    }

    /// A header that cannot be read: refused as damaged (not as a missing journal), and left as it is.
    @Test func aResumeOfAJournalWithADamagedHeaderIsRefused() throws {
        try withRepository { _, config in
            let (first, _) = try session(config)
            let url = first.journal.url
            try (#"{"header":{"tool":"xcmutate","#.data(using: .utf8)! + Data("\n".utf8) + Data((try Self.settledLine("k") + "\n").utf8)).write(to: url)
            var resuming = config
            resuming.resume = true
            try expectRefusal(resuming, journal: url) { message in
                #expect(message == RunSession.damagedJournal(url, line: 1, offset: 0))
                #expect(message.contains("line 1 of the journal") && message.contains("Run without --resume to start anew"))
            }
        }
    }

    /// A whole line in the middle that cannot be read, followed by the start of the checks (#474): the resume does not
    /// skip it to take over results or checks, and leaves the file as it is.
    @Test func aResumeOfAJournalWithADamagedLineInTheMiddleIsRefused() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            let url = first.journal.url
            let offset = try Data(contentsOf: url).count
            try Self.append(#"{"settled":{"key":"k1","# + "\n", to: url)
            try Self.append(try Self.settledLine("k2") + "\n" + #"{"checksStarted":{"workers":[0]}}"# + "\n", to: url)
            var resuming = config
            resuming.resume = true
            try expectRefusal(resuming, journal: url) { message in
                #expect(message == RunSession.damagedJournal(url, line: 2, offset: offset))
            }
        }
    }

    /// The half line cannot be cut off: the first record of the resumed run fails, and nothing is added to the journal.
    @Test func aResumeWhoseRepairFailsWritesNothing() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            let url = first.journal.url
            try Self.append(String(try Self.settledLine("torn").prefix(30)), to: url)
            let before = try Data(contentsOf: url)
            var resuming = config
            resuming.resume = true
            let (second, _) = try session(resuming)
            struct Refused: Error {}
            second.journal.truncate = { _, _ in throw Refused() }
            _ = try second.startJournal(selected: selected)
            do {
                try second.journal.record(checksStarted: [0])
                Issue.record("the record was written")
            } catch let refused as JournalWriteRefused {
                #expect(refused.reason.contains("could not be cut off") && refused.reason.contains("nothing was added to the journal"))
            }
            #expect(throws: JournalWriteRefused.self) { try second.journal.record(checksStarted: [0]) }
            second.journal.close()
            #expect(try Data(contentsOf: url) == before)
        }
    }

    /// A run started anew replaces a damaged journal without repairing it first: the repair would fail here, and the
    /// run starts all the same.
    @Test func aNewRunReplacesAJournalWithoutRepairingIt() throws {
        try withRepository { _, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try Self.append(String(try Self.settledLine("torn").prefix(30)), to: first.journal.url)
            let (second, _) = try session(config)
            second.journal.truncate = { _, _ in Issue.record("the journal was repaired") }
            _ = try second.startJournal(selected: selected)
            try second.journal.record(checksStarted: [0])
            second.journal.close()
            let fresh = Journal(url: second.journal.url)
            #expect(fresh.load() && fresh.loadOutcome == .complete && fresh.recordedCount == 0 && fresh.stoppedChecks.count == 1)
        }
    }

    /// Appends one line of the older form (one observation by itself) to the journal at `url`.
    static func appendOlderObservation(to url: URL) throws {
        let line = #"{"observation":{"key":"k1","id":0,"attempt":1,"exitStatus":0,"timedOut":false,"activated":true,"durationSeconds":1,"timeoutSeconds":10}}"# + "\n"
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }

    // MARK: - The work copy

    @Test func theWorkCopyHoldsTheFilesThatGitKnowsAndIsAPhase() throws {
        try withRepository { root, config in
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".build"), withIntermediateDirectories: true)
            try "not copied\n".write(to: root.appendingPathComponent(".build/ignored.txt"), atomically: true, encoding: .utf8)
            var prepared = config
            // The command runs in the copy and is told the original root
            prepared.prepareCommand = "printf '%s' \"$\(RunSession.originalRootEnvironmentVariable)\" > prepared.txt"
            let recording = try PreparationStageTests.Recording()
            let session = RunSession(config: prepared, progress: recording.recorder)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            let copy = try session.prepareWorkCopy()
            #expect(copy.files == 2)
            #expect(copy.removedBesidePackage.isEmpty)
            let files = try FileManager.default.contentsOfDirectory(atPath: session.sourceDirectory.path).sorted()
            #expect(files == [".gitignore", "Calc.swift", "prepared.txt"])
            #expect(try String(contentsOf: session.sourceDirectory.appendingPathComponent("prepared.txt"), encoding: .utf8) == root.path)
            #expect(recording.phases == ["work copy"])
            #expect(recording.printed.lines.contains("work copy: 2 files at \(session.layout.sourceDirectory.path)"))
        }
    }

    /// A work directory inside the tree that git does not ignore (`.build/work`, with no `.gitignore` rule for it):
    /// the copy leaves it out, run after run, and keeps a sibling whose name starts the same (#651).
    @Test func theWorkCopyLeavesOutAWorkDirectoryThatGitDoesNotIgnore() throws {
        try withRepository { root, config in
            let fm = FileManager.default
            try "".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            func write(_ text: String, _ path: String) throws {
                let url = root.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            try write("{}\n", ".build/work/journal/observations.jsonl")
            try write("cache\n", ".build/work/cache/entry")
            try write("kept\n", ".build/work2/keep.txt")
            try write("kept\n", ".build/workspace.txt")
            WorkDirectoryInfo.write(to: config.workDirectory, root: root, interruptedBy: nil)
            #expect(WorkDirectoryGuard.refusal(directory: config.workDirectory, root: root, copyRoot: nil,
                                               trackedInside: { WorkDirectoryGuard.gitTracks(inside: $0, in: root, interruptedBy: nil) }) == nil)
            let session = RunSession(config: config, progress: try PreparationStageTests.Recording().recorder)
            try fm.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            for _ in 0..<2 {
                let copy = try session.prepareWorkCopy()
                let copied = fm.enumerator(atPath: session.sourceDirectory.path)?.allObjects.compactMap { $0 as? String }
                    .filter { !$0.hasPrefix(".build/work/") && $0 != ".build/work" } ?? []
                #expect(Set(copied).isSuperset(of: [".build/work2/keep.txt", ".build/workspace.txt", "Calc.swift", ".gitignore"]))
                #expect(!fm.fileExists(atPath: session.sourceDirectory.appendingPathComponent(".build/work").path))
                #expect(copy.files == 4)
            }
            // The state that --resume compares leaves the work directory out too: a new line in the journal changes
            // nothing, a change of the sibling does
            let before = RunFingerprint.repositoryState(root, excluding: [config.workDirectory], interruptedBy: nil)
            try write("{}\n{}\n", ".build/work/journal/observations.jsonl")
            #expect(RunFingerprint.repositoryState(root, excluding: [config.workDirectory], interruptedBy: nil) == before)
            // (also without the work directory named: it holds the marker file)
            #expect(RunFingerprint.repositoryState(root, interruptedBy: nil) == before)
            try write("changed\n", ".build/work2/keep.txt")
            #expect(RunFingerprint.repositoryState(root, excluding: [config.workDirectory], interruptedBy: nil) != before)
            // And so does the scan of --reuse
            let scanned = ReuseState.scan(root: root, excluding: [config.workDirectory], interruptedBy: nil)
            try write("{}\n{}\n{}\n", ".build/work/journal/observations.jsonl")
            #expect(ReuseState.scan(root: root, excluding: [config.workDirectory], interruptedBy: nil) == scanned)
        }
    }

    /// A work directory in which git tracks a file is refused before anything is deleted: the copy would leave that
    /// file out (#651). A tracked file in a sibling whose name starts the same is no reason.
    @Test func aWorkDirectoryThatHoldsTrackedFilesIsRefused() throws {
        try withRepository { root, config in
            let fm = FileManager.default
            try "".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try fm.createDirectory(at: root.appendingPathComponent(".build/work2"), withIntermediateDirectories: true)
            try "x\n".write(to: root.appendingPathComponent(".build/work2/tracked.txt"), atomically: true, encoding: .utf8)
            _ = try Subprocess.capture(["git", "-C", root.path, "add", "-f", ".build/work2/tracked.txt"], interruptedBy: nil)
            func refusal() -> WorkDirectoryGuard.Refusal? {
                WorkDirectoryGuard.refusal(directory: config.workDirectory, root: root, copyRoot: nil,
                                           trackedInside: { WorkDirectoryGuard.gitTracks(inside: $0, in: root, interruptedBy: nil) })
            }
            #expect(refusal() == nil)
            let tracked = root.appendingPathComponent(".build/work/src/tracked.txt")
            try fm.createDirectory(at: tracked.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x\n".write(to: tracked, atomically: true, encoding: .utf8)
            _ = try Subprocess.capture(["git", "-C", root.path, "add", "-f", ".build/work/src/tracked.txt"], interruptedBy: nil)
            // Even in a directory that the tool made
            WorkDirectoryInfo.write(to: config.workDirectory, root: root, interruptedBy: nil)
            #expect(refusal()?.description.contains("git tracks files inside the directory (.build/work/src/tracked.txt)") == true)
            // Also when the environment makes git read pathspecs literally (set for git alone: tests run in parallel)
            let literal = try Subprocess.capture(WorkDirectoryGuard.trackedArguments(top: CanonicalPath.of(root), relative: ".build/work"),
                                                 environment: ["GIT_LITERAL_PATHSPECS": "1"], interruptedBy: nil)
            #expect(literal.status == 0 && literal.output.contains(".build/work/src/tracked.txt"), "\(literal.output)")
            do {
                _ = try RunSession.lockWorkDirectory(config, stop: RunStop())
                Issue.record("the work directory was not refused")
            } catch let RunError.stage(stage, message, _) {
                #expect(stage == "work-dir")
                #expect(message.contains("git tracks files inside"))
            }
            #expect(fm.fileExists(atPath: tracked.path))
        }
    }

    /// When git cannot list the files, the run stops at the stage `prepare` (exit code 2), and the copy is not made
    /// from a walk of the directory (#651).
    @Test func aWorkCopyThatGitCannotListStopsTheRun() throws {
        try withRepository { root, config in
            try "garbage".write(to: root.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
            let session = RunSession(config: config, progress: try PreparationStageTests.Recording().recorder)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            do {
                _ = try session.prepareWorkCopy()
                Issue.record("the copy was made")
            } catch let RunError.stage(stage, message, _) {
                #expect(stage == "prepare")
                #expect(message.contains("could not be listed with git"))
            }
        }
    }

    /// A resume when git cannot list the files stops on that, not on sources that look changed (#651).
    @Test func aResumeThatCannotListTheFilesSaysSo() throws {
        try withRepository { root, config in
            let (first, selected) = try session(config)
            _ = try first.startJournal(selected: selected)
            first.journal.close()
            try "garbage".write(to: root.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
            var resuming = config
            resuming.resume = true
            let (second, _) = try session(resuming)
            do {
                _ = try second.startJournal(selected: selected)
                Issue.record("the resume was not stopped")
            } catch let RunError.stage(stage, message, _) {
                #expect(stage == "prepare")
                #expect(message.contains("could not be listed with git"), "\(message)")
                // git's own words, which say what to repair
                #expect(message.contains("index"), "\(message)")
            }
            second.journal.close()
        }
    }

    @Test func aPrepareCommandThatFailsStopsTheRunWithItsLog() throws {
        try withRepository { _, config in
            var prepared = config
            prepared.prepareCommand = "echo preparing; exit 3"
            let session = RunSession(config: prepared)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            do {
                _ = try session.prepareWorkCopy()
                Issue.record("the failure of the command did not stop the run")
            } catch let RunError.stage(stage, message, log) {
                #expect(stage == "prepare")
                #expect(message == "prepare command failed with status 3")
                let path = session.logsDirectory.appendingPathComponent("prepare.log").path
                #expect(log == path)
                #expect(try String(contentsOfFile: path, encoding: .utf8).contains("preparing"))
            }
        }
    }

    /// A run that is stopped while `--prepare` runs ends as interrupted, not as a failed command: the command was
    /// stopped by the run before it finished.
    @Test func aRunStoppedDuringThePrepareCommandIsInterrupted() throws {
        try withRepository { _, config in
            var prepared = config
            prepared.prepareCommand = "touch started && sleep 60 && touch finished"
            let session = RunSession(config: prepared)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            let started = session.sourceDirectory.appendingPathComponent("started")
            // The run is stopped once the command has started, from a thread of its own: a timer on a shared queue may
            // not fire until the command has ended when the other tests keep that queue's threads busy (#603). The
            // stop alone goes to the thread: it is Sendable, the session is not
            let stop = session.stop
            let stopper = Thread {
                let deadline = Date().addingTimeInterval(120)
                while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { usleep(20_000) }
                stop.stop(.interrupted)
            }
            stopper.start()
            do {
                _ = try session.prepareWorkCopy()
                Issue.record("the stop did not end the stage")
            } catch RunError.interrupted {
            }
            #expect(FileManager.default.fileExists(atPath: started.path))
            #expect(!FileManager.default.fileExists(atPath: session.sourceDirectory.appendingPathComponent("finished").path))
        }
    }

    /// `--package`: the workspaces and projects beside `Package.swift` are removed from the copy, not from the tree.
    @Test func thePackageBuildRemovesTheProjectsBesideItInTheCopy() throws {
        try withRepository { root, config in
            try "// swift-tools-version:5.9\n".write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
            let project = root.appendingPathComponent("App.xcodeproj")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try "{}\n".write(to: project.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
            var package = config
            package.xcode.workingDirectory = RunSession(config: config).sourceDirectory.path
            let recording = try PreparationStageTests.Recording()
            let session = RunSession(config: package, progress: recording.recorder)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            let copy = try session.prepareWorkCopy()
            #expect(copy.removedBesidePackage == ["App.xcodeproj"])
            #expect(!FileManager.default.fileExists(atPath: session.sourceDirectory.appendingPathComponent("App.xcodeproj").path))
            #expect(FileManager.default.fileExists(atPath: project.path))
            #expect(recording.printed.lines.contains("work copy: removed App.xcodeproj beside Package.swift in the copy, so that xcodebuild builds the package (--package)"))

            // With a project or workspace given, xcodebuild builds that one: nothing is removed
            var given = package
            given.xcode.container = ["-project", "App.xcodeproj"]
            let kept = RunSession(config: given)
            #expect(try kept.prepareWorkCopy().removedBesidePackage.isEmpty)
            #expect(FileManager.default.fileExists(atPath: kept.sourceDirectory.appendingPathComponent("App.xcodeproj").path))
        }
    }

    #if os(macOS)
    /// macOS only: the clone is `cp -c` (APFS), and runs on Linux refuse `--package-cache`.
    @Test func thePackageCacheIsClonedOnceIntoDerivedData() throws {
        try withRepository { root, config in
            let cache = root.appendingPathComponent(".build/cache")
            try FileManager.default.createDirectory(at: cache.appendingPathComponent("checkouts"), withIntermediateDirectories: true)
            try "a package\n".write(to: cache.appendingPathComponent("checkouts/Package.swift"), atomically: true, encoding: .utf8)
            var cached = config
            cached.packageCache = cache
            let recording = try PreparationStageTests.Recording()
            let session = RunSession(config: cached, progress: recording.recorder)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            _ = try session.prepareWorkCopy()
            let target = session.derivedData.appendingPathComponent("SourcePackages")
            #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("checkouts/Package.swift").path))
            #expect(recording.printed.lines.contains("package cache cloned into \(target.path)"))
            // A clone that is there already is kept
            _ = try session.prepareWorkCopy()
            #expect(recording.printed.lines.filter { $0.hasPrefix("package cache cloned") }.count == 1)
        }
    }

    /// DerivedData of an earlier run without the cache is there already: the clone is made into it.
    @Test func thePackageCacheIsClonedIntoDerivedDataThatIsThereAlready() throws {
        try withRepository { root, config in
            let cache = root.appendingPathComponent(".build/cache")
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try "a package\n".write(to: cache.appendingPathComponent("Package.resolved"), atomically: true, encoding: .utf8)
            var cached = config
            cached.packageCache = cache
            let session = RunSession(config: cached)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: session.derivedData.appendingPathComponent("Build"), withIntermediateDirectories: true)
            _ = try session.prepareWorkCopy()
            #expect(FileManager.default.fileExists(atPath: session.derivedData.appendingPathComponent("SourcePackages/Package.resolved").path))
        }
    }

    @Test func aPackageCacheThatCannotBeClonedStopsTheRunWithItsLog() throws {
        try withRepository { root, config in
            var cached = config
            cached.packageCache = root.appendingPathComponent(".build/no-cache")
            let session = RunSession(config: cached)
            try FileManager.default.createDirectory(at: session.logsDirectory, withIntermediateDirectories: true)
            do {
                _ = try session.prepareWorkCopy()
                Issue.record("the failed clone did not stop the run")
            } catch let RunError.stage(stage, message, log) {
                #expect(stage == "prepare")
                #expect(message == "failed to clone the package cache \(cached.packageCache!.path)")
                #expect(log == session.logsDirectory.appendingPathComponent("package-cache.log").path)
            }
            #expect(!FileManager.default.fileExists(atPath: session.derivedData.appendingPathComponent("SourcePackages").path))
        }
    }
    #endif

    // MARK: - The ways out of run() before the build

    /// No mutant selected: one report without a baseline, and the work directory is free again.
    @Test func aRunWithoutMutantsReturnsOneReportAndReleasesTheWorkDirectory() throws {
        try withRepository { _, config in
            var empty = config
            empty.changedLines = [:]
            let report = try RunSession(config: empty).run()
            #expect(report.results.isEmpty)
            #expect(report.baseline == nil)
            #expect(report.warnings.filter { $0.kind == "notActivated" }.isEmpty)
            let lock = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            lock.release()
        }
    }

    /// A stage that throws (here: a resume without a journal) leaves the work directory free, and has made no work copy.
    @Test func aRunThatStopsWithAnErrorReleasesTheWorkDirectory() throws {
        try withRepository { _, config in
            var resuming = config
            resuming.resume = true
            let session = RunSession(config: resuming)
            #expect(throws: RunError.self) { _ = try session.run() }
            #expect(!FileManager.default.fileExists(atPath: session.sourceDirectory.path))
            let lock = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            lock.release()
        }
    }

    /// A session given the lock with `releasesHeldLock` false leaves the directory locked when it returns and when it
    /// throws, until the caller releases it (the command line writes its reports in between, #650). Another lock
    /// request meanwhile finds it busy.
    @Test func aSessionThatLeavesTheLockToItsCallerKeepsTheDirectoryLocked() throws {
        try withRepository { _, config in
            var empty = config
            empty.changedLines = [:]
            var resuming = config
            resuming.resume = true
            for (name, runConfig, throwsError) in [("returns", empty, false), ("throws", resuming, true)] {
                let lock = try RunSession.lockWorkDirectory(runConfig, stop: RunStop())
                let session = RunSession(config: runConfig)
                session.heldLock = lock
                session.releasesHeldLock = false
                if throwsError {
                    #expect(throws: RunError.self) { _ = try session.run() }
                } else {
                    _ = try session.run()
                }
                #expect(throws: WorkDirectoryLock.Busy.self, "\(name)") { _ = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test") }
                #expect(WorkDirectoryLock.isHeld(config.workDirectory), "\(name)")
                lock.release()
                lock.release()
                let again = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
                again.release()
            }
        }
    }

    /// A caller of the library that hands its lock to the session and leaves `releasesHeldLock` at its default gets
    /// it released when `run()` returns, while the session and the lock are still referenced; contradictory fields
    /// stop such a run before it makes anything, and release the lock too.
    @Test func aHeldLockIsReleasedByDefault() throws {
        try withRepository { _, config in
            var empty = config
            empty.changedLines = [:]
            let lock = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            let session = RunSession(config: empty)
            #expect(session.releasesHeldLock)
            session.heldLock = lock
            _ = try session.run()
            let again = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            again.release()
            withExtendedLifetime((session, lock)) {}

            var contradictory = empty
            contradictory.sharedProcess = true
            contradictory.sharedProcessAuto = true
            let held = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            let refused = RunSession(config: contradictory)
            refused.heldLock = held
            #expect { _ = try refused.run() } throws: { error in
                guard case RunError.stage("configuration", _, _) = error else { return false }
                return true
            }
            #expect(!FileManager.default.fileExists(atPath: refused.sourceDirectory.path))
            let free = try WorkDirectoryLock.acquire(config.workDirectory, purpose: "test")
            free.release()
            withExtendedLifetime((refused, held)) {}
        }
    }

    /// `lockWorkDirectory` refuses a given directory that is not the tool's before it makes anything there, and one
    /// that another process holds.
    @Test func lockingAWorkDirectoryChecksItBeforeMakingAnything() throws {
        try withRepository { root, config in
            let foreign = root.appendingPathComponent(".build/foreign")
            try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
            try Data("mine".utf8).write(to: foreign.appendingPathComponent("notes.txt"))
            var refused = config
            refused.workDirectory = foreign
            #expect(throws: RunError.self) { _ = try RunSession.lockWorkDirectory(refused, stop: RunStop()) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: foreign.path) == ["notes.txt"])
            #expect(try Data(contentsOf: foreign.appendingPathComponent("notes.txt")) == Data("mine".utf8))

            let held = try RunSession.lockWorkDirectory(config, stop: RunStop())
            defer { held.release() }
            #expect { _ = try RunSession.lockWorkDirectory(config, stop: RunStop()) } throws: { error in
                guard case RunError.stage("work-dir", let message, _) = error else { return false }
                return message.contains("in use by another")
            }
        }
    }

    /// A resume that takes over checks it cannot repeat says so before the work copy, also when a later stage stops
    /// the run (here: `--prepare` fails).
    @Test func aRunThatResumesSaysWhichChecksItCannotRepeat() throws {
        try withRepository { _, config in
            // An earlier run that started its record (and stopped at its `--prepare`), and whose record then says that
            // the checks after its last mutant were started
            var failing = config
            failing.prepareCommand = "exit 3"
            let first = RunSession(config: failing)
            #expect(throws: RunError.self) { _ = try first.run() }
            let earlier = Journal(url: first.journal.url)
            #expect(earlier.load())
            try earlier.record(checksStarted: [0])
            earlier.close()

            var resuming = failing
            resuming.resume = true
            let recording = try PreparationStageTests.Recording()
            #expect(throws: RunError.self) { _ = try RunSession(config: resuming, progress: recording.recorder).run() }
            #expect(recording.printed.lines.contains { $0.hasPrefix("warning: The earlier run ended before its check for state left by earlier runs had an outcome on worker 1. This run cannot repeat that check") })
        }
    }
}
