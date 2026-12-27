import Foundation
@testable import MutatorRunner
import Testing

/// The default work directory: one per repository and root (shared by the worktrees), a further slot while one is
/// in use, the move of a directory of earlier versions, and the removal of directories that were not used for long.
@Suite struct WorkDirectorySharingTests {
    /// A scratch directory (symlinks resolved, so that paths compare equal) that is removed afterwards. Its
    /// `temporary` stands for the temporary directory where removals look for the lock files of `xcodebuild`.
    private func withScratch(_ body: (URL) throws -> Void) throws {
        let base = Scratch.unique("xcmutate-workdir-sharing")
        let temporary = base.appendingPathComponent("temporary")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try PackageLockFiles.$directoryForTests.withValue(temporary) { try body(base) }
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try Subprocess.capture(["git", "-C", directory.path, "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                             "-c", "commit.gpgsign=false"] + arguments, timeout: 60, interruptedBy: nil)
        #expect(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    /// A repository with one commit and a subdirectory `App`.
    private func makeRepository(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent("App"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url.appendingPathComponent("App/a.swift"))
        try git(["init", "-q", "-b", "main"], in: url)
        try git(["add", "."], in: url)
        try git(["commit", "-q", "-m", "first"], in: url)
    }

    private func marker(_ directory: URL, root: String, lastUsed: Date, tool: String = ToolInfo.name) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("DerivedData"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: directory.appendingPathComponent("DerivedData/file"))
        let info = WorkDirectoryInfo.Info(tool: tool, toolVersion: "0.0.1", root: root,
                                          lastUsedAt: ISO8601DateFormatter().string(from: lastUsed), repository: nil)
        try JSONEncoder().encode(info).write(to: directory.appendingPathComponent(WorkDirectoryInfo.fileName))
    }

    @Test func worktreesOfOneRepositoryShareTheDirectoryAndOtherRootsDoNot() throws {
        try withScratch { base in
            let main = base.appendingPathComponent("repo")
            try makeRepository(main)
            let worktree = base.appendingPathComponent("repo-worktrees/feature")
            try git(["worktree", "add", "-q", "-b", "feature", worktree.path], in: main)
            let cache = base.appendingPathComponent("cache")

            let fromMain = WorkDirectoryInfo.identity(forRoot: main, interruptedBy: nil)
            let fromWorktree = WorkDirectoryInfo.identity(forRoot: worktree, interruptedBy: nil)
            #expect(fromMain.repository == CanonicalPath.of(main.appendingPathComponent(".git")))
            #expect(fromMain == fromWorktree)
            #expect(WorkDirectoryInfo.defaultDirectory(forRoot: main, cacheRoot: cache) == WorkDirectoryInfo.defaultDirectory(forRoot: worktree, cacheRoot: cache))

            // A root below the top level of a worktree: shared with the same subdirectory of the other worktree only
            let subMain = WorkDirectoryInfo.identity(forRoot: main.appendingPathComponent("App"), interruptedBy: nil)
            let subWorktree = WorkDirectoryInfo.identity(forRoot: worktree.appendingPathComponent("App"), interruptedBy: nil)
            #expect(subMain.root == "App" && subMain == subWorktree && subMain.stem != fromMain.stem)

            // Another clone of the same history is another repository
            let clone = base.appendingPathComponent("clone")
            try git(["clone", "-q", main.path, clone.path], in: base)
            #expect(WorkDirectoryInfo.identity(forRoot: clone, interruptedBy: nil).stem != fromMain.stem)

            // Outside git: the path of the root, as in versions up to 0.15 (so such a directory keeps its name)
            let plain = base.appendingPathComponent("plain")
            try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
            let outside = WorkDirectoryInfo.identity(forRoot: plain, interruptedBy: nil)
            #expect(outside.repository == nil)
            #expect(WorkDirectoryInfo.defaultDirectory(forRoot: plain, cacheRoot: cache) == WorkDirectoryInfo.legacyDirectory(forRoot: plain, cacheRoot: cache))
        }
    }

    @Test func identityResolvesARelativeCommonDirectory() {
        let root = URL(fileURLWithPath: "/nonexistent/repo/Sub")
        let identity = WorkDirectoryInfo.identity(root: root, commonDirectory: "../.git", topLevel: "/nonexistent/repo")
        #expect(identity.repository == "/nonexistent/repo/.git")
        #expect(identity.root == "Sub")
        let absolute = WorkDirectoryInfo.identity(root: URL(fileURLWithPath: "/nonexistent/wt"), commonDirectory: "/nonexistent/repo/.git", topLevel: "/nonexistent/wt")
        #expect(absolute.repository == "/nonexistent/repo/.git" && absolute.root == "")
        #expect(absolute.stem == WorkDirectoryInfo.identity(root: URL(fileURLWithPath: "/nonexistent/repo"), commonDirectory: ".git", topLevel: "/nonexistent/repo").stem)
        // A root that is not below the top level git names: the path, as outside git
        let odd = WorkDirectoryInfo.identity(root: URL(fileURLWithPath: "/nonexistent/x"), commonDirectory: ".git", topLevel: "/nonexistent/y")
        #expect(odd.repository == nil && odd.root == "/nonexistent/x")
    }

    @Test func defaultNames() {
        #expect(WorkDirectoryInfo.parseDefaultName("1346b9461b94c169.noindex")! == ("1346b9461b94c169", 1))
        #expect(WorkDirectoryInfo.parseDefaultName("1346b9461b94c169-3.noindex")! == ("1346b9461b94c169", 3))
        for name in ["verify-muter.noindex", "1346b9461b94c169", "1346b9461b94c169-1.noindex", "1346b9461b94c169-03.noindex",
                     "ABC.noindex", "impact-App-1346b9461b94c169.json", "1346b9461b94c1690.noindex", "-2.noindex"] {
            #expect(!WorkDirectoryInfo.isDefaultName(name), "\(name)")
        }
    }

    @Test func aRunTakesTheFirstDirectoryThatNoOtherRunHolds() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let root = base.appendingPathComponent("project")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let identity = WorkDirectoryInfo.identity(forRoot: root, interruptedBy: nil)

            let first = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache)
            #expect(first.directory.lastPathComponent == identity.stem + ".noindex")
            #expect(first.notes.isEmpty)
            let second = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache)
            #expect(second.directory.lastPathComponent == identity.stem + "-2.noindex")
            #expect(second.notes.first?.contains("in use by another") == true)
            // Once the first is free again, the next run takes it
            first.lock.release()
            let third = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache)
            #expect(third.directory.path == first.directory.path, "\(third.directory.path) \(first.directory.path)")

            var held = [second.lock, third.lock]
            for _ in 3...WorkDirectoryInfo.maximumSlots { held.append(try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache).lock) }
            #expect(throws: WorkDirectoryInfo.AllInUse.self) { _ = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache) }
            held.forEach { $0.release() }
        }
    }

    @Test func theDirectoryOfAnEarlierVersionIsMovedOnceAndOnlyWhenFree() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let main = base.appendingPathComponent("repo")
            try makeRepository(main)
            let legacy = WorkDirectoryInfo.legacyDirectory(forRoot: main, cacheRoot: cache)
            let shared = WorkDirectoryInfo.defaultDirectory(forRoot: main, cacheRoot: cache)
            #expect(legacy != shared)
            try marker(legacy, root: main.path, lastUsed: Date())

            // Held by a run of an earlier version: not moved, the run gets a new directory
            let old = try WorkDirectoryLock.acquire(legacy, purpose: "run")
            let busy = try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache)
            #expect(busy.directory == shared && FileManager.default.fileExists(atPath: legacy.path))
            busy.lock.release()
            old.release()
            try FileManager.default.removeItem(at: shared)

            let moved = try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache)
            #expect(moved.directory == shared)
            #expect(moved.notes.first?.contains("moved the work directory") == true)
            #expect(!FileManager.default.fileExists(atPath: legacy.path))
            #expect(FileManager.default.fileExists(atPath: shared.appendingPathComponent("DerivedData/file").path))
            // The lock taken before the move holds the moved directory
            #expect(WorkDirectoryLock.isHeld(shared))
            moved.lock.release()
            #expect(WorkDirectoryInfo.existingDefaultDirectories(forRoot: main, cacheRoot: cache).map(\.path) == [shared.path])
        }
    }

    @Test func onlyUnusedDefaultDirectoriesOfTheToolAreRemoved() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let now = Date()
            let old = now.addingTimeInterval(-15 * 86_400)
            func directory(_ name: String) -> URL { cache.appendingPathComponent(name) }

            try marker(directory("aaaa.noindex"), root: "/gone", lastUsed: old)             // removed
            try marker(directory("aaaa-2.noindex"), root: "/gone", lastUsed: old)           // removed
            try marker(directory("bbbb.noindex"), root: "/recent", lastUsed: now.addingTimeInterval(-13 * 86_400))
            try marker(directory("cccc.noindex"), root: "/held", lastUsed: old)
            try marker(directory("dddd.noindex"), root: "/this-run", lastUsed: old)
            try marker(directory("verify.noindex"), root: "/named", lastUsed: old)          // not a default name
            try marker(directory("eeee.noindex"), root: "/other", lastUsed: old, tool: "other-tool")
            try FileManager.default.createDirectory(at: directory("ffff.noindex"), withIntermediateDirectories: true)  // no marker
            try marker(base.appendingPathComponent("elsewhere"), root: "/linked", lastUsed: old)
            try FileManager.default.createSymbolicLink(at: directory("9999.noindex"), withDestinationURL: base.appendingPathComponent("elsewhere"))
            try Data("{}".utf8).write(to: directory("impact-App-aaaa.json"))

            let held = try WorkDirectoryLock.acquire(directory("cccc.noindex"), purpose: "run")
            defer { held.release() }
            #expect(WorkDirectoryInfo.removeUnused(olderThanDays: 0, keeping: [], cacheRoot: cache, now: now).isEmpty)
            // The size is measured before the directory is removed, by what the test gives instead of `du` (whose
            // 5 seconds a loaded Mac may exceed, #560); a directory whose size is not known is removed all the same
            var measured: [String] = []
            let removed = WorkDirectoryInfo.removeUnused(olderThanDays: 14, keeping: [directory("dddd.noindex")], cacheRoot: cache,
                                                         now: now) { url in
                #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("DerivedData/file").path))
                measured.append(url.lastPathComponent)
                return url.lastPathComponent == "aaaa.noindex" ? 4096 : nil
            }
            #expect(measured.sorted() == ["aaaa-2.noindex", "aaaa.noindex"])
            #expect(removed.map(\.entry.url.lastPathComponent).sorted() == ["aaaa-2.noindex", "aaaa.noindex"])
            #expect(removed.allSatisfy { $0.unusedDays == 15 && $0.entry.info?.root == "/gone" })
            #expect(Dictionary(uniqueKeysWithValues: removed.map { ($0.entry.url.lastPathComponent, $0.entry.sizeBytes) })
                    == ["aaaa.noindex": 4096, "aaaa-2.noindex": nil])
            let left = Set(try FileManager.default.contentsOfDirectory(atPath: cache.path))
            #expect(left == ["bbbb.noindex", "cccc.noindex", "dddd.noindex", "verify.noindex", "eeee.noindex", "ffff.noindex", "9999.noindex", "impact-App-aaaa.json"])
            #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("elsewhere/DerivedData/file").path))
        }
    }

    @Test func aDirectoryIsAnOrphanWhenItsRepositoryIsGoneNotWhenOneWorktreeIs() throws {
        try withScratch { base in
            let main = base.appendingPathComponent("repo")
            try makeRepository(main)
            let worktree = base.appendingPathComponent("wt")
            try git(["worktree", "add", "-q", "-b", "feature", worktree.path], in: main)
            let work = base.appendingPathComponent("work")
            WorkDirectoryInfo.write(to: work, root: worktree, interruptedBy: nil)
            #expect(WorkDirectoryInfo.read(work)?.repository == CanonicalPath.of(main.appendingPathComponent(".git")))
            try git(["worktree", "remove", worktree.path], in: main)
            // The root of the last run is gone, the repository is not: other worktrees still use the directory
            #expect(!WorkDirectoryInfo.entry(work).isOrphan)
            try FileManager.default.removeItem(at: main)
            #expect(WorkDirectoryInfo.entry(work).isOrphan)
        }
    }

    /// A journal in `directory` of a run with `root`, with `observed` observations, finished or not.
    private func journal(_ directory: URL, root: URL, startedAt: String = "2026-01-01T00:00:00Z", observed: Int, finished: Bool = false) throws {
        let journal = Journal(url: directory.appendingPathComponent("journal/observations.jsonl"))
        try journal.start(fingerprint: "f-\(root.path)", components: ["root": RunFingerprint.rootComponent(root), "tool": ToolInfo.version])
        for id in 0..<observed {
            try journal.record(ConfigJournalAndReportTests.settled(MutantObservation(key: "k\(id)", id: id, attempt: 1, exitStatus: 0, timedOut: false, summary: nil,
                                                                                     activated: true, runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 60)))
        }
        if finished { try journal.recordFinished() }
        journal.close()
        // startedAt is written by start(); rewrite it so that the order of two journals is known
        let url = journal.url
        let text = try String(contentsOf: url, encoding: .utf8)
        let stamped = text.replacingOccurrences(of: #""startedAt":"[^"]*""#, with: "\"startedAt\":\"\(startedAt)\"", options: .regularExpression)
        try stamped.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Worktree A's run is cut short in the first directory. A normal run in worktree B keeps it and takes the
    /// second; `--resume` in A finds the first again, and stops with a clear message while a process holds it.
    @Test func anUnfinishedRunOfAnotherWorktreeIsKeptForItsResume() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let main = base.appendingPathComponent("repo")
            try makeRepository(main)
            let worktree = base.appendingPathComponent("wt")
            try git(["worktree", "add", "-q", "-b", "feature", worktree.path], in: main)
            let first = WorkDirectoryInfo.defaultDirectory(forRoot: main, cacheRoot: cache)
            let stem = first.deletingPathExtension().lastPathComponent

            // A was interrupted in the first directory
            let a = try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache)
            #expect(a.directory.path == first.path)
            try journal(first, root: main, observed: 3)
            a.lock.release()

            // B: a normal run takes the second directory and says why
            let b = try WorkDirectoryInfo.choose(forRoot: worktree, cacheRoot: cache)
            #expect(b.directory.lastPathComponent == stem + "-2.noindex")
            #expect(b.notes.contains { $0.contains("did not finish; it is kept for --resume there") })
            try journal(b.directory, root: worktree, observed: 2)
            b.lock.release()

            // A --resume: the first directory, with A's journal
            let resumed = try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache, resume: true)
            #expect(resumed.directory.path == first.path)
            resumed.lock.release()
            // B --resume: the second
            let resumedB = try WorkDirectoryInfo.choose(forRoot: worktree, cacheRoot: cache, resume: true)
            #expect(resumedB.directory.path == b.directory.path)
            #expect(resumedB.notes.contains { $0.contains("continuing the run in") })

            // A --resume while a process holds the first directory: stops and says so
            let held = try WorkDirectoryLock.acquire(first, purpose: "run")
            #expect { try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache, resume: true) } throws: { error in
                (error as? WorkDirectoryInfo.ResumeTargetInUse)?.directory == first.path
                    && "\(error)".contains("is in \(first.path), which another \(ToolInfo.name) process is using (pid ")
            }
            // Resumedb is still possible while A's directory is held; then B's normal run, with both directories unfinished, takes the third
            resumedB.lock.release()
            held.release()

            // A normal run of A replaces A's own unfinished run (as before): the first directory
            let again = try WorkDirectoryInfo.choose(forRoot: main, cacheRoot: cache)
            #expect(again.directory.path == first.path && again.notes.isEmpty)
            again.lock.release()

            // A third worktree: both directories hold unfinished runs of other roots, so it takes the third
            let third = base.appendingPathComponent("wt3")
            try git(["worktree", "add", "-q", "-b", "third", third.path], in: main)
            let c = try WorkDirectoryInfo.choose(forRoot: third, cacheRoot: cache)
            #expect(c.directory.lastPathComponent == stem + "-3.noindex")
            #expect(c.notes.filter { $0.contains("kept for --resume there") }.count == 2)
            c.lock.release()

            // A root without a journal anywhere: --resume names the directories it looked in
            #expect { try WorkDirectoryInfo.choose(forRoot: third, cacheRoot: cache, resume: true) } throws: { error in
                guard let nothing = error as? WorkDirectoryInfo.NothingToResume else { return false }
                return Set(nothing.lookedIn) == Set([first.path, b.directory.path, c.directory.path])
                    && "\(error)".contains("no journal of an earlier run with this --root")
            }
        }
    }

    @Test func aFinishedRunOrOneWithoutResultsDoesNotKeepItsDirectory() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let other = base.appendingPathComponent("other")
            let mine = base.appendingPathComponent("mine")
            for url in [other, mine] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            // Same stem for both roots: the directories are named after `mine`, the journals belong to `other`
            let first = WorkDirectoryInfo.defaultDirectory(forRoot: mine, cacheRoot: cache)
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try journal(first, root: other, observed: 4, finished: true)
            let finished = try WorkDirectoryInfo.choose(forRoot: mine, cacheRoot: cache)
            #expect(finished.directory.path == first.path)
            finished.lock.release()
            try journal(first, root: other, observed: 0)
            let empty = try WorkDirectoryInfo.choose(forRoot: mine, cacheRoot: cache)
            #expect(empty.directory.path == first.path)
            empty.lock.release()
        }
    }

    /// When every directory is in use or holds an unfinished run of another root, the oldest of those runs gives way.
    @Test func whenEveryDirectoryIsTakenTheOldestUnfinishedRunGivesWay() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let mine = base.appendingPathComponent("mine")
            let other = base.appendingPathComponent("other")
            for url in [mine, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            let stem = WorkDirectoryInfo.identity(forRoot: mine, interruptedBy: nil).stem
            var held: [WorkDirectoryLock] = []
            for slot in 1...WorkDirectoryInfo.maximumSlots {
                let url = WorkDirectoryInfo.directory(stem: stem, slot: slot, cacheRoot: cache)
                if slot == 3 || slot == 5 {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    try journal(url, root: other, startedAt: slot == 5 ? "2026-01-01T00:00:00Z" : "2026-02-01T00:00:00Z", observed: 1)
                } else {
                    held.append(try WorkDirectoryLock.acquire(url, purpose: "run"))
                }
            }
            let choice = try WorkDirectoryInfo.choose(forRoot: mine, cacheRoot: cache)
            #expect(choice.directory.lastPathComponent == stem + "-5.noindex")
            #expect(choice.notes.contains { $0.contains("cannot be continued afterwards") })
            choice.lock.release()
            held.forEach { $0.release() }
        }
    }

    /// Reading another run's journal to see whose it is must not cut off its last line (that run may be writing it).
    @Test func lookingAtAJournalDoesNotRepairIt() throws {
        try withScratch { base in
            let url = base.appendingPathComponent("journal/observations.jsonl")
            try journal(base, root: base, observed: 1)
            let half = "{\"observation\":{\"key\":"
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(half.utf8))
            try handle.close()
            let before = try Data(contentsOf: url)
            #expect(WorkDirectoryInfo.journalState(base)?.observed == 1)
            #expect(try Data(contentsOf: url) == before)
        }
    }

    /// A removal renames the directory aside under its lock before deleting it: a run that starts meanwhile makes a
    /// new directory at the old path and locks a new file, which the removal does not touch.
    @Test func aRemovalMovesTheDirectoryAsideBeforeDeletingIt() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let directory = cache.appendingPathComponent("abcd.noindex")
            try marker(directory, root: "/gone", lastUsed: Date())
            let removal = try WorkDirectoryLock.acquire(directory, purpose: "clean", createDirectory: false)
            let trash = try WorkDirectoryInfo.moveAside(directory)
            #expect(trash.lastPathComponent.hasPrefix(".xcmutate-trash-") && trash.deletingLastPathComponent().path == cache.path)
            // A run that starts now: the old path is free, and its lock is not the removal's
            let run = try WorkDirectoryLock.acquire(directory, purpose: "run")
            try Data("new".utf8).write(to: directory.appendingPathComponent("new-file"))
            try FileManager.default.removeItem(at: trash)
            removal.release()
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("new-file").path))
            #expect(WorkDirectoryLock.isHeld(directory))
            run.release()

            // remove(_:holding:) leaves neither the directory nor its trash, nor the lock files of its DerivedData;
            // those of another directory stay
            let other = cache.appendingPathComponent("ef01.noindex")
            try marker(other, root: "/gone", lastUsed: Date())
            let temporary = base.appendingPathComponent("temporary")
            func lockFile(_ directory: URL) -> URL {
                temporary.appendingPathComponent((CanonicalPath.of(directory) + "/DerivedData/SourcePackages").replacingOccurrences(of: "/", with: "_") + "_Package.resolved.lock")
            }
            for directory in [other, directory] { try Data().write(to: lockFile(directory)) }
            let lock = try WorkDirectoryLock.acquire(other, purpose: "clean", createDirectory: false)
            try WorkDirectoryInfo.remove(other, holding: lock)
            lock.release()
            let left = try FileManager.default.contentsOfDirectory(atPath: cache.path)
            #expect(left == ["abcd.noindex"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path) == [lockFile(directory).lastPathComponent])

            // A trash directory that a stopped removal left is deleted by the next run, also with removal turned off
            try FileManager.default.createDirectory(at: cache.appendingPathComponent(".xcmutate-trash-left"), withIntermediateDirectories: true)
            _ = WorkDirectoryInfo.removeUnused(olderThanDays: 0, keeping: [], cacheRoot: cache)
            #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path) == ["abcd.noindex"])
        }
    }

    /// The lock file is replaced between `open` and the check (a removal moved the directory away and a run made it
    /// again): the lock is taken again, on the file that is at the path now.
    @Test func theLockIsTakenAgainWhenItsFileWasReplaced() throws {
        try withScratch { base in
            let directory = base.appendingPathComponent("work")
            let lockFile = directory.appendingPathComponent(WorkDirectoryLock.fileName)
            var replaced = 0
            let lock = try WorkDirectoryLock.acquire(directory, purpose: "run", createDirectory: true) {
                replaced += 1
                try? FileManager.default.removeItem(at: lockFile)
                FileManager.default.createFile(atPath: lockFile.path, contents: nil)
            }
            #expect(replaced == 1)
            // The lock holds the file at the path: another attempt finds it taken
            #expect(WorkDirectoryLock.isHeld(directory))
            lock.release()
            #expect(!WorkDirectoryLock.isHeld(directory))
        }
    }

    @Test func aDirectoryThatIsGoneIsNotMadeAgainToBeLocked() throws {
        try withScratch { base in
            let missing = base.appendingPathComponent("moved-away")
            #expect(throws: WorkDirectoryLock.Busy.self) { _ = try WorkDirectoryLock.acquire(missing, purpose: "run", createDirectory: false) }
            #expect(!FileManager.default.fileExists(atPath: missing.path))
        }
    }

    /// `--resume` continues the latest run of its root; when that one finished, there is nothing to continue, even if
    /// an older unfinished run of the root is in another directory. A run without --resume gives up such runs.
    @Test func resumeTakesTheLatestRunOfItsRootAndANormalRunGivesUpOlderOnes() throws {
        try withScratch { base in
            let cache = base.appendingPathComponent("cache")
            let root = base.appendingPathComponent("root")
            let other = base.appendingPathComponent("other")
            for url in [root, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            let stem = WorkDirectoryInfo.identity(forRoot: root, interruptedBy: nil).stem
            let first = WorkDirectoryInfo.directory(stem: stem, slot: 1, cacheRoot: cache)
            let second = WorkDirectoryInfo.directory(stem: stem, slot: 2, cacheRoot: cache)
            for url in [first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

            try journal(first, root: root, startedAt: "2026-01-01T00:00:00Z", observed: 2)
            try journal(second, root: root, startedAt: "2026-02-01T00:00:00Z", observed: 5, finished: true)
            #expect { try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache, resume: true) } throws: { error in
                guard let nothing = error as? WorkDirectoryInfo.NothingToResume else { return false }
                return nothing.finished?.directory == second.path && "\(error)".contains("finished; there is nothing to continue")
            }
            try journal(second, root: root, startedAt: "2026-02-01T00:00:00Z", observed: 5)
            let resumed = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache, resume: true)
            #expect(resumed.directory.path == second.path)
            resumed.lock.release()

            // A normal run of the root takes the first directory (its own older unfinished run there is replaced, as
            // before) and gives up its unfinished run in the second
            try journal(second, root: root, startedAt: "2026-02-01T00:00:00Z", observed: 5)
            let normal = try WorkDirectoryInfo.choose(forRoot: root, cacheRoot: cache)
            #expect(normal.directory.path == first.path)
            // Choosing gives up nothing: a run that stops before it starts its journal leaves the other run as it was
            #expect(normal.ownUnfinishedElsewhere.map { "\($0.directory.path) \($0.startedAt)" } == ["\(second.path) 2026-02-01T00:00:00Z"])
            #expect(WorkDirectoryInfo.journalState(second)?.observed == 5)
            // While a process holds that directory, or after another run replaced the journal there, nothing is given up
            let held = try WorkDirectoryLock.acquire(second, purpose: "run")
            #expect(WorkDirectoryInfo.giveUp(normal.ownUnfinishedElsewhere, root: root, now: first).isEmpty)
            held.release()
            try journal(second, root: root, startedAt: "2026-02-02T00:00:00Z", observed: 5)
            #expect(WorkDirectoryInfo.giveUp(normal.ownUnfinishedElsewhere, root: root, now: first).isEmpty)
            #expect(WorkDirectoryInfo.journalState(second)?.observed == 5)
            // At the start of the journal, the run that was seen is given up
            try journal(second, root: root, startedAt: "2026-02-01T00:00:00Z", observed: 5)
            let notes = WorkDirectoryInfo.giveUp(normal.ownUnfinishedElsewhere, root: root, now: first)
            #expect(notes.count == 1 && notes[0].contains("is given up: this run") && notes[0].contains(second.path))
            #expect(WorkDirectoryInfo.journalState(second) == nil)
            normal.lock.release()

            // The second directory no longer holds a run that keeps it from another root
            try journal(first, root: root, startedAt: "2026-03-01T00:00:00Z", observed: 1)
            let fromOther = try WorkDirectoryInfo.choose(forRoot: other, cacheRoot: cache, identity: WorkDirectoryInfo.identity(forRoot: root, interruptedBy: nil))
            #expect(fromOther.directory.path == second.path)
            fromOther.lock.release()
        }
    }

    @Test func cleanNamesAnUnfinishedRunAndSizesCanBeUnknown() throws {
        try withScratch { base in
            let root = base.appendingPathComponent("root")
            let work = base.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            WorkDirectoryInfo.write(to: work, root: root, interruptedBy: nil)
            #expect(WorkDirectoryInfo.unfinishedRunDescription(work) == nil)
            try journal(work, root: root, startedAt: "2026-01-01T00:00:00Z", observed: 3)
            #expect(WorkDirectoryInfo.unfinishedRunDescription(work) == "an unfinished run of --root \(root.path) (started at 2026-01-01T00:00:00Z, 3 results)")
            try journal(work, root: root, observed: 3, finished: true)
            #expect(WorkDirectoryInfo.unfinishedRunDescription(work) == nil)
            #expect(WorkDirectoryInfo.formatSize(nil) == "size unknown")
            #expect((WorkDirectoryInfo.size(of: work, timeout: 60, interruptedBy: nil) ?? 0) > 0)
        }
    }

    /// Two processes delete the same trash directory: the one that finds parts gone does not fail.
    @Test func deletingTrashThatAnotherProcessDeletesIsNotAnError() throws {
        try withScratch { base in
            let gone = base.appendingPathComponent(".xcmutate-trash-gone")
            try WorkDirectoryInfo.deleteTrash(gone)
            let trash = base.appendingPathComponent(".xcmutate-trash-busy")
            try marker(trash, root: "/gone", lastUsed: Date())
            // A sweep leaves a trash directory whose lock a process holds (it is deleting it)
            let deleting = try WorkDirectoryLock.acquire(trash, purpose: "clean", createDirectory: false)
            WorkDirectoryInfo.sweepTrash(in: base)
            #expect(FileManager.default.fileExists(atPath: trash.path))
            deleting.release()
            WorkDirectoryInfo.sweepTrash(in: base)
            #expect(!FileManager.default.fileExists(atPath: trash.path))
        }
    }
}
