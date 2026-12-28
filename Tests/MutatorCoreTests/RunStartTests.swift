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
}
