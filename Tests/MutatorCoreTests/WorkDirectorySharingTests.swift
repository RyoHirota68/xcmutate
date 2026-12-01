import Foundation
@testable import MutatorRunner
import Testing

/// The default work directory: one per repository and root (shared by the worktrees), a further slot while one is
/// in use, the move of a directory of earlier versions, and the removal of directories that were not used for long.
@Suite struct WorkDirectorySharingTests {
    /// A scratch directory (symlinks resolved, so that paths compare equal) that is removed afterwards.
    private func withScratch(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("xcmutate-workdir-sharing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try Subprocess.capture(["git", "-C", directory.path, "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                             "-c", "commit.gpgsign=false"] + arguments, timeout: 60)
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

            let fromMain = WorkDirectoryInfo.identity(forRoot: main)
            let fromWorktree = WorkDirectoryInfo.identity(forRoot: worktree)
            #expect(fromMain.repository == CanonicalPath.of(main.appendingPathComponent(".git")))
            #expect(fromMain == fromWorktree)
            #expect(WorkDirectoryInfo.defaultDirectory(forRoot: main, cacheRoot: cache) == WorkDirectoryInfo.defaultDirectory(forRoot: worktree, cacheRoot: cache))

            // A root below the top level of a worktree: shared with the same subdirectory of the other worktree only
            let subMain = WorkDirectoryInfo.identity(forRoot: main.appendingPathComponent("App"))
            let subWorktree = WorkDirectoryInfo.identity(forRoot: worktree.appendingPathComponent("App"))
            #expect(subMain.root == "App" && subMain == subWorktree && subMain.stem != fromMain.stem)

            // Another clone of the same history is another repository
            let clone = base.appendingPathComponent("clone")
            try git(["clone", "-q", main.path, clone.path], in: base)
            #expect(WorkDirectoryInfo.identity(forRoot: clone).stem != fromMain.stem)

            // Outside git: the path of the root, as in versions up to 0.15 (so such a directory keeps its name)
            let plain = base.appendingPathComponent("plain")
            try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
            let outside = WorkDirectoryInfo.identity(forRoot: plain)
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
            let identity = WorkDirectoryInfo.identity(forRoot: root)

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
            let removed = WorkDirectoryInfo.removeUnused(olderThanDays: 14, keeping: [directory("dddd.noindex")], cacheRoot: cache, now: now)
            #expect(removed.map(\.entry.url.lastPathComponent).sorted() == ["aaaa-2.noindex", "aaaa.noindex"])
            #expect(removed.allSatisfy { $0.unusedDays == 15 && $0.entry.sizeBytes > 0 && $0.entry.info?.root == "/gone" })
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
            WorkDirectoryInfo.write(to: work, root: worktree)
            #expect(WorkDirectoryInfo.read(work)?.repository == CanonicalPath.of(main.appendingPathComponent(".git")))
            try git(["worktree", "remove", worktree.path], in: main)
            // The root of the last run is gone, the repository is not: other worktrees still use the directory
            #expect(!WorkDirectoryInfo.entry(work).isOrphan)
            try FileManager.default.removeItem(at: main)
            #expect(WorkDirectoryInfo.entry(work).isOrphan)
        }
    }
}
