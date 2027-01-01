import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `xcmutate plan`, run as the built executable on small repositories: what it selects (compared with `list`, which
/// goes through the same selection), the questions it asks instead of guessing, the command it offers (accepted by
/// the parser of `run`), and that it changes nothing and starts no build, test or `--prepare`.
@Suite(.serialized) struct PlanCommandTests {
    static var available: Bool { CommandLineTests.available }

    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String

        /// The plan of `--format json`: standard output must be one JSON object and nothing else.
        func plan() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [String: Any], "not one JSON object: \(stdout)\n\(stderr)")
        }
    }

    private func xcmutate(_ arguments: [String], in directory: URL, environment: [String: String]? = nil) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(CommandLineTests.executable))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // Both read to the end before waiting: a full pipe would block the process
        nonisolated(unsafe) var errData = Data()
        let reader = Thread { errData = err.fileHandleForReading.readDataToEndOfFile() }
        reader.start()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        while !reader.isFinished { Thread.sleep(forTimeInterval: 0.01) }
        return Output(status: process.terminationStatus, stdout: String(decoding: outData, as: UTF8.self), stderr: String(decoding: errData, as: UTF8.self))
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let result = try #require(runProcess("/usr/bin/git", ["-C", directory.path, "-c", "user.email=test@example.com", "-c", "user.name=Test",
                                                               "-c", "commit.gpgsign=false"] + arguments))
        try #require(result.status == 0, "git \(arguments.joined(separator: " ")): \(result.output)")
        return result.output
    }

    private func write(_ text: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static let function = "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n"
    static let added = "func added(_ a: Int) -> Bool {\n    return a > 1\n}\n"

    /// A committed repository: a package (at `package`, relative to the repository) with `Sources/Lib/A.swift`,
    /// `B.swift` and `Gen.swift` and a test file, and the files of `extra`.
    private func withRepository(name: String = "repo", package: String = ".", extra: [String: String] = [:], _ body: (URL) throws -> Void) throws {
        try withTemporaryDirectory("xcmutate-plan") { parent in
            let directory = parent.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "."], in: directory)
            let prefix = package == "." ? "" : package + "/"
            try write("// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"Lib\", targets: [.target(name: \"Lib\"), .testTarget(name: \"LibTests\", dependencies: [\"Lib\"])])\n",
                      prefix + "Package.swift", in: directory)
            for file in ["A", "B", "Gen"] { try write(Self.function, prefix + "Sources/Lib/\(file).swift", in: directory) }
            try write("import XCTest\n@testable import Lib\nfinal class ATests: XCTestCase {\n    func testKeep() { XCTAssertTrue(keep(0)) }\n}\n",
                      prefix + "Tests/LibTests/ATests.swift", in: directory)
            for (path, text) in extra { try write(text, path, in: directory) }
            try git(["add", "-A"], in: directory)
            try git(["commit", "-q", "-m", "init"], in: directory)
            try body(directory)
        }
    }

    private func append(_ text: String, to path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try (try String(contentsOf: url, encoding: .utf8) + text).write(to: url, atomically: true, encoding: .utf8)
    }

    /// The keys that `list --since <ref> --keys` prints, the same selection without a plan.
    private func listedKeys(_ arguments: [String], in directory: URL) throws -> [String] {
        let result = try xcmutate(["list", "--keys"] + arguments, in: directory)
        try #require(result.status == 0, "\(result.stdout)\(result.stderr)")
        // The key follows two spaces (it may hold one: a path with a space)
        return result.stdout.split(separator: "\n").filter { $0.contains(": [") }.compactMap { $0.components(separatedBy: "  ").last }
    }

    /// Staged, unstaged and untracked changes are planned as `list` selects them; a changed test file and a file of
    /// `exclude` are named as not mutated; standard output is the JSON alone; the command is the one typed, without
    /// the options of plan, and the parser of run takes it.
    /// Two options at one file (#477) are refused by the plan as by the run: a question, no command, and the files
    /// as they were.
    @Test(.enabled(if: available)) func aPlanOffersNoRunWhoseOptionsShareAFile() throws {
        try withRepository(extra: ["baseline.json": "{}\n", "xcmutate.accepted.json": "{\"accepted\": []}\n"]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let result = try xcmutate(["plan", "--format", "json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm",
                                       "--baseline-report", "baseline.json", "--progress-file", "./baseline.json"], in: directory)
            let plan = try result.plan()
            #expect(plan["status"] as? String == "needsInput", "\(result.stdout)")
            #expect(plan["run"] == nil)
            let questions = try #require(plan["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "options"
                && ($0["question"] as? String)?.contains("--progress-file and --baseline-report name the same file") == true }, "\(questions)")
            #expect(try String(contentsOf: directory.appendingPathComponent("baseline.json"), encoding: .utf8) == "{}\n")
            // A conflict that validate() leaves to the run (not the progress file's): the plan refuses it as well
            let history = try xcmutate(["plan", "--format", "json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm",
                                        "--history", "h.md", "--report", "markdown:./h.md"], in: directory).plan()
            #expect(history["run"] == nil)
            #expect((history["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?
                .contains("--history and --report markdown name the same file") == true } == true, "\(history)")
            // The accepted file at its default path, which the plan knows from the root
            let accepted = try xcmutate(["plan", "--format", "json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm",
                                         "--progress-file", "xcmutate.accepted.json"], in: directory).plan()
            #expect(accepted["run"] == nil)
            #expect((accepted["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?
                .contains("--progress-file and the accepted file (from default) name the same file") == true } == true, "\(accepted)")
        }
    }

    @Test(.enabled(if: available)) func aPlanSelectsTheMutantsOfListAndOffersTheRun() throws {
        try withRepository(extra: ["xcmutate.yml": "exclude:\n  - Sources/Lib/Gen.swift\n"]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            try git(["add", "Sources/Lib/A.swift"], in: directory)                          // staged
            try append(Self.added, to: "Sources/Lib/B.swift", in: directory)                // unstaged
            try write(Self.added, "Sources/Lib/C.swift", in: directory)                     // untracked
            try append(Self.added, to: "Sources/Lib/Gen.swift", in: directory)              // excluded by the config file
            try append("\n", to: "Tests/LibTests/ATests.swift", in: directory)              // a test

            let typed = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"]
            let result = try xcmutate(["plan", "--format", "json"] + typed, in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            #expect(plan["planVersion"] as? Int == 1)
            #expect(plan["status"] as? String == "ready")
            let files = try #require(plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == ["Sources/Lib/A.swift", "Sources/Lib/B.swift", "Sources/Lib/C.swift"])
            let counts = try #require(files["excludedCounts"] as? [String: Int])
            #expect(counts["test-code"] == 1 && counts["config-exclude"] == 1, "\(counts)")
            let mutants = try #require(plan["mutants"] as? [String: Any])
            let keys = try #require(mutants["selectedKeys"] as? [String])
            #expect(!keys.isEmpty)
            #expect(Set(keys) == Set(try listedKeys(["--since", "HEAD"], in: directory)))
            #expect(mutants["selected"] as? Int == keys.count && mutants["candidates"] as? Int == keys.count)
            let run = try #require(plan["run"] as? [String: Any])
            let arguments = try #require(run["arguments"] as? [String])
            #expect(arguments == ["xcmutate", "run"] + typed)
            #expect(run["commandLine"] as? String == "xcmutate run --since HEAD --package . --runner swiftpm")
            // The same plan with --json, and as text for people
            #expect(try xcmutate(["plan", "--json"] + typed, in: directory).plan()["run"] != nil)
            let text = try xcmutate(["plan"] + typed, in: directory)
            #expect(text.status == 0)
            #expect(text.stdout.contains("Run:\n  xcmutate run --since HEAD --package . --runner swiftpm\n"), "\(text.stdout)")

            // The parser of run takes the command (a fake `swift` makes the build fail: exit 2, not a usage error)
            let bin = directory.deletingLastPathComponent().appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try writeExecutable("#!/bin/sh\nexit 1\n", to: bin.appendingPathComponent("swift"))
            let work = directory.deletingLastPathComponent().appendingPathComponent("work").path
            let started = try xcmutate(Array(arguments.dropFirst()) + ["--work-dir", work, "--no-caffeinate"], in: directory,
                                       environment: ["PATH": bin.path + ":/usr/bin:/bin"])
            #expect(started.status == 2, "\(started.stdout)\(started.stderr)")
            #expect(!started.stderr.contains("Usage:"), "\(started.stderr)")
        }
    }

    /// A package in a subdirectory with a space in its name, in a repository whose path has one too: only its files,
    /// and its path as one argument of the command.
    @Test(.enabled(if: available)) func aNestedPackageWithSpacesInItsPath() throws {
        try withRepository(name: "the repo", package: "My Package", extra: ["Sources/Other.swift": Self.function]) { directory in
            try append(Self.added, to: "My Package/Sources/Lib/A.swift", in: directory)
            try append(Self.added, to: "Sources/Other.swift", in: directory)
            let plan = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", "My Package", "--runner", "swiftpm"], in: directory).plan()
            #expect(plan["status"] as? String == "ready", "\(plan)")
            let files = try #require(plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == ["My Package/Sources/Lib/A.swift"])
            #expect(files["packageDirectory"] as? String == "My Package")
            let run = try #require(plan["run"] as? [String: Any])
            #expect(run["arguments"] as? [String] == ["xcmutate", "run", "--since", "HEAD", "--package", "My Package", "--runner", "swiftpm"])
            #expect(run["commandLine"] as? String == "xcmutate run --since HEAD --package 'My Package' --runner swiftpm")
            #expect(Set(try #require((plan["mutants"] as? [String: Any])?["selectedKeys"] as? [String]))
                    == Set(try listedKeys(["--since", "HEAD", "--package", "My Package"], in: directory)))
        }
    }

    /// init in a repository with two packages and an app, with `--package` below the root (#481): what it counts as
    /// the package's files is what `list --package` takes from the root, a trial started there with init's arguments
    /// lists the same keys (all of the package, relative to the repository), and an explicit `--root` still takes the
    /// whole repository. A diff in both packages plans the package's changes only.
    @Test(.enabled(if: available)) func initSamplesThePackageAsRunPackageTakesIt() throws {
        let manifest = "// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"Other\", targets: [.target(name: \"Other\")])\n"
        var extra = ["App/AppDelegate.swift": Self.function, "Packages/Other/Package.swift": manifest, "xcmutate.yml": "exclude:\n  - \"**/B.swift\"\n"]
        for index in 0..<12 { extra["Packages/Other/Sources/Other/O\(index).swift"] = Self.function }
        try withRepository(package: "Packages/Shop Kit", extra: extra) { directory in
            let package = "Packages/Shop Kit"
            // Every Swift file changes (sources and tests of both packages, and the app): list takes from each one
            // that it would mutate the mutants of the added lines
            let swift = try git(["ls-files", "*.swift"], in: directory).split(separator: "\n").map(String.init)
            for file in swift { try append(Self.added, to: file, in: directory) }
            let since = ["--since", "HEAD"]
            let listed = try listedKeys(since + ["--package", package], in: directory)
            #expect(!listed.isEmpty && listed.allSatisfy { $0.hasPrefix(package + "/") }, "\(listed)")
            let files = Set(listed.map { $0.components(separatedBy: "::")[0] })
            let options = ProjectSetup.Options(root: directory, configFile: directory.appendingPathComponent("xcmutate.yml"), executable: "x", cwd: directory)
            let sample = try ProjectSetup.sampleFiles(options, exclude: ["**/B.swift"], package: package)
            #expect(sample.narrowedToPackage && sample.files.isEmpty)
            #expect(sample.scope.hasPrefix("the \(files.count) Swift files of the package \(package),"), "\(sample.scope) \(files)")
            let facts = ProjectSetup.Facts(container: ("package", package), scheme: "", destination: "platform=macOS", isSimulator: false)
            let selection = ProjectSetup.trialSelection(options, facts: facts, sample: sample)
            #expect(Set(try listedKeys(since + selection, in: directory)) == Set(listed))
            #expect(try listedKeys(since + ["--root", directory.path, "--package", package], in: directory).contains { $0.hasPrefix("Packages/Other/") })
            // The plan of a pull request that changes both packages: the package's files only
            let plan = try xcmutate(["plan", "--json"] + since + ["--package", package, "--runner", "swiftpm"], in: directory).plan()
            #expect(Set((plan["files"] as? [String: Any])?["mutated"] as? [String] ?? []) == files, "\(plan)")
        }
    }

    /// No base: a question, never the whole repository. A base that git does not know, a diff of tests only and an
    /// empty diff are said as such, without a command.
    @Test(.enabled(if: available)) func aMissingBaseOrAnEmptyDiffIsNeverAWholeRun() throws {
        try withRepository { directory in
            let swiftpm = ["--package", ".", "--runner", "swiftpm"]
            let noBase = try xcmutate(["plan", "--json"] + swiftpm, in: directory)
            #expect(noBase.status == 3)
            let plan = try noBase.plan()
            #expect(plan["status"] as? String == "needsInput")
            #expect(plan["files"] == nil && plan["mutants"] == nil && plan["run"] == nil)
            #expect((plan["questions"] as? [[String: Any]])?.first?["kind"] as? String == "base")

            let unknown = try xcmutate(["plan", "--json", "--since", "no-such-branch"] + swiftpm, in: directory)
            #expect(unknown.status == 3)
            let questions = try #require(try unknown.plan()["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "base" && ($0["question"] as? String)?.contains("git knows no commit") == true }, "\(questions)")

            let empty = try xcmutate(["plan", "--json", "--since", "HEAD"] + swiftpm, in: directory)
            #expect(empty.status == 4, "\(empty.stdout)\(empty.stderr)")
            #expect(try empty.plan()["status"] as? String == "noCandidates")
            #expect(try empty.plan()["run"] == nil)

            try append("\n" + Self.added.replacingOccurrences(of: "func", with: "private func"), to: "Tests/LibTests/ATests.swift", in: directory)
            let tests = try xcmutate(["plan", "--json", "--since", "HEAD"] + swiftpm, in: directory)
            #expect(tests.status == 4)
            let files = try #require(try tests.plan()["files"] as? [String: Any])
            #expect((files["mutated"] as? [String])?.isEmpty == true)
            #expect((files["excludedCounts"] as? [String: Int])?["test-code"] == 1)
        }
    }

    /// The config file's options and a profile, with their sources; the base of the command line over the profile's.
    /// The command keeps --profile, so that run reads the same file.
    @Test(.enabled(if: available)) func aProfileIsOverriddenByTheBaseOfTheCommandLine() throws {
        let config = "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  pr:\n    since: no-such-branch\n    maxMutants: 50\n"
        try withRepository(extra: ["xcmutate.yml": config]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let result = try xcmutate(["plan", "--json", "--profile", "pr", "--since", "HEAD"], in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            let base = try #require(plan["base"] as? [String: Any])
            #expect(base["ref"] as? String == "HEAD" && base["source"] as? String == "command line")
            let settings = try #require(plan["settings"] as? [[String: String]])
            #expect(settings.contains { $0["option"] == "--runner" && $0["source"] == "config" })
            #expect(settings.contains { $0["option"] == "--max-mutants" && $0["value"] == "50" && $0["source"] == "profile pr" })
            #expect((plan["run"] as? [String: Any])?["arguments"] as? [String] == ["xcmutate", "run", "--profile", "pr", "--since", "HEAD"])
            // Without the command line's base the profile's is used, and git does not know it
            let profileBase = try xcmutate(["plan", "--json", "--profile", "pr"], in: directory)
            #expect(profileBase.status == 3)
            #expect(try (profileBase.plan()["questions"] as? [[String: Any]])?.first?["kind"] as? String == "base")
        }
    }

    /// `--baseline` and `--baseline-report` are one setting (#653): in either spelling, with a configured report and
    /// without one, the plan names the report of the command line once, as `--baseline-report`, and the command it
    /// offers keeps the typed spelling and selects the same report when it is planned again. The configured report is
    /// then not read.
    @Test(.enabled(if: available)) func bothSpellingsOfTheBaselineAreOneSetting() throws {
        for configured in [false, true] {
            let config = "run:\n  package: .\n  runner: swiftpm\n" + (configured ? "  baselineReport: old.json\n" : "")
            // The configured report is not a report: a plan that read it would ask about it instead of offering a run
            let report = #"{"version": 1, "keyVersion": \#(MutantKeyScheme.version), "tool": {"name": "xcmutate", "version": "\#(ToolInfo.version)"}, "results": []}"#
            try withRepository(extra: ["xcmutate.yml": config, "old.json": "{}\n", "new.json": report]) { directory in
                try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
                for spelling in [["--baseline-report", "new.json"], ["--baseline-report=new.json"], ["--baseline", "new.json"], ["--baseline=new.json"]] {
                    let result = try xcmutate(["plan", "--json", "--since", "HEAD"] + spelling, in: directory)
                    #expect(result.status == 0, "\(spelling): \(result.stdout)\(result.stderr)")
                    let plan = try result.plan()
                    let baselines = try #require(plan["settings"] as? [[String: String]]).filter { $0["option"]?.hasPrefix("--baseline") == true }
                    #expect(baselines == [["option": "--baseline-report", "value": "new.json", "source": "command line"]], "configured \(configured), \(spelling): \(baselines)")
                    let arguments = try #require((plan["run"] as? [String: Any])?["arguments"] as? [String])
                    #expect(arguments == ["xcmutate", "run", "--since", "HEAD"] + spelling, "\(arguments)")
                    let replayed = try xcmutate(["plan", "--json"] + arguments.dropFirst(2), in: directory)
                    let again = try #require(try replayed.plan()["settings"] as? [[String: String]]).filter { $0["option"]?.hasPrefix("--baseline") == true }
                    #expect(again == baselines, "\(again)")
                }
                // Without the option, the configured report (relative to the file's directory), or none
                let plain = try #require(try xcmutate(["plan", "--json", "--since", "HEAD"], in: directory).plan()["settings"] as? [[String: String]])
                let fromFile = plain.filter { $0["option"]?.hasPrefix("--baseline") == true }
                #expect(fromFile.count == (configured ? 1 : 0) && fromFile.allSatisfy { $0["value"]?.hasSuffix("/old.json") == true && $0["source"] == "config" }, "\(fromFile)")
            }
        }
    }

    /// Files named like options after `--` are files (#478): the config file's base and gate stay, the mutants are
    /// those of the changed lines only, and the command offered keeps the files byte for byte. The same option before
    /// the separator still replaces the file's value.
    @Test(.enabled(if: available)) func filesNamedLikeOptionsAfterTheSeparatorKeepTheConfiguredSettings() throws {
        let files = ["--since=Example.swift", "--fail-under=Example.swift"]
        let config = "run:\n  package: .\n  runner: swiftpm\n  since: HEAD\n  failUnder: 80\n"
        try withRepository(extra: ["xcmutate.yml": config, files[0]: Self.function, files[1]: Self.function]) { directory in
            for file in files { try append(Self.added, to: file, in: directory) }
            let result = try xcmutate(["plan", "--json", "--"] + files, in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            let base = try #require(plan["base"] as? [String: Any])
            #expect(base["ref"] as? String == "HEAD" && base["source"] as? String == "config")
            let settings = try #require(plan["settings"] as? [[String: String]])
            #expect(settings.contains { $0["option"] == "--fail-under" && $0["value"] == "80" && $0["source"] == "config" })
            #expect(settings.contains { $0["option"] == "--since" && $0["value"] == "HEAD" && $0["source"] == "config" })
            // Only the added functions, as `list` selects the changed lines of the same files
            let keys = try #require((plan["mutants"] as? [String: Any])?["selectedKeys"] as? [String])
            #expect(!keys.isEmpty && keys.allSatisfy { $0.contains("added(_:)") })
            #expect(keys.sorted() == (try listedKeys(["--since", "HEAD", "--"] + files, in: directory)).sorted())
            let run = try #require(plan["run"] as? [String: Any])
            #expect(run["arguments"] as? [String] == ["xcmutate", "run", "--"] + files)
            // The text plan offers the same command
            let text = try xcmutate(["plan", "--"] + files, in: directory)
            #expect(text.stdout.contains("\n  " + (run["commandLine"] as? String ?? "?") + "\n"), "\(text.stdout)")
            // Before the separator, the command line wins
            let typed = try xcmutate(["plan", "--json", "--fail-under", "90", "--"] + files, in: directory).plan()
            #expect((typed["settings"] as? [[String: String]])?.contains { $0["option"] == "--fail-under" && $0["value"] == "90" && $0["source"] == "command line" } == true)
            #expect((typed["base"] as? [String: Any])?["source"] as? String == "config")
        }
    }

    static let iOSOnly = "#if os(iOS)\nfunc onIOS(_ a: Int) -> Bool {\n    return a == 0\n}\n#endif\n"
    static let macOSOnly = "#if os(macOS)\nfunc onMac(_ a: Int) -> Bool {\n    return a > 1\n}\n#endif\n"

    /// What the run selects before its build, as it says on standard error: `<n> mutants in <m> files (<k> ignored)`,
    /// and with --shard the share of the candidates. A fake `swift` stops it at the build, after the selection.
    private func runSelection(_ arguments: [String], in directory: URL) throws -> (selected: Int, ignored: Int, shardLine: String?) {
        let bin = directory.deletingLastPathComponent().appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try writeExecutable("#!/bin/sh\nexit 1\n", to: bin.appendingPathComponent("swift"))
        let work = directory.deletingLastPathComponent().appendingPathComponent("work-\(UUID().uuidString)").path
        let result = try xcmutate(["run"] + arguments + ["--work-dir", work, "--no-caffeinate"], in: directory,
                                  environment: ["PATH": bin.path + ":/usr/bin:/bin"])
        let lines = result.stderr.split(separator: "\n").map(String.init)
        let line = try #require(lines.first { $0.contains(" in ") && $0.contains(" ignored)") && $0.contains(" mutant") }, "\(result.stdout)\(result.stderr)")
        let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return (numbers.first ?? -1, numbers.last ?? -1, lines.first { $0.contains("--shard ") })
    }

    /// The plan evaluates `#if` for the destination as the run reads it: `macOS` (any case) is `platform=macOS`, and a
    /// destination given in a profile counts as one given on the command line. A change only inside `#if os(iOS)` is
    /// nothing to run for macOS with either spelling; with a branch for macOS as well, the same keys are selected, with
    /// --max-mutants and --shard too, and the run counts what the plan counts. The command keeps the spelling typed.
    @Test(.enabled(if: available)) func theDestinationIsReadAsTheRunReadsIt() throws {
        let config = "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  mac:\n    destination:\n      - macOS\n"
        try withRepository(extra: ["Sources/Lib/P.swift": Self.iOSOnly, "xcmutate.yml": config]) { directory in
            try write(Self.iOSOnly.replacingOccurrences(of: "a == 0", with: "a == 1"), "Sources/Lib/P.swift", in: directory)
            let spellings: [[String]] = [["--destination", "macOS"], ["--destination", "MACOS"], ["--destination", "platform=macOS"], [], ["--profile", "mac"]]
            for destination in spellings {
                let typed = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"] + destination
                let result = try xcmutate(["plan", "--json"] + typed, in: directory)
                #expect(result.status == 4, "\(destination): \(result.stdout)\(result.stderr)")
                let plan = try result.plan()
                #expect(plan["status"] as? String == "noCandidates", "\(destination)")
                let mutants = try #require(plan["mutants"] as? [String: Any])
                #expect(mutants["candidates"] as? Int == 0 && mutants["ignored"] as? Int == 1, "\(destination): \(mutants)")
                let deferred = plan["deferred"] as? [[String: String]] ?? []
                #expect(!deferred.contains { $0["setting"] == "#if os(…) branches" }, "\(destination): \(deferred)")
                let run = try runSelection(typed, in: directory)
                #expect(run.selected == 0 && run.ignored == 1, "\(destination): \(run)")
            }

            // A branch for macOS as well
            try append(Self.macOSOnly, to: "Sources/Lib/P.swift", in: directory)
            // `list` counts every branch: the keys of the branch for macOS, in its order
            let every = try listedKeys(["--since", "HEAD"], in: directory)
            let listed = every.filter { $0.contains("::onMac(") }
            #expect(!listed.isEmpty && every.count == listed.count + 1 && every.contains { $0.contains("::onIOS(") }, "\(every)")
            for limits in [[], ["--max-mutants", "1"], ["--shard", "1/2"], ["--shard", "2/2"]] {
                var selections: [[String]] = []
                for destination in spellings {
                    let typed = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"] + destination + limits
                    let result = try xcmutate(["plan", "--json"] + typed, in: directory)
                    let plan = try result.plan()
                    #expect(plan["planVersion"] as? Int == 1)
                    let mutants = try #require(plan["mutants"] as? [String: Any], "\(destination) \(limits): \(result.stdout)")
                    let keys = try #require(mutants["selectedKeys"] as? [String])
                    #expect(mutants["candidates"] as? Int == listed.count && mutants["ignored"] as? Int == 1, "\(destination) \(limits): \(mutants)")
                    #expect(keys.allSatisfy { $0.contains("onMac") }, "\(destination) \(limits): \(keys)")
                    selections.append(keys)
                    if destination == spellings[0] {
                        let run = try runSelection(typed, in: directory)
                        #expect(run.selected == keys.count && run.ignored == 1, "\(destination) \(limits): \(run) \(keys)")
                        if limits.first == "--shard" {
                            #expect(run.shardLine?.contains("of \(listed.count) mutants") == true, "\(run)")
                        }
                    }
                    if !keys.isEmpty {
                        #expect((plan["run"] as? [String: Any])?["arguments"] as? [String] == ["xcmutate", "run"] + typed)
                    }
                }
                #expect(Set(selections.map { $0 }).count == 1, "\(limits): \(selections)")
                if limits.isEmpty { #expect(selections[0] == listed) }
            }
            // The setting keeps its spelling and its source
            let settings = try #require(try xcmutate(["plan", "--json", "--since", "HEAD", "--profile", "mac"], in: directory).plan()["settings"] as? [[String: String]])
            #expect(settings.contains { $0["option"] == "--destination" && $0["value"] == "macOS" && $0["source"] == "profile mac" }, "\(settings)")

            // A shorthand that is not one is a question about the options, and a simulator's UDID that this Mac does
            // not have is a platform that is not known: every branch is counted, and the plan says so
            let wrong = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--destination", "iPhone"], in: directory)
            let questions = try #require(try wrong.plan()["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "options" && ($0["question"] as? String)?.contains("--destination iPhone") == true }, "\(questions)")
            let udid = "AAAAAAAA-0000-0000-0000-000000000003"
            for destination in [udid, "id=\(udid)"] {
                let unknown = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--scheme", "Lib", "--destination", destination], in: directory).plan()
                let deferred = try #require(unknown["deferred"] as? [[String: String]], "\(unknown)")
                #expect(deferred.contains { $0["setting"] == "#if os(…) branches" && $0["reason"]?.contains("--destination id=\(udid)") == true && $0["reason"]?.contains("not known") == true }, "\(deferred)")
                let mutants = try #require(unknown["mutants"] as? [String: Any])
                #expect(mutants["ignored"] as? Int == 0 && mutants["selectedKeys"] as? [String] == every, "\(mutants)")
            }
        }
    }

    /// Nothing is built, tested, prepared or written: fake `swift`, `xcodebuild` and `xcrun` on the path record any
    /// call, `--prepare` would create a file, and the checkout, the home directory and the temporary directory are
    /// compared before and after.
    @Test(.enabled(if: available)) func planningChangesNothingAndStartsNothing() throws {
        let config = "run:\n  package: .\n  runner: swiftpm\nprofiles:\n  pr:\n    since: HEAD\n"
        try withRepository(extra: ["xcmutate.yml": config]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let outside = directory.deletingLastPathComponent()
            let bin = outside.appendingPathComponent("bin")
            let home = outside.appendingPathComponent("home")
            let temporary = outside.appendingPathComponent("tmp")
            let calls = outside.appendingPathComponent("calls.log")
            for directory in [bin, home, temporary] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            for name in ["swift", "xcodebuild", "xcrun", "simctl", "xcodegen"] {
                try writeExecutable("#!/bin/sh\necho \"\(name) $*\" >> '\(calls.path)'\nexit 1\n", to: bin.appendingPathComponent(name))
            }
            func snapshot() throws -> [String] {
                let listing = (FileManager.default.enumerator(atPath: directory.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix(".git/") && $0 != ".git" }
                return listing.sorted() + [try git(["status", "--porcelain", "--untracked-files=all"], in: directory)]
            }
            let before = try snapshot()
            let result = try xcmutate(["plan", "--json", "--profile", "pr", "--prepare", "touch PREPARED && xcodegen generate"], in: directory,
                                      environment: ["PATH": bin.path + ":/usr/bin:/bin", "HOME": home.path, "TMPDIR": temporary.path + "/"])
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            #expect((plan["run"] as? [String: Any])?["arguments"] as? [String]
                    == ["xcmutate", "run", "--profile", "pr", "--prepare", "touch PREPARED && xcodegen generate"])
            #expect((plan["deferred"] as? [[String: String]])?.contains { $0["setting"] == "--prepare" } == true)
            #expect(!FileManager.default.fileExists(atPath: calls.path), "\((try? String(contentsOf: calls, encoding: .utf8)) ?? "")")
            #expect(try snapshot() == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
        }
    }

    #if os(macOS)
    /// A project: its schemes are read from its files (several are a question, never a guess), the destination is
    /// asked for; configured in the file, the plan is ready and its command is the one typed.
    @Test(.enabled(if: available)) func aProjectWithSeveralSchemesOrConfiguredInTheFile() throws {
        let schemes = "App.xcodeproj/xcshareddata/xcschemes/"
        try withRepository(extra: [schemes + "App.xcscheme": "<Scheme/>\n", schemes + "AppUITests.xcscheme": "<Scheme/>\n",
                                   "App.xcodeproj/project.pbxproj": Self.pbxproj]) { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let ambiguous = try xcmutate(["plan", "--json", "--since", "HEAD"], in: directory)
            #expect(ambiguous.status == 3)
            let plan = try ambiguous.plan()
            #expect((plan["project"] as? [String: Any])?["kind"] as? String == "project")
            let questions = try #require(plan["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "scheme" && $0["choices"] as? [String] == ["App", "AppUITests"] }, "\(questions)")
            #expect(questions.contains { $0["kind"] as? String == "destination" })
            #expect(plan["mutants"] != nil, "the selection does not wait for the scheme")

            try write("run:\n  project: App.xcodeproj\n  scheme: App\n  destination: platform=macOS\n", "xcmutate.yml", in: directory)
            let configured = try xcmutate(["plan", "--json", "--since", "HEAD"], in: directory)
            #expect(configured.status == 0, "\(configured.stdout)\(configured.stderr)")
            #expect((try configured.plan()["run"] as? [String: Any])?["arguments"] as? [String] == ["xcmutate", "run", "--since", "HEAD"])
            // A hand-written file: the selection is still offered
            let configuredPlan = try configured.plan()
            #expect(((configuredPlan["recommendations"] as? [[String: Any]]) ?? []).contains { $0["option"] as? String == "--select-tests reach" }, "\(configuredPlan)")
            // A profile that init wrote without selectTests: init left it out on purpose, so plan does not offer it
            // again and points to the file's reason (#482); without --profile, or with selectTests in the profile, it
            // does not say so
            try write("# Written by xcmutate init 0.0.0. Each choice has its reason above it.\nrun:\n  project: App.xcodeproj\n  scheme: App\n  destination: platform=macOS\nprofiles:\n  pr:\n    sharedProcess: auto\n  nightly:\n    selectTests: reach\n", "xcmutate.yml", in: directory)
            func lists(_ arguments: [String]) throws -> (recommended: Bool, deferred: Bool) {
                let plan = try xcmutate(["plan", "--json", "--since", "HEAD"] + arguments, in: directory).plan()
                return (((plan["recommendations"] as? [[String: Any]]) ?? []).contains { $0["option"] as? String == "--select-tests reach" },
                        ((plan["deferred"] as? [[String: Any]]) ?? []).contains { $0["setting"] as? String == "--select-tests" })
            }
            let pr = try lists(["--profile", "pr"])
            #expect(!pr.recommended && pr.deferred)
            let nightly = try lists(["--profile", "nightly"])
            #expect(!nightly.recommended && !nightly.deferred)
            let none = try lists([])
            #expect(none.recommended && !none.deferred)
            try write("run:\n  project: App.xcodeproj\n  scheme: App\n  destination: platform=macOS\n", "xcmutate.yml", in: directory)

            // A workspace that does not exist, and that no --prepare would make
            let missing = try xcmutate(["plan", "--json", "--since", "HEAD", "--workspace", "Missing.xcworkspace", "--scheme", "App", "--destination", "platform=macOS"], in: directory)
            #expect(missing.status == 3, "\(missing.stdout)")

            // A project that git ignores is not in the run's copy: it needs --prepare
            try write("<Scheme/>", "Gen.xcodeproj/xcshareddata/xcschemes/Gen.xcscheme", in: directory)
            try write(Self.pbxproj, "Gen.xcodeproj/project.pbxproj", in: directory)
            try write("Gen.xcodeproj\n", ".gitignore", in: directory)
            let ignored = try xcmutate(["plan", "--json", "--since", "HEAD", "--project", "Gen.xcodeproj", "--destination", "platform=macOS"], in: directory)
            #expect(ignored.status == 3, "\(ignored.stdout)")
            #expect(try (ignored.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--prepare") == true } == true)
            let prepared = try xcmutate(["plan", "--json", "--since", "HEAD", "--project", "Gen.xcodeproj", "--destination", "platform=macOS", "--prepare", "xcodegen generate"], in: directory)
            #expect(prepared.status == 0, "\(prepared.stdout)")
            // So is a member of a workspace that git ignores (CocoaPods' Pods)
            try write("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Workspace version = \"1.0\">\n<FileRef location = \"group:App.xcodeproj\"></FileRef>\n<FileRef location = \"group:Gen.xcodeproj\"></FileRef>\n</Workspace>\n",
                      "App.xcworkspace/contents.xcworkspacedata", in: directory)
            let member = try xcmutate(["plan", "--json", "--since", "HEAD", "--workspace", "App.xcworkspace", "--scheme", "App", "--destination", "platform=macOS"], in: directory)
            #expect(member.status == 3, "\(member.stdout)")
            #expect(try (member.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("which the workspace App.xcworkspace refers to") == true } == true)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("App.xcworkspace"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent(".gitignore"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent("Gen.xcodeproj"))

            // One scheme in the files is taken, and said
            try FileManager.default.removeItem(at: directory.appendingPathComponent(schemes + "AppUITests.xcscheme"))
            try FileManager.default.removeItem(at: directory.appendingPathComponent("xcmutate.yml"))
            let one = try xcmutate(["plan", "--json", "--since", "HEAD", "--destination", "platform=macOS"], in: directory).plan()
            #expect(one["status"] as? String == "ready", "\(one)")
            #expect(((one["recommendations"] as? [[String: Any]]) ?? []).contains { $0["option"] as? String == "--select-tests reach" }, "\(one)")
            #expect((one["run"] as? [String: Any])?["arguments"] as? [String]
                    == ["xcmutate", "run", "--project", "App.xcodeproj", "--scheme", "App", "--since", "HEAD", "--destination", "platform=macOS"])
        }
    }
    #endif

    /// The settings say what the parser of run takes from `--shared-process off` (two arguments); options that run
    /// refuses, and an accepted file that it cannot read, are questions, not "nothing to run" or "ready".
    @Test(.enabled(if: available)) func optionsAreReportedAsRunTakesThem() throws {
        try withRepository { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let swiftpm = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm"]
            for (form, value) in [(["--shared-process", "off"], "off"), (["--shared-process=auto"], "auto"), (["--shared-process"], "on")] {
                let settings = try #require(try xcmutate(["plan", "--json"] + swiftpm + form, in: directory).plan()["settings"] as? [[String: String]])
                #expect(settings.contains { $0["option"] == "--shared-process" && $0["value"] == value }, "\(form): \(settings)")
            }
            // Also while the scheme and the destination are still asked for
            let open = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--max-mutants", "0"], in: directory)
            #expect(open.status == 3, "\(open.stdout)")
            #expect(try (open.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--max-mutants takes a number of 1 or more") == true } == true)
            let shard = try xcmutate(["plan", "--json", "--shard", "5/3"] + swiftpm, in: directory)
            #expect(shard.status == 3, "\(shard.stdout)")
            let zero = try xcmutate(["plan", "--json", "--max-mutants", "0"] + swiftpm, in: directory)
            #expect(zero.status == 3, "\(zero.stdout)")
            #expect(try (zero.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("--max-mutants takes a number of 1 or more") == true } == true)

            // A share of --shard without mutants is run all the same (merge needs every share's report)
            let shares = try (1...4).map { try xcmutate(["plan", "--json", "--shard", "\($0)/4"] + swiftpm, in: directory).plan() }
            #expect(shares.allSatisfy { $0["status"] as? String == "ready" }, "\(shares.map { $0["status"] ?? "" })")
            #expect(shares.compactMap { ($0["mutants"] as? [String: Any])?["selected"] as? Int }.reduce(0, +)
                    == (shares.first?["mutants"] as? [String: Any])?["candidates"] as? Int)

            // Paths that the run would refuse, files it reads before it starts, and what plan does not cover
            for extra in [["--root", "Sources", "--package", "Nope"], ["--baseline-report", "missing.json"], ["--resume"],
                          ["--work-dir", "Sources"]] {
                var arguments = ["plan", "--json", "--since", "HEAD", "--runner", "swiftpm"] + extra
                if !extra.contains("--package") { arguments += ["--package", "."] }
                let refused = try xcmutate(arguments, in: directory)
                #expect(refused.status == 3, "\(extra): \(refused.stdout)")
                #expect(try refused.plan()["run"] == nil)
            }
            // A work directory that holds a file git tracks, as run refuses it (#651)
            try write("tracked\n", ".build/tracked-work/README", in: directory)
            _ = try Subprocess.capture(["git", "-C", directory.path, "add", "-f", ".build/tracked-work/README"], interruptedBy: nil)
            let tracked = try xcmutate(["plan", "--json", "--work-dir", ".build/tracked-work"] + swiftpm, in: directory)
            #expect(tracked.status == 3, "\(tracked.stdout)")
            #expect(try (tracked.plan()["questions"] as? [[String: Any]])?.contains { ($0["question"] as? String)?.contains("git tracks files inside the directory") == true } == true)
            _ = try Subprocess.capture(["git", "-C", directory.path, "rm", "-q", "--cached", ".build/tracked-work/README"], interruptedBy: nil)

            // A changed file that cannot be mutated is a question, not "nothing to run"
            try write("func broken( {\n", "Sources/Lib/Broken.swift", in: directory)
            let broken = try xcmutate(["plan", "--json", "Sources/Lib/Broken.swift", "--package", ".", "--runner", "swiftpm"], in: directory)
            #expect(broken.status == 3, "\(broken.stdout)")
            #expect(try (broken.plan()["questions"] as? [[String: Any]])?.contains { $0["kind"] as? String == "files" } == true)
            try FileManager.default.removeItem(at: directory.appendingPathComponent("Sources/Lib/Broken.swift"))

            try write("{ not json", AcceptedFile.defaultName, in: directory)
            let accepted = try xcmutate(["plan", "--json"] + swiftpm, in: directory)
            #expect(accepted.status == 3, "\(accepted.stdout)")
            #expect(try accepted.plan()["run"] == nil)
        }
    }

    /// The estimate (#417): from a comparable report given with --timing-report, with the time limit compared and a
    /// warning when the fixed costs alone reach it; text and JSON say the same; the run's command is the one without
    /// --timing-report, and a report that does not fit is refused with the reason while the plan stays ready.
    @Test(.enabled(if: available)) func theEstimateComesFromAComparableReportAndNeverChangesTheRun() throws {
        try withRepository { directory in
            try append(Self.added + "func many(_ a: Int, _ b: Int) -> Int {\n    return a + b * 2 - 1\n}\n", to: "Sources/Lib/A.swift", in: directory)
            let root = directory.resolvingSymlinksInPath().path
            let report = directory.deletingLastPathComponent().appendingPathComponent("last.json")
            try RunTimeEstimateTests.report(root: root).write(to: report)
            // One process per mutant, as the report's run: --shared-process auto would choose from the number of mutants
            let typed = ["--since", "HEAD", "--package", ".", "--runner", "swiftpm", "--shared-process", "off", "--time-limit", "2m"]
            let result = try xcmutate(["plan", "--json"] + typed + ["--timing-report", report.path], in: directory)
            #expect(result.status == 0, "\(result.stdout)\(result.stderr)")
            let plan = try result.plan()
            let estimate = try #require(plan["estimate"] as? [String: Any])
            #expect(estimate["source"] as? String == "report" && estimate["rejected"] == nil)
            #expect(estimate["afterBuild"] as? Bool == false && estimate["lowSeconds"] as? Double != nil)
            let budget = try #require(estimate["budget"] as? [String: Any])
            #expect(budget["verdict"] as? String == "fixedCostsExceed" && budget["fixedSeconds"] as? Double == 160 && budget["beforeMutantsSeconds"] as? Double == 130)
            #expect((plan["warnings"] as? [String])?.contains { $0.hasPrefix("--time-limit 2m: what the run spends before its first mutant (estimated 2 min) reaches the limit") } == true)
            // The estimate never changes the run
            let run = try #require(plan["run"] as? [String: Any])
            #expect(run["arguments"] as? [String] == ["xcmutate", "run"] + typed)
            let without = try xcmutate(["plan", "--json"] + typed, in: directory).plan()
            #expect((without["run"] as? [String: Any])?["arguments"] as? [String] == run["arguments"] as? [String])
            // The guide measured on macOS only: on Linux there is no estimate without a report
            #if os(macOS)
            let guideSource = "guide"
            #else
            let guideSource = "none"
            #endif
            #expect((without["estimate"] as? [String: Any])?["source"] as? String == guideSource)
            // The text says what the JSON says
            let text = try xcmutate(["plan"] + typed + ["--timing-report=\(report.path)"], in: directory).stdout
            let low = try #require(estimate["lowSeconds"] as? Double)
            let high = try #require(estimate["highSeconds"] as? Double)
            let range = RunTimeEstimate.duration(low) == RunTimeEstimate.duration(high) ? "about \(RunTimeEstimate.duration(low))"
                : "\(RunTimeEstimate.duration(low)) to \(RunTimeEstimate.duration(high))"
            #expect(text.contains("Estimate: \(range) (from the report \(report.path)"), "\(text)")
            #expect(text.contains("Time limit 2m: what comes before the first mutant (2 min"), "\(text)")
            // Over the limit: a bounded command with --max-mutants right after run, never after a `--` of the typed files
            let files = ["--", "Sources/Lib/A.swift"]
            let over = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm", "--shared-process", "off", "--time-limit", "180", "--timing-report", report.path] + files, in: directory).plan()
            let selected = try #require((over["mutants"] as? [String: Any])?["selected"] as? Int)
            try #require(selected >= 2, "\(over)")
            let bounded = try #require(((over["estimate"] as? [String: Any])?["budget"] as? [String: Any])?["bounded"] as? [String: Any])
            #expect(bounded["maxMutants"] as? Int == 1 && bounded["leftOut"] as? Int == selected - 1)
            let boundedArguments = try #require(bounded["arguments"] as? [String])
            #expect(boundedArguments.prefix(4) == ["xcmutate", "run", "--max-mutants", "1"] && boundedArguments.suffix(2) == files[...], "\(boundedArguments)")
            // A report of another runner: refused with the reason, and the plan stays ready with the guide's range
            try RunTimeEstimateTests.report(runner: "xcodebuild", root: root).write(to: report)
            let refused = try xcmutate(["plan", "--json"] + typed + ["--timing-report", report.path], in: directory)
            #expect(refused.status == 0)
            let refusedPlan = try refused.plan()
            let other = try #require(refusedPlan["estimate"] as? [String: Any])
            #expect(other["rejected"] as? String == "it ran with --runner xcodebuild, and the planned run with swiftpm" && other["source"] as? String == guideSource)
            // A container is compared as typed, relative to the directory of the command, as the report records it
            try RunTimeEstimateTests.report(root: root) { object in
                object["reproduction"] = ["mutantArguments": [String](), "projectArguments": ["--package", "../.", "--runner", "swiftpm"], "directory": "Sources"]
            }.write(to: report)
            let fromBelow = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", "../.", "--runner", "swiftpm", "--shared-process", "off", "--timing-report", report.path],
                                         in: directory.appendingPathComponent("Sources")).plan()
            #expect((fromBelow["estimate"] as? [String: Any])?["source"] as? String == "report", "\(fromBelow["estimate"] ?? "")")
            // A file that is not there: refused, not a failure of the plan
            let missing = try xcmutate(["plan", "--json"] + typed + ["--timing-report", "nowhere.json"], in: directory)
            let missingEstimate = try missing.plan()["estimate"] as? [String: Any]
            #expect(missing.status == 0 && missingEstimate?["rejected"] as? String == "it cannot be read")
        }
    }

    static let pbxproj = "// !$*UTF8*$!\n{\n\tobjects = {\n\t};\n}\n"

    /// The fields of the JSON that a program may rely on (planVersion 1).
    @Test(.enabled(if: available)) func theJSONHasTheFieldsOfItsVersion() throws {
        try withRepository { directory in
            try append(Self.added, to: "Sources/Lib/A.swift", in: directory)
            let plan = try xcmutate(["plan", "--json", "--since", "HEAD", "--package", ".", "--runner", "swiftpm"], in: directory).plan()
            for field in ["planVersion", "tool", "status", "summary", "workingDirectory", "root", "project", "base", "files", "mutants",
                          "settings", "recommendations", "deferred", "questions", "warnings", "run"] {
                #expect(plan[field] != nil, "\(field)")
            }
            #expect(Set(((plan["project"] as? [String: Any]) ?? [:]).keys) == ["kind", "path", "runner", "runnerSource"])
            #expect(Set(((plan["mutants"] as? [String: Any]) ?? [:]).keys).isSuperset(of: ["candidates", "selected", "ignored", "accepted", "selectedKeys", "countedBefore"]))
            #expect(Set(((plan["run"] as? [String: Any]) ?? [:]).keys) == ["arguments", "commandLine"])
        }
    }
}
