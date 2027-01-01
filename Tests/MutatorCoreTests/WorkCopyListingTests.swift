import Foundation
@testable import MutatorRunner
import Testing

/// How the files of the work copy are listed when git cannot list them, or the run is stopped meanwhile (#651): the
/// copy is never made from a walk of the directory then, which would take the files that git ignores. Outside a
/// repository, the walk stays.
@Suite struct WorkCopyListingTests {
    func withDirectory(_ body: (URL) throws -> Void) throws {
        let base = Scratch.unique("listing")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    func write(_ text: String, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// A repository whose index git cannot read: `git ls-files` fails, `git rev-parse` still finds the repository.
    func brokenRepository(in base: URL) throws -> URL {
        let root = base.appendingPathComponent("repo")
        try write("let a = 1\n", "A.swift", in: root)
        try write("ignored.txt\n", ".gitignore", in: root)
        try write("not copied\n", "ignored.txt", in: root)
        _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
        _ = try Subprocess.capture(["git", "-C", root.path, "add", "."], interruptedBy: nil)
        try "garbage".write(to: root.appendingPathComponent(".git/index"), atomically: true, encoding: .utf8)
        return root
    }

    @Test func aFailedGitListingInARepositoryStopsTheCopyAndLeavesTheEarlierOne() throws {
        try withDirectory { base in
            let root = try brokenRepository(in: base)
            let copy = base.appendingPathComponent("copy")
            try write("earlier\n", "A.swift", in: copy)
            do {
                _ = try WorkCopy.create(from: root, to: copy, interruptedBy: nil)
                Issue.record("the copy was made")
            } catch let failed as WorkCopy.ListingFailed {
                #expect(failed.description.contains("could not be listed with git"))
                #expect(failed.description.contains("index"))
            }
            #expect(try String(contentsOf: copy.appendingPathComponent("A.swift"), encoding: .utf8) == "earlier\n")
            #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent("ignored.txt").path))
            // --reuse compares nothing with a state it could not read, and two such states never match
            let first = ReuseState.scan(root: root, interruptedBy: nil)
            #expect(first.unlisted != nil)
            #expect(first != ReuseState.scan(root: root, interruptedBy: nil))
            #expect(Reuse.decide(store: nil, environment: "e", state: first, declarations: [:], baselineTests: nil, confirmation: .auto)
                .refusal?.hasPrefix("the files of the tree could not be read") == true)
            // Nor does --resume compare it: the run says that the files could not be listed
            #expect(RunFingerprint.repositoryState(root, interruptedBy: nil) == nil)
            #expect(throws: WorkCopy.ListingFailed.self) { _ = try RunFingerprint.snapshot(copyRoot: root, parts: [], interruptedBy: nil) }
        }
    }

    /// A `.git` file whose `gitdir:` is gone (a worktree whose clone moved): git says "not a git repository: <path>",
    /// which is not a directory outside every repository.
    @Test func aWorktreeWhoseRepositoryIsGoneIsNotWalked() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("worktree")
            try write("let a = 1\n", "A.swift", in: root)
            try write("gitdir: \(base.path)/gone/.git/worktrees/x\n", ".git", in: root)
            #expect(try !WorkCopy.confirmedOutsideRepository(root, interruptedBy: nil))
            #expect(throws: WorkCopy.ListingFailed.self) { _ = try WorkCopy.listFiles(root: root, interruptedBy: nil) }
        }
    }

    /// What git does not track inside any work directory of the tool (this run's, one above it such as init's, or
    /// another run's) is left out of the listing; what git tracks there stays, and so does a sibling without the
    /// marker file.
    @Test func untrackedFilesInAnyWorkDirectoryAreLeftOut() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("repo")
            try write("let a = 1\n", "A.swift", in: root)
            try write("x\n", ".build/xcm/init-1/DerivedData/product", in: root)
            try write("x\n", ".build/other/src/A.swift", in: root)
            try write("x\n", ".build/other/tracked.txt", in: root)
            try write("x\n", ".build/other2/kept.txt", in: root)
            _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
            _ = try Subprocess.capture(["git", "-C", root.path, "add", "-f", ".build/other/tracked.txt"], interruptedBy: nil)
            WorkDirectoryInfo.write(to: root.appendingPathComponent(".build/xcm"), root: root, interruptedBy: nil)
            WorkDirectoryInfo.write(to: root.appendingPathComponent(".build/other"), root: root, interruptedBy: nil)
            let files = try WorkCopy.listFiles(root: root, interruptedBy: nil)
            #expect(files.sorted() == [".build/other/tracked.txt", ".build/other2/kept.txt", "A.swift"])
            // The state that --resume compares: a change there changes nothing
            let before = RunFingerprint.repositoryState(root, interruptedBy: nil)
            try write("y\n", ".build/other/src/A.swift", in: root)
            #expect(RunFingerprint.repositoryState(root, interruptedBy: nil) == before)
        }
    }

    /// When git cannot list what it tracks in a work directory, the refusal says so, with git's words, and does not
    /// say that it tracks files there.
    @Test func aTrackedCheckThatGitCannotMakeIsSaidAsSuch() throws {
        try withDirectory { base in
            let root = try brokenRepository(in: base)
            let work = root.appendingPathComponent(".build/work")
            let refusal = WorkDirectoryGuard.refusal(directory: work, root: root, copyRoot: nil, home: base.appendingPathComponent("home"),
                                                     trackedInside: { WorkDirectoryGuard.gitTracks(inside: $0, in: root, interruptedBy: nil) })
            #expect(refusal?.description.contains("what git tracks inside it could not be checked") == true, "\(String(describing: refusal))")
            #expect(refusal?.description.contains("index") == true)
            #expect(refusal?.description.contains("git tracks files inside the directory") == false)
        }
    }

    /// A work directory in the ignored build directory of a submodule: git lists nothing tracked there in the
    /// superproject, without an error, so the directory is not refused.
    @Test func aWorkDirectoryInsideASubmoduleIsChecked() throws {
        try withDirectory { base in
            let inner = base.appendingPathComponent("inner")
            try write("let a = 1\n", "A.swift", in: inner)
            let outer = base.appendingPathComponent("outer")
            try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
            let identity = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
            for (directory, arguments) in [(inner, ["init", "-q"]), (inner, ["add", "."]), (inner, identity + ["commit", "-qm", "i"]), (outer, ["init", "-q"]),
                                           (outer, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", inner.path, "Vendor/Pkg"])] {
                let done = try Subprocess.capture(["git", "-C", directory.path] + arguments, interruptedBy: nil)
                #expect(done.status == 0, "\(arguments): \(done.output)")
            }
            let work = CanonicalPath.of(outer.appendingPathComponent("Vendor/Pkg/.build/xcm"))
            #expect(WorkDirectoryGuard.gitTracks(inside: work, in: outer, interruptedBy: nil) == nil)
        }
    }

    @Test func aStoppedRunDoesNotFallBackToAWalk() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("repo")
            try write("let a = 1\n", "A.swift", in: root)
            _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
            let stop = RunStop()
            _ = stop.stop(.interrupted)
            #expect(throws: RunError.self) { _ = try WorkCopy.listFiles(root: root, interruptedBy: stop) }
            #expect(throws: RunError.self) { _ = try WorkCopy.listFiles(root: base.appendingPathComponent("none"), interruptedBy: stop) }
        }
    }

    /// A stopped run is said as such by every git command of the listing, also by the check whether there is a
    /// repository at all (git's answer there would decide for a walk), and by the check of a work directory.
    @Test func aStoppedRunIsSaidByEachGitCommand() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("repo")
            try write("let a = 1\n", "A.swift", in: root)
            _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
            let stop = RunStop()
            _ = stop.stop(.interrupted)
            #expect(throws: RunError.self) { _ = try WorkCopy.confirmedOutsideRepository(base.appendingPathComponent("none"), interruptedBy: stop) }
            #expect(throws: RunError.self) { _ = try WorkCopy.git(["-C", root.path, "rev-parse", "HEAD"], interruptedBy: stop) }
            // A path outside the repository: git refuses it whether stopped or not, and the check that follows says
            // that the run was stopped
            guard case let .unknown(why) = WorkDirectoryGuard.gitTracks(inside: CanonicalPath.of(base.appendingPathComponent("elsewhere")), in: root, interruptedBy: stop) else {
                Issue.record("a stopped check was not said as unknown")
                return
            }
            #expect(why.contains("interrupted"), "\(why)")
        }
    }

    /// A directory outside the repository cannot be checked: git refuses it, and the refusal says so in git's words,
    /// trimmed.
    @Test func aWorkDirectoryOutsideTheRepositoryIsNotSaidToBeUntracked() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("repo")
            try write("let a = 1\n", "A.swift", in: root)
            _ = try Subprocess.capture(["git", "-C", root.path, "init", "-q"], interruptedBy: nil)
            _ = try Subprocess.capture(["git", "-C", root.path, "add", "."], interruptedBy: nil)
            guard case let .unknown(why) = WorkDirectoryGuard.gitTracks(inside: CanonicalPath.of(base.appendingPathComponent("elsewhere")), in: root, interruptedBy: nil) else {
                Issue.record("a directory outside the repository was taken for one without tracked files")
                return
            }
            #expect(why.hasPrefix("git ls-files ended with status 128: "), "\(why)")
            #expect(!why.hasSuffix("\n"))
            #expect(WorkDirectoryGuard.gitTracks(inside: CanonicalPath.of(root.appendingPathComponent("A.swift")), in: root, interruptedBy: nil) == .file("A.swift"))
        }
    }

    /// Only git's exit status for a missing repository together with its words means that there is none.
    @Test func onlyStatus128WithGitsWordsMeansOutsideARepository() {
        #expect(WorkCopy.saysOutsideRepository(status: 128, errors: "fatal: not a git repository (or any of the parent directories): .git\n"))
        #expect(!WorkCopy.saysOutsideRepository(status: 1, errors: "fatal: not a git repository (or any of the parent directories): .git\n"))
        #expect(!WorkCopy.saysOutsideRepository(status: 128, errors: "fatal: not a git repository: /x/.git/worktrees/y\n"))
    }

    /// The state that --resume compares leaves out the untracked files of the directories it is given, also without
    /// a marker file in them.
    @Test func theResumeStateLeavesOutTheExcludedDirectories() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("repo")
            try write("let a = 1\n", "A.swift", in: root)
            try write("x\n", "out/journal", in: root)
            try write("x\n", "out2/kept", in: root)
            // A commit: the state is read from git's HEAD, its diff and the untracked files
            for arguments in [["init", "-q"], ["add", "A.swift"], ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "a"]] {
                let done = try Subprocess.capture(["git", "-C", root.path] + arguments, interruptedBy: nil)
                #expect(done.status == 0, "\(arguments): \(done.output)")
            }
            let excluded = [root.appendingPathComponent("out")]
            let before = RunFingerprint.repositoryState(root, excluding: excluded, interruptedBy: nil)
            #expect(before != nil)
            try write("y\n", "out/journal", in: root)
            #expect(RunFingerprint.repositoryState(root, excluding: excluded, interruptedBy: nil) == before)
            try write("y\n", "out2/kept", in: root)
            #expect(RunFingerprint.repositoryState(root, excluding: excluded, interruptedBy: nil) != before)
        }
    }

    /// Asked only when a path lies in a work directory: a listing without one never lists what git tracks.
    @Test func trackedFilesAreAskedOnlyForPathsInAWorkDirectory() throws {
        try withDirectory { base in
            try write("x\n", "work/journal", in: base)
            struct Asked: Error {}
            #expect(try GitPathList.withoutUntrackedInWorkDirectories(["A.swift", "work/journal"], root: base) { throw Asked() } == ["A.swift", "work/journal"])
            WorkDirectoryInfo.write(to: base.appendingPathComponent("work"), root: base, interruptedBy: nil)
            #expect(throws: Asked.self) { _ = try GitPathList.withoutUntrackedInWorkDirectories(["A.swift", "work/journal"], root: base) { throw Asked() } }
            #expect(try GitPathList.withoutUntrackedInWorkDirectories(["A.swift", "work/journal"], root: base) { ["work/journal"] } == ["A.swift", "work/journal"])
        }
    }

    /// A build directory skips only its own files: the walk goes on after it.
    @Test func theWalkGoesOnAfterABuildDirectory() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("plain")
            let names = (0..<10).map { "d\($0)" }
            for name in names {
                try write("x\n", "\(name)/.build/x", in: root)
                try write("x\n", "\(name)/f.txt", in: root)
            }
            #expect(try WorkCopy.listFiles(root: root, interruptedBy: nil).sorted() == names.map { "\($0)/f.txt" })
        }
    }

    /// So does a work directory of the tool (its marker file): the walk goes on after it.
    @Test func theWalkGoesOnAfterAWorkDirectory() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("plain")
            let names = (0..<10).map { "d\($0)" }
            for name in names {
                try write("x\n", "\(name)/xcm/src/A.swift", in: root)
                WorkDirectoryInfo.write(to: root.appendingPathComponent("\(name)/xcm"), root: root, interruptedBy: nil)
                try write("x\n", "\(name)/f.txt", in: root)
            }
            #expect(try WorkCopy.listFiles(root: root, interruptedBy: nil).sorted() == names.map { "\($0)/f.txt" })
        }
    }

    /// Outside a repository every file is taken but those under build directories and the directories excluded, on
    /// whole path components.
    @Test func outsideARepositoryTheDirectoryIsWalked() throws {
        try withDirectory { base in
            let root = base.appendingPathComponent("plain")
            try write("let a = 1\n", "Sources/A.swift", in: root)
            try write("x\n", ".build/debug/x", in: root)
            try write("x\n", "work/journal", in: root)
            try write("x\n", "work2/kept", in: root)
            try write("x\n", "other-run/src/A.swift", in: root)
            WorkDirectoryInfo.write(to: root.appendingPathComponent("other-run"), root: root, interruptedBy: nil)
            #expect(try WorkCopy.confirmedOutsideRepository(root, interruptedBy: nil))
            let files = try WorkCopy.listFiles(root: root, excluding: [root.appendingPathComponent("work")], interruptedBy: nil)
            #expect(files.sorted() == ["Sources/A.swift", "work2/kept"])
            // A work directory outside the root changes nothing; the root itself leaves nothing to copy
            #expect(try WorkCopy.listFiles(root: root, excluding: [base.appendingPathComponent("elsewhere")], interruptedBy: nil).count == 3)
            #expect(try WorkCopy.listFiles(root: root, excluding: [root], interruptedBy: nil).isEmpty)
        }
    }

    @Test func gitPathListsKeepTheFirstOfEachPathAndWholeComponents() {
        #expect(GitPathList.parse("b\0a\0b\0a b\0\0b\0") == ["b", "a", "a b"])
        #expect(GitPathList.isInside(".build/work", ".build/work"))
        #expect(GitPathList.isInside(".build/work/src/a", ".build/work"))
        #expect(!GitPathList.isInside(".build/work2/a", ".build/work"))
        #expect(!GitPathList.isInside(".build/workspace", ".build/work"))
        // A listing stopped at its time limit is said as such, not as an exit status
        #expect(WorkCopy.failure("git ls-files", 15, true, "") == "git ls-files did not answer within 1800 s")
        #expect(WorkCopy.failure("git ls-files", 128, false, "fatal: x\n") == "git ls-files ended with status 128: fatal: x")
    }

    /// With `--copy-scope git-root` and a nested `--root`, the work directory is left out relative to the top of the
    /// repository.
    @Test func theExclusionIsRelativeToTheCopiedTree() throws {
        try withDirectory { base in
            let top = base.appendingPathComponent("repo")
            try write("let a = 1\n", "App/A.swift", in: top)
            try write("x\n", "App/.build/work/journal", in: top)
            try write("x\n", "App/.build/work-old/kept", in: top)
            _ = try Subprocess.capture(["git", "-C", top.path, "init", "-q"], interruptedBy: nil)
            let files = try WorkCopy.listFiles(root: top, excluding: [top.appendingPathComponent("App/.build/work")], interruptedBy: nil)
            #expect(files.sorted() == ["App/.build/work-old/kept", "App/A.swift"])
        }
    }
}
