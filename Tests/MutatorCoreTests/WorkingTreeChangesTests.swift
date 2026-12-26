import Foundation
@testable import MutatorRunner
import Testing

/// `RunSession.commit(of:ignoring:, interruptedBy: nil)`: which changes of the working tree make a run's commit "with uncommitted changes".
/// The config files and the files the run writes do not; every other change does.
@Suite struct WorkingTreeChangesTests {
    /// A scratch directory, removed afterwards. Not resolved: the paths given to `ignoring` then go through the
    /// temporary directory's symbolic link, as a path given on the command line can.
    private func withScratch(_ body: (URL) throws -> Void) throws {
        let base = Scratch.unique("xcmutate-tree-changes")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try Subprocess.capture(["git", "-C", directory.path, "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                             "-c", "commit.gpgsign=false"] + arguments, timeout: 60, interruptedBy: nil)
        #expect(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    private func write(_ text: String, _ relative: String, in root: URL) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A repository with one commit: a source, a test, a README and a workflow.
    private func makeRepository(_ url: URL) throws {
        for file in ["App/Sources/A.swift", "App/Tests/ATests.swift", "README.md", ".github/workflows/ci.yml", "Notes.swift"] {
            try write("// \(file)\n", file, in: url)
        }
        try git(["init", "-q", "-b", "main"], in: url)
        try git(["add", "."], in: url)
        try git(["commit", "-q", "-m", "first"], in: url)
    }

    @Test func theConfigFileAndTheToolsOwnFilesDoNotCount() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            let root = repo.appendingPathComponent("App")
            // What init writes, a work directory under .build that git does not ignore, a report and a history file
            try write("run: {}\n", "App/xcmutate.yml", in: repo)
            try write("x", "App/.build/xcmutate-work/src/A.swift", in: repo)
            try write("{}", "App/reports/mutation.json", in: repo)
            try write("{}\n", "history.jsonl", in: repo)
            let own = [root.appendingPathComponent(".build/xcmutate-work").path,
                       root.appendingPathComponent("reports/mutation.json").path, repo.appendingPathComponent("history.jsonl").path,
                       base.appendingPathComponent("outside/impact.json").path]
            let configs = [root.appendingPathComponent("xcmutate.yml").path]

            let clean = try #require(RunSession.commit(of: root, ignoring: own, configFiles: configs, interruptedBy: nil))
            #expect(!clean.commit.dirty)
            #expect(clean.changes.isEmpty)
            // A checkout of the commit does not have the config file: the report says so apart
            #expect(clean.commit.configChanged == true)
            #expect(try clean.commit.sha == git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines))

            // Without them, the same tree has uncommitted changes
            let all = try #require(RunSession.commit(of: root, interruptedBy: nil))
            #expect(all.commit.dirty)
            #expect(all.changes.contains("App/xcmutate.yml"))

            // A committed config file that was changed does not count either
            try git(["add", "App/xcmutate.yml"], in: repo)
            try git(["commit", "-q", "-m", "config"], in: repo)
            try write("run: {timeoutFactor: 4}\n", "App/xcmutate.yml", in: repo)
            let changed = RunSession.commit(of: root, ignoring: own, configFiles: configs, interruptedBy: nil)
            #expect(changed?.commit.dirty == false)
            #expect(changed?.commit.configChanged == true)
            try git(["checkout", "--", "App/xcmutate.yml"], in: repo)
            #expect(RunSession.commit(of: root, ignoring: own, configFiles: configs, interruptedBy: nil)?.commit.configChanged == nil)
        }
    }

    @Test func changesToWhatIsBuiltCount() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            let root = repo.appendingPathComponent("App")
            let own = [root.appendingPathComponent(".build/xcmutate-work").path]
            try write("run: {}\n", "App/xcmutate.yml", in: repo)

            // A changed source, an untracked test, and an untracked directory that holds more than the work directory
            try write("// changed\n", "App/Sources/A.swift", in: repo)
            try write("// new\n", "App/Tests/BTests.swift", in: repo)
            try write("x", "App/.build/xcmutate-work/src/A.swift", in: repo)
            try write("x", "App/.build/Generated.swift", in: repo)
            let found = try #require(RunSession.commit(of: root, ignoring: own, configFiles: [root.appendingPathComponent("xcmutate.yml").path], interruptedBy: nil))
            #expect(found.commit.dirty)
            #expect(Set(found.changes) == ["App/Sources/A.swift", "App/Tests/BTests.swift", "App/.build/"])
        }
    }

    @Test func everyOtherChangeCountsAlsoMarkdownAndRenames() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            // A Markdown file can be a resource that a test reads
            try write("new\n", "App/Tests/Fixtures/table.md", in: repo)
            #expect(RunSession.commit(of: repo, interruptedBy: nil)?.changes == ["App/Tests/Fixtures/"])
            try FileManager.default.removeItem(at: repo.appendingPathComponent("App/Tests/Fixtures"))
            try write("changed\n", "README.md", in: repo)
            #expect(RunSession.commit(of: repo, interruptedBy: nil)?.changes == ["README.md"])
            try git(["checkout", "--", "README.md"], in: repo)

            try git(["mv", "Notes.swift", "Notes.md"], in: repo)
            let found = try #require(RunSession.commit(of: repo, interruptedBy: nil))
            #expect(found.commit.dirty)
            #expect(found.changes == ["Notes.swift -> Notes.md"])
        }
    }

    @Test func literalPathspecsInTheEnvironmentDoNotHideChanges() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            try write("// changed\n", "App/Sources/A.swift", in: repo)
            let found = RunSession.commit(of: repo, configFiles: [repo.appendingPathComponent("xcmutate.yml").path],
                                          environment: ["GIT_LITERAL_PATHSPECS": "1"], interruptedBy: nil)
            #expect(found?.changes == ["App/Sources/A.swift"])
        }
    }

    @Test func theRunLeavesOutItsOwnFilesAndTheConfigFileThatInitReplaced() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try write("{}\n", "xcmutate.config.json", in: repo)
            try makeRepository(repo)
            // init moved the JSON file's settings into xcmutate.yml and removed it; the action's progress file
            try FileManager.default.removeItem(at: repo.appendingPathComponent("xcmutate.config.json"))
            try write("run: {}\n", "xcmutate.yml", in: repo)
            try write("{}\n", "mutation-report/progress.jsonl", in: repo)
            try write("{}\n", "mutation-report/mutation.json", in: repo)
            try write("{}\n", "impact.json", in: repo)

            let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                     extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
            var config = RunConfiguration(root: repo, files: [], changedLines: nil, onlyKeys: [], xcode: xcode, prepareCommand: nil,
                                          workDirectory: base.appendingPathComponent("work"))
            config.configFile = repo.appendingPathComponent("xcmutate.yml")
            config.progressFile = repo.appendingPathComponent("mutation-report/progress.jsonl")
            config.writeImpactMap = repo.appendingPathComponent("impact.json")
            config.fingerprintIgnoredPaths = [repo.appendingPathComponent("mutation-report/mutation.json").path]
            let session = RunSession(config: config)
            let found = try #require(RunSession.commit(of: repo, ignoring: session.ownPaths, configFiles: session.configPaths, interruptedBy: nil))
            #expect(found.changes.isEmpty)
            #expect(found.commit.configChanged == true)

            try write("// new\n", "mutation-report/Other.swift", in: repo)
            #expect(RunSession.commit(of: repo, ignoring: session.ownPaths, configFiles: session.configPaths, interruptedBy: nil)?.changes == ["mutation-report/"])   // the untracked directory, as git lists it
        }
    }

    @Test func gitsMessagesOnStandardErrorAreNotPaths() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            try write("run: {}\n", "xcmutate.yml", in: repo)
            // GIT_TRACE writes lines to standard error for every command
            let found = try #require(RunSession.commit(of: repo, configFiles: [repo.appendingPathComponent("xcmutate.yml").path],
                                                       environment: ["GIT_TRACE": "1"], interruptedBy: nil))
            #expect(found.changes.isEmpty)
            #expect(!found.commit.sha.contains(" "))
        }
    }

    @Test func namesThatAreNotUTF8AreQuotedAndCount() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            // A name in Latin-1 (`caf\xE9.txt`), not valid UTF-8: git quotes it with octal escapes
            var bytes = Array(repo.path.utf8) + Array("/caf".utf8) + [0xE9] + Array(".txt".utf8)
            bytes.append(0)
            let fd = bytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) { open($0.baseAddress!, O_CREAT | O_WRONLY, 0o644) }
            }
            guard fd >= 0 else { return }   // a file system that refuses such names
            close(fd)
            let found = try #require(RunSession.commit(of: repo, interruptedBy: nil))
            #expect(found.commit.dirty)
            #expect(found.changes == ["\"caf\\351.txt\""])
        }
    }

    @Test func symbolicLinksAreLeftOutByTheirOwnPath() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try makeRepository(repo)
            try write("run: {}\n", "shared/xcmutate.yml", in: base)
            try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("App/xcmutate.yml").path,
                                                       withDestinationPath: base.appendingPathComponent("shared/xcmutate.yml").path)
            let found = try #require(RunSession.commit(of: repo, configFiles: [repo.appendingPathComponent("App/xcmutate.yml").path], interruptedBy: nil))
            #expect(found.changes.isEmpty)
            #expect(found.commit.configChanged == true)
        }
    }

    @Test func porcelainLines() {
        #expect(RunSession.changedPaths(porcelain: "") == [])
        #expect(RunSession.changedPaths(porcelain: " M a.swift\n?? docs/\nR  a.swift -> b.md\n") == ["a.swift", "docs/", "a.swift -> b.md"])
        // Something that is not an entry counts, rather than being taken for a clean tree
        #expect(RunSession.changedPaths(porcelain: "x\n") == ["x"])
    }

    @Test func pathsInsideTheRepository() throws {
        try withScratch { base in
            let repo = base.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            let paths = RunSession.pathsInside(top: repo, [repo.appendingPathComponent("a[1]/x.yml").path,
                                                           base.appendingPathComponent("elsewhere").path, repo.path])
            #expect(paths == ["a[1]/x.yml"])
        }
    }

    @Test func listedPaths() {
        #expect(RunSession.listed(["a"]) == "a")
        #expect(RunSession.listed(["a", "b", "c"]) == "a, b, c")
        #expect(RunSession.listed(["a", "b", "c", "d", "e"]) == "a, b, c and 2 more")
    }
}
