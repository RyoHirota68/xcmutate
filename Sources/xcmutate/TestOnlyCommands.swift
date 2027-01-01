import ArgumentParser
import Foundation
import MutatorCore
import MutatorRunner

/// `test-scope` (experimental): the tests that a change adds or edits, and the production files for a run with them.
struct TestScopeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test-scope",
        abstract: "Experimental: the tests that a change adds or edits, and the production files for a run with them.",
        discussion: """
        For a pull request that changes tests and leaves production code alone. `run --since` mutates changed lines \
        only, so it selects nothing there. This command finds the changed test files since the merge base with \
        --since, names their tests (or takes --test), and chooses production files: with --impact-map, the files \
        whose mutants the selected suites evaluated in the run that wrote the map; otherwise, or when the map cannot \
        answer for a test, every file that a run of whole files would mutate. It says what it left out and why.

        Nothing is built or run, and no verdict comes from here: pass the printed files and --only-testing to run, \
        whose own baseline decides. To see whether the change adds detection, run the same files with the tests \
        before and after the change and compare the two JSON reports with `\(ToolInfo.name) compare`.

        Examples:
          \(ToolInfo.name) test-scope --since origin/main --package Shop
          \(ToolInfo.name) test-scope --since origin/main --impact-map impact.json
          \(ToolInfo.name) test-scope --test ShopTests/ShippingTests --impact-map impact.json
        """)

    @Option(help: "Look at the test files changed since the merge base with this git ref (uncommitted and untracked files count).")
    var since: String?

    @Option(name: .customLong("test"), help: "A test to select instead of those found in changed files, as -only-testing: takes it (repeatable). With --since the two are compared.")
    var tests: [String] = []

    @Option(help: "The test target of the changed test files, when it cannot be told from their path (Tests/<Target>/… or a folder whose name ends in Tests).")
    var testTarget: String?

    @Option(help: "An impact map written by run --select-tests reach --write-impact-map: the production files are those that the selected suites reached.")
    var impactMap: String?

    @Option(help: "The --package of the run: production files are those below this directory.")
    var package: String?

    @Option(help: "Directory that paths are relative to (default: the git top-level directory of the current directory).")
    var root: String?

    @Option(help: "Config file, for its exclude patterns (default: as for run).")
    var config: String?

    @Option(help: "Output format.")
    var format: OutputFormat = .text

    func validate() throws {
        if since == nil, tests.isEmpty { throw ValidationError("Give --since <ref> to find the changed tests, or name them with --test.") }
    }

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let (output, rootURL) = try scope(cwd: cwd)
        switch format {
        case .json:
            try printJSON(output)
        case .text:
            print(Self.text(output.plan, base: output.base, since: since, package: package, rootURL: rootURL, cwd: cwd))
        }
    }

    /// What the command prints, and the root that its paths are relative to.
    func scope(cwd: URL) throws -> (output: Output, rootURL: URL) {
        let rootURL: URL
        if let root {
            rootURL = URL(fileURLWithPath: root, relativeTo: cwd).standardizedFileURL
        } else if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            rootURL = URL(fileURLWithPath: top).standardizedFileURL
        } else {
            if let refusal = GitOwnership.refusal(at: cwd.path) { throw ValidationError("test-scope: \(refusal)") }
            throw ValidationError("test-scope works in a git repository: run it inside one, or give --root.")
        }
        let top = rootURL.path
        var selection: FileSelector.Selection
        do {
            selection = try WorkCopyFiles.select(root: rootURL, patterns: try loadConfig(try configFile(given: config, root: rootURL, cwd: nil)).exclude ?? [])
        } catch let error as ValidationError {
            // A failed git command, with git's own words: a refusal for the owner is said with its command
            if let refusal = GitOwnership.refusal(at: top) { throw ValidationError(refusal) }
            throw error
        } catch {
            throw GitDiff.notInRepository(top, "so there is no list of tracked files to choose from.")
        }
        var packagePrefix: String?
        if let package {
            let url = URL(fileURLWithPath: package, relativeTo: cwd).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else { throw ValidationError("--package \(package) does not exist (looked for \(url.path))") }
            let relative = Self.relative(url, to: rootURL)
            if !relative.isEmpty, relative != ".", !relative.hasPrefix("/") {
                selection = selection.narrowed(to: relative)
                packagePrefix = relative + "/"
            }
        }
        let allFiles = selection.included

        // The tracked files changed since the commit (committed, staged and unstaged) and the untracked ones, below
        // the root and relative to it, as the selection, the package prefix and the map use them
        func changed(since commit: String) throws -> [String] {
            let outputs = try [ChangedPaths.trackedArguments(from: commit, to: nil), ChangedPaths.untrackedArguments].map {
                Data(try GitDiff.git($0, cwd: top).utf8)
            }
            return ChangedPaths.decode(outputs)
        }
        // And those outside the root over the same range (from the top level), which make the plan fall back
        // The impact map, which may lie there without being ignored by git, does not count (the config file does:
        // it can change the build and the tests)
        var changedOutside: [String] = []
        let gitTop = try? GitDiff.git(["rev-parse", "--show-toplevel"], cwd: top).trimmingCharacters(in: .whitespacesAndNewlines)
        let own = [impactMap.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL.path }].compactMap { $0 }
        let excluding = gitTop.map { ChangedPaths.excluded(own, top: $0) } ?? []
        func noteOutside(since commit: String) throws {
            let outputs = try [ChangedPaths.outsideTrackedArguments(from: commit, to: nil, excluding: excluding),
                               ChangedPaths.outsideUntrackedArguments(excluding: excluding)].map {
                Data(try GitDiff.git($0, cwd: top).utf8)
            }
            let outside = ChangedPaths.thatCount(outside: ChangedPaths.decode(outputs))
            if !outside.isEmpty { changedOutside.append(ChangedPaths.outsideReason(outside, since: commit)) }
        }

        var changedTests: [TestScope.TestFile] = []
        var changedProduction: [String] = []
        var base: String?
        if let since {
            guard (try? GitDiff.git(["rev-parse", "--verify", "--quiet", since + "^{commit}"], cwd: top)) != nil else {
                throw ValidationError("--since \(since): git knows no commit of that name in \(top).")
            }
            let found = (try? GitDiff.git(["merge-base", since, "HEAD"], cwd: top).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? since
            base = found
            try noteOutside(since: found)
            for path in try changed(since: found) where path.hasSuffix(".swift") {
                if let packagePrefix, !path.hasPrefix(packagePrefix) { continue }
                if TestScope.isTestPath(path) {
                    let source = try? String(contentsOf: rootURL.appendingPathComponent(path), encoding: .utf8)
                    changedTests.append(TestScope.testFile(path: path, source: source, target: testTarget, atBase: Self.version(of: path, at: found, in: top)))
                } else {
                    changedProduction.append(path)
                }
            }
        }

        var map: ImpactMap?
        var mapProblem: String?
        var changedSinceMap: [String] = []
        var mapNotes: [String] = []
        if let impactMap {
            let url = URL(fileURLWithPath: impactMap, relativeTo: cwd).standardizedFileURL
            if let data = FileManager.default.contents(atPath: url.path), let decoded = try? JSONDecoder().decode(ImpactMap.self, from: data) {
                if decoded.version != ImpactMap.formatVersion {
                    mapProblem = "the impact map has format version \(decoded.version), this tool reads \(ImpactMap.formatVersion)"
                } else if (try? GitDiff.git(["merge-base", "--is-ancestor", decoded.commit, "HEAD"], cwd: top)) == nil {
                    mapProblem = "the map's commit \(decoded.commit.prefix(10)) is not an ancestor of HEAD in this clone (fetch the history, or make a new map)"
                } else {
                    map = decoded
                    changedSinceMap = try changed(since: decoded.commit).filter { $0.hasSuffix(".swift") && !TestScope.isTestPath($0) }
                    if decoded.commit != base { try noteOutside(since: decoded.commit) }
                    if decoded.dirty { mapNotes.append("the map was written from a working tree with uncommitted changes") }
                    if decoded.wholeFiles == false {
                        mapNotes.append("the map's run did not mutate whole files (--since, --only, --max-mutants or --shard): it records a suite's reach only through the lines that had mutants")
                    }
                }
            } else {
                mapProblem = "the impact map \(url.path) could not be read"
            }
        } else {
            mapProblem = "no impact map (--impact-map): nothing records which production files the tests reach"
        }

        var plan = TestScope.plan(changedTests: changedTests, changedProduction: changedProduction, explicitTests: tests,
                                  map: map, mapProblem: mapProblem, changedSinceMap: changedSinceMap, allFiles: allFiles,
                                  changedOutside: changedOutside)
        plan.omissions += mapNotes
        return (Output(base: base, plan: plan), rootURL)
    }

    /// A file's contents at a commit: absent when git says that the commit has no such file, unknown when it cannot
    /// be read (then the caller cannot tell what the file declared there). `path` is relative to `top`, the root, which
    /// may be a directory below the top level of the repository: both lookups are made relative to it.
    static func version(of path: String, at commit: String, in top: String) -> TestScope.BaseVersion {
        if let source = try? GitDiff.git(["show", ChangedPaths.object(path, at: commit)], cwd: top) { return .source(source) }
        // The commit exists and its tree lists no such path: the file was added since
        guard (try? GitDiff.git(["rev-parse", "--verify", "--quiet", commit + "^{commit}"], cwd: top)) != nil,
              (try? GitDiff.git(["--no-literal-pathspecs", "ls-tree", "--name-only", commit, "--", ChangedPaths.literal(path)], cwd: top))?.isEmpty == true else { return .unknown }
        return .absent
    }

    struct Output: Encodable {
        var experimental = true
        var base: String?
        var plan: TestScope.Plan
    }

    static func relative(_ url: URL, to root: URL) -> String {
        let path = Paths.canonical(url)
        let rootPath = Paths.canonical(root)
        if path == rootPath { return "." }
        return path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : path
    }

    /// A word for a POSIX shell: as it is when it holds only safe characters, else in single quotes.
    static func shellQuoted(_ word: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./=:@%+,")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(safe.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func text(_ plan: TestScope.Plan, base: String?, since: String?, package: String?, rootURL: URL, cwd: URL) -> String {
        var lines: [String] = []
        lines.append("test-scope (experimental)" + (since.map { " since \($0)" + (base.map { " (merge base \($0.prefix(10)))" } ?? "") } ?? ""))
        if !plan.testFiles.isEmpty {
            lines.append("changed test files:")
            for file in plan.testFiles {
                let what: String
                if file.removed { what = "removed" } else if file.helper { what = "declares no tests (a helper)" } else {
                    what = (file.suites.map { "suite \($0)" } + file.topLevelTests.map { "@Test \($0)()" }).joined(separator: ", ")
                }
                lines.append("  \(file.path) [\(file.target ?? "target unknown")]: \(what)")
                if let gone = file.removedTests, !gone.isEmpty { lines.append("    declared at the merge base and not now: \(gone.joined(separator: ", "))") }
            }
        }
        lines.append("tests (\(plan.tests.count)): " + (plan.tests.isEmpty ? "none" : plan.tests.joined(separator: " ")))
        if let notGiven = plan.notGiven, !notGiven.isEmpty { lines.append("  in changed files but not given with --test: \(notGiven.joined(separator: " "))") }
        if let notChanged = plan.notChanged, !notChanged.isEmpty { lines.append("  given with --test but not declared in a changed file: \(notChanged.joined(separator: " "))") }
        lines.append("production files (\(plan.files.count), \(plan.basis == .map ? "from the impact map" : "fallback: every file that a run of whole files would mutate")):")
        for file in plan.files {
            lines.append("  \(file)" + (plan.addedFiles[file].map { "  (\($0))" } ?? ""))
        }
        if !plan.fallbackReasons.isEmpty {
            lines.append("why the fallback:")
            for reason in plan.fallbackReasons { lines.append("  \(reason)") }
        }
        if !plan.omissions.isEmpty {
            lines.append("what this scope can miss:")
            for omission in plan.omissions { lines.append("  \(omission)") }
        }
        if !plan.files.isEmpty {
            // Paths for a run started in the current directory
            let files = plan.files.map { relative(rootURL.appendingPathComponent($0), to: cwd) }
            var command = "\(ToolInfo.name) run"
            if let package { command += " --package \(shellQuoted(package))" }
            command += " " + files.map(shellQuoted).joined(separator: " ")
            for test in plan.tests { command += " --only-testing \(shellQuoted(test))" }
            lines.append("a run with these (add the build options of your project):")
            lines.append("  \(command)")
        }
        return lines.joined(separator: "\n")
    }
}

/// `compare` (experimental): the verdicts of a run with the tests before a change and one with the tests after it.
struct Compare: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Experimental: compare the verdicts of two runs on the same production code, with the tests before and after a change.",
        discussion: """
        Give the JSON report of a run with the tests before the change and one with the tests after it, made with the \
        same files, options and test selection. Mutants are matched by stable key. A mutant counts as added detection \
        only when the production source of its file is the same at both reports' commits (git is asked; a report \
        of a working tree with uncommitted changes cannot be checked) and both runs gave it a verdict. Everything \
        else is listed as unavailable, skipped or unmatched, with the reason.

        With --test, the tests that the change adds or edits: the output also says which detections after the change \
        name one of them in killedBy.

        Example:
          git switch --detach origin/main && \(ToolInfo.name) run Sources/Shop/Shipping.swift --report json:before.json
          git switch my-branch            && \(ToolInfo.name) run Sources/Shop/Shipping.swift --report json:after.json
          \(ToolInfo.name) compare before.json after.json --test ShopTests/ShippingTests
        """)

    @Argument(help: "The JSON report of the run with the tests before the change.")
    var before: String

    @Argument(help: "The JSON report of the run with the tests after the change.")
    var after: String

    @Option(name: .customLong("test"), help: "A test that the change adds or edits, as -only-testing: takes it (repeatable).")
    var tests: [String] = []

    @Option(help: "The git repository in which the production sources of both commits are compared (default: the root that the after report names).")
    var root: String?

    @Option(help: "Output format.")
    var format: OutputFormat = .text

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        func load(_ path: String) throws -> RunReport {
            let url = URL(fileURLWithPath: path, relativeTo: cwd)
            guard let data = FileManager.default.contents(atPath: url.path) else { throw ValidationError("\(path): cannot be read") }
            do {
                return try ReportKeyScheme.decodeReport(data)
            } catch let problem as ReportKeyScheme.Problem {
                switch problem {
                case .malformed: throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) (\(problem))")
                case .missing: throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) in its current form: \(problem), so its keys cannot be matched. Run both again with this version.")
                case .unsupported: throw ValidationError("\(path): \(problem): its keys cannot be matched. Run both again with this version.")
                }
            } catch {
                throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) (\(error))")
            }
        }
        let beforeReport = try load(before)
        let afterReport = try load(after)
        let rootPath = root.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL.path } ?? afterReport.root
        let result = DetectionComparison.compare(before: beforeReport, after: afterReport, sourceDifference: { file in
            Self.sourceDifference(file: file, before: beforeReport.commit, after: afterReport.commit, root: rootPath)
        }, selectedTests: tests)
        switch format {
        case .json: try printJSON(result)
        case .text: print(DetectionComparison.text(result))
        }
    }

    /// Nil when the file is the same at both commits, else why it is not known to be.
    static func sourceDifference(file: String, before: RunReport.Commit?, after: RunReport.Commit?, root: String) -> String? {
        guard let before, let after else { return "a report has no commit, so its sources cannot be compared" }
        if before.dirty || after.dirty {
            return "the \(before.dirty ? "before" : "after") run was made from a working tree with uncommitted changes, so its sources cannot be compared with git"
        }
        if before.sha == after.sha { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", root, "diff", "--quiet", "--no-ext-diff", before.sha, after.sha, "--", file]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "git could not be started" }
        process.waitUntilExit()
        switch process.terminationStatus {
        case 0: return nil
        case 1: return "the production source differs between \(before.sha.prefix(10)) and \(after.sha.prefix(10))"
        default: return "git could not compare \(file) at \(before.sha.prefix(10)) and \(after.sha.prefix(10)) in \(root) (a commit that is not in this clone?)"
        }
    }
}
