import Foundation
import MutatorCore

// The stages of a run between the selection and the build: the start of its record (or the checks of `--resume`) and
// the work copy.

/// What the start of a run's record took over from an earlier run that `--resume` continues.
struct JournalStart {
    /// Where the earlier run ended before its check for state left by earlier runs had an outcome (#474): this run
    /// cannot repeat those checks. Empty when nothing is continued.
    var checksNotRepeated: [String] = []
    /// What the earlier run saw before it was stopped (warnings `stateLeak`), in the order recorded; it stays in the report.
    var stateLeaks: [RunWarning] = []
}

/// The work copy that the mutants are built in, ready for the build.
struct PreparedWorkCopy {
    /// The number of files copied.
    var files: Int
    /// The workspaces and projects removed beside `Package.swift` in the copy, so that xcodebuild builds the package (`--package`).
    var removedBesidePackage: [String]
}

extension RunSession {
    /// Starts the record of the run (the journal) anew, or, with `--resume`, checks that the earlier run can be
    /// continued and takes over what it recorded about its checks. Before the work copy is made: nothing is copied
    /// for a resume that is refused.
    /// - Parameter selected: the selected mutants, which are part of the fingerprint.
    /// - Throws: `RunError.stage("resume", …)` when there is no journal to continue, when the sources, the options or
    ///   the tool changed since, or when the journal is of a form that this version does not continue.
    func startJournal(selected: [Mutant]) throws -> JournalStart {
        // One reading of the repository for the fingerprint and for what it says changed
        let snapshot: (fingerprint: String, components: [String: String])
        do {
            snapshot = try RunFingerprint.snapshot(copyRoot: layout.copyRoot, parts: fingerprintParts(selected), ignoring: config.reportPaths.union(config.historyPaths),
                                                   ignoringUntracked: config.progressAndImpactMapPaths, excluding: copyExclusions, interruptedBy: stop)
        } catch let failed as WorkCopy.ListingFailed {
            throw RunError.stage("prepare", failed.description, log: nil)
        }
        let (fingerprint, fingerprintComponents) = (snapshot.fingerprint, snapshot.components)
        if config.resume {
            // Read only: nothing in the file changes before it is known to be the journal that this run continues
            let found = journal.load()
            if case .unreadable(let reason) = journal.loadOutcome {
                throw RunError.stage("resume", "the journal \(journal.url.path) cannot be read (\(reason)); run without --resume to start anew", log: nil)
            }
            if case .damagedLine(let line, let offset) = journal.loadOutcome, !found {
                throw RunError.stage("resume", Self.damagedJournal(journal.url, line: line, offset: offset), log: nil)
            }
            guard found, let header = journal.header else {
                throw RunError.stage("resume", "no journal of an earlier run in \(journal.url.path); run without --resume", log: nil)
            }
            guard header.fingerprint == fingerprint else {
                let changed = RunFingerprint.differences(earlier: header.components, now: fingerprintComponents).map { "What changed: \($0). " } ?? ""
                throw RunError.stage("resume", "the sources, the options or the tool version changed since the run that was started at \(header.startedAt) (tool \(header.toolVersion)); its results cannot be continued. \(changed)Run without --resume, or with the same options and sources as then", log: nil)
            }
            // The fingerprint holds the form of the journal, so this is the second line of defence
            guard !journal.hasOlderObservations else {
                throw RunError.stage("resume", "the journal of the run that was started at \(header.startedAt) (tool \(header.toolVersion)) records one observation per line, a form this version does not continue: a line may be half of a mutant's result. Run without --resume to start anew", log: nil)
            }
            // A whole line that cannot be read is not skipped: a later result, or the start of the checks (#474), may
            // be behind it, and a verdict is not put together from what is around it
            if case .damagedLine(let line, let offset) = journal.loadOutcome {
                throw RunError.stage("resume", Self.damagedJournal(journal.url, line: line, offset: offset), log: nil)
            }
            // The one damage that is repaired: a last line that the earlier run did not finish writing (its mutant runs
            // again). It is cut off by the first record that this run appends, so that a refusal after the build (the
            // selection, the baseline's test count) leaves the file as it is too
            progress("resuming the run started at \(header.startedAt): \(journal.settled.count) mutants already observed, \(journal.compileErrors.count) known compile errors")
            // What the journal recorded about the checks of the earlier runs, before this run adds its own
            let earlierChecks = journal.stoppedChecks
            return JournalStart(checksNotRepeated: Self.checksNotRepeated(earlierChecks), stateLeaks: earlierChecks.flatMap { $0.stateLeaks ?? [] })
        }
        // A run that was stopped before its end left results that --resume would use; starting anew discards them.
        // Only read: the file is replaced below, not repaired first
        let earlier = Journal(url: journal.url)
        if earlier.load(), let header = earlier.header, !earlier.finished, earlier.recordedCount > 0 {
            if header.fingerprint == fingerprint {
                progress("note: the run started at \(header.startedAt) with the same sources and options did not finish; its \(earlier.recordedCount) results are discarded now. --resume would have continued from them")
            } else if let root = header.components?["root"], root != fingerprintComponents["root"] {
                // Without --work-dir this happens only when every default directory of the repository is taken
                // (`WorkDirectoryInfo.choose` skips those that hold such a run); with --work-dir, when two roots share one
                progress("note: this work directory held a run with another --root that started at \(header.startedAt) and did not finish; its \(earlier.recordedCount) results are discarded now, and --resume cannot continue it any more")
            }
        }
        // Only now, when the run is past its checks and starts its own record: a run that stops earlier leaves them
        for note in WorkDirectoryInfo.giveUp(config.giveUpUnfinished, root: config.root, now: config.workDirectory) { progress("note: " + note) }
        try journal.start(fingerprint: fingerprint, components: fingerprintComponents)
        return JournalStart()
    }

    /// The refusal of a journal with a whole line that cannot be read: the file is left as it is for inspection.
    static func damagedJournal(_ url: URL, line: Int, offset: Int) -> String {
        "line \(line) of the journal \(url.path) (at byte \(offset)) ends with a line break but cannot be read: it is not a last line that a stopped run did not finish writing, and the lines after it are not read. The journal was not continued and is left as it is. Run without --resume to start anew (that replaces the journal; copy it first to keep it)"
    }

    /// Makes the work copy of the files that git knows (the user's tree is not changed), clones `--package-cache` into
    /// DerivedData, runs `--prepare` in the copy, and with `--package` removes the workspaces and projects beside
    /// `Package.swift` in the copy. A phase of the heartbeat (`work copy`).
    /// - Throws: `RunError.stage("prepare", …)` with the log when the cache cannot be cloned or the command fails;
    ///   `RunError.interrupted` when the run was stopped during the command.
    func prepareWorkCopy() throws -> PreparedWorkCopy {
        beginPhase("work copy")
        let fm = FileManager.default
        // The untracked files that the run writes are not copied: --resume and --reuse do not compare them
        let outputs = RunSession.untrackedFiles(among: config.outputFiles, root: layout.copyRoot, interruptedBy: stop)
        let copied: Int
        do {
            copied = try WorkCopy.create(from: layout.copyRoot, to: layout.sourceDirectory, excluding: copyExclusions, leavingOut: outputs, interruptedBy: stop)
        } catch let failed as WorkCopy.ListingFailed {
            throw RunError.stage("prepare", failed.description, log: nil)
        }
        // Clone the SPM package cache into DerivedData's default location (SourcePackages).
        // Some projects have build scripts that reference `$BUILD_DIR/../../SourcePackages`, so this is
        // more reliable than pointing elsewhere with -clonedSourcePackagesDirPath.
        if let cache = config.packageCache {
            let target = derivedData.appendingPathComponent("SourcePackages")
            if !fm.fileExists(atPath: target.path) {
                try fm.createDirectory(at: derivedData, withIntermediateDirectories: true)
                let log = logsDirectory.appendingPathComponent("package-cache.log")
                let outcome = try Subprocess.run(["/bin/cp", "-cR", cache.path, target.path], logPath: log.path, interruptedBy: stop)
                guard outcome.status == 0 else {
                    throw RunError.stage("prepare", "failed to clone the package cache \(cache.path)", log: log.path)
                }
                progress("package cache cloned into \(target.path)")
            }
        }
        if let command = config.prepareCommand {
            let log = logsDirectory.appendingPathComponent("prepare.log")
            // Pass the original root in an environment variable so that ignored files (generated artifacts, secret settings) can be copied from their original location
            let outcome = try Subprocess.run(["/bin/sh", "-c", command], cwd: sourceDirectory.path,
                                             environment: [RunSession.originalRootEnvironmentVariable: config.root.path], logPath: log.path, interruptedBy: stop)
            try throwIfStopped()
            guard outcome.status == 0 else {
                throw RunError.stage("prepare", "prepare command failed with status \(outcome.status)", log: log.path)
            }
        }
        // --package: xcodebuild builds a workspace or project that it finds in the package directory instead of the
        // package (it has no option that names a package), so those are removed from the copy, after the command
        var removedBesidePackage: [String] = []
        if config.xcode.runner == .xcodebuild, config.xcode.container.isEmpty, let directory = config.xcode.workingDirectory {
            removedBesidePackage = try PackageContainers.remove(in: URL(fileURLWithPath: directory), insideCopy: layout.sourceDirectory)
            if !removedBesidePackage.isEmpty {
                progress("work copy: removed \(removedBesidePackage.joined(separator: ", ")) beside Package.swift in the copy, so that xcodebuild builds the package (--package)")
            }
        }
        progress("work copy: \(copied) files at \(layout.sourceDirectory.path)")
        return PreparedWorkCopy(files: copied, removedBesidePackage: removedBesidePackage)
    }
}
