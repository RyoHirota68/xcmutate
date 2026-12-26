import ArgumentParser
import Foundation
import MutatorRunner
@testable import xcmutate
import Testing

/// What a command line may say, decided by the commands' `validate()` in Sources/xcmutate: parsed in this process, so
/// that self-mutation reaches that code (#438). CommandLineTests runs the built executable for what only a whole run
/// shows (the exit status, what --since selects), and self-mutation.sh leaves it out.
@Suite struct CommandValidationTests {
    /// The message of the usage error that parsing `arguments` ends with, or nil when they parse.
    func refusal(_ arguments: [String]) -> String? {
        do {
            // As the executable parses them: `--shared-process auto|off` rewritten first (without the config file)
            _ = try XCMutate.parseAsRoot(XCMutate.rewrittenArguments(arguments))
            return nil
        } catch {
            return XCMutate.message(for: error)
        }
    }

    /// ArgumentParser has no flag with an optional value: `--shared-process auto` and `off` become flags of their own.
    @Test func sharedProcessModesAreRewrittenToFlags() {
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process", "auto"]) == ["run", "--shared-process-auto"])
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process", "off", "x"]) == ["run", "--shared-process-off", "x"])
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process=auto"]) == ["run", "--shared-process-auto"])
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process=off"]) == ["run", "--shared-process-off"])
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process", "A.swift"]) == ["run", "--shared-process", "A.swift"])
        #expect(XCMutate.rewrittenArguments(["run", "--shared-process"]) == ["run", "--shared-process"])
        // After `--`, nothing is rewritten
        #expect(XCMutate.rewrittenArguments(["run", "--", "--shared-process", "off"]) == ["run", "--", "--shared-process", "off"])
    }

    @Test func agentGuideTakesUserAndForceOnlyWithATarget() {
        #expect(refusal(["agent-guide"]) == nil)
        #expect(refusal(["agent-guide", "--user"])?.contains("--user needs a target") == true)
        #expect(refusal(["agent-guide", "--install", "--user"])?.contains("--user needs a target") == true)
        #expect(refusal(["agent-guide", "--install-for", "claude", "--user"]) == nil)
        #expect(refusal(["agent-guide", "--force"])?.contains("--force belongs to --install") == true)
        #expect(refusal(["agent-guide", "--install", "--force"]) == nil)
        #expect(refusal(["agent-guide", "--install-for", "codex", "--force"]) == nil)
    }

    @Test func instrumentTakesOneOutputAndFiles() {
        #expect(refusal(["instrument", "--in-place", "A.swift"]) == nil)
        #expect(refusal(["instrument", "--output-dir", "out", "A.swift"]) == nil)
        #expect(refusal(["instrument", "A.swift"])?.contains("exactly one of --in-place or --output-dir") == true)
        #expect(refusal(["instrument", "--in-place", "--output-dir", "out", "A.swift"])?
            .contains("exactly one of --in-place or --output-dir") == true)
        #expect(refusal(["instrument", "--in-place"])?.contains("Missing expected argument") == true)
    }

    @Test func mergeTakesReportsAndAPercentage() {
        #expect(refusal(["merge", "a.json"]) == nil)
        // (ArgumentParser asks for the reports before validate() does)
        #expect(refusal(["merge"])?.contains("Missing expected argument") == true)
        for given in ["0", "100", "50"] { #expect(refusal(["merge", "a.json", "--fail-under", given]) == nil, "\(given)") }
        for given in ["-1", "101"] {
            #expect(refusal(["merge", "a.json", "--fail-under=\(given)"])?.contains("between 0 and 100") == true, "\(given)")
        }
    }

    @Test func cleanTakesAtMostOneScope() {
        #expect(refusal(["clean"]) == nil)
        for one in [["--all"], ["--orphans"], ["--work-dir", "w"], ["--root", "r"]] {
            #expect(refusal(["clean"] + one) == nil, "\(one)")
        }
        for two in [["--all", "--orphans"], ["--all", "--root", "r"], ["--orphans", "--work-dir", "w"],
                    ["--work-dir", "w", "--root", "r"]] {
            #expect(refusal(["clean"] + two)?.contains("at most one of") == true, "\(two)")
        }
    }

    /// The rules of `run` that tie its options together.
    @Test func runTiesItsOptionsTogether() {
        let package = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        #expect(refusal(package) == nil)
        #expect(refusal(["run", "--scheme", "S", "--destination", "platform=macOS"])?.contains("exactly one of --package") == true)
        #expect(refusal(package + ["--project", "A.xcodeproj"])?.contains("exactly one of --package") == true)
        #expect(refusal(["run", "--package", ".", "--destination", "platform=macOS"])?.contains("--package needs --scheme") == true)
        #expect(refusal(["run", "--project", "A.xcodeproj", "--destination", "platform=macOS"])?
            .contains("--project and --workspace need --scheme") == true)
        #expect(refusal(["run", "--package", ".", "--scheme", "S"])?.contains("--destination") == true)
        #expect(refusal(package + ["--workers", "0"])?.contains("1 or more") == true)
        #expect(refusal(package + ["--workers", "1"]) == nil)
        #expect(refusal(package + ["--destination", "id=A", "--workers", "1"])?.contains("smaller than the number") == true)
        #expect(refusal(package + ["--destination", "id=A", "--workers", "2"]) == nil)
        #expect(refusal(package + ["--runner", "swiftpm", "--destination", "id=A"])?.contains("runs the tests on this Mac") == true)
        // With --runner swiftpm, only this Mac: not a simulator, not Mac Catalyst
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=macOS"]) == nil)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=iOS Simulator,name=iPhone 16"])?
            .contains("runs the tests on this Mac") == true)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=macOS,variant=Mac Catalyst"])?
            .contains("runs the tests on this Mac") == true)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm"]) == nil)
        #expect(refusal(["run", "--project", "A.xcodeproj", "--scheme", "S", "--runner", "swiftpm"])?
            .contains("--runner swiftpm needs --package") == true)
        #expect(refusal(package + ["--runner", "swiftpm", "--select-tests", "auto"])?.contains("does not support") == true)
        #expect(refusal(package + ["--no-killer-suites-first"])?.contains("needs --select-tests reach") == true)
        #expect(refusal(package + ["--select-tests", "reach", "--no-killer-suites-first"]) == nil)
    }

    /// A destination without `=` is macOS or a simulator's UDID (#448); anything else stops `run` and `init` before
    /// they build, with the forms that work.
    @Test func aDestinationWithoutEqualsSignsIsMacOSOrAUDID() {
        let run = ["run", "--package", ".", "--scheme", "S"]
        let initCommand = ["init", "--project", "A.xcodeproj", "--scheme", "S"]
        for command in [run, initCommand] {
            for given in ["macOS", "AAAAAAAA-0000-0000-0000-0000000000AB", "platform=macOS"] {
                #expect(refusal(command + ["--destination", given]) == nil, "\(command[0]) \(given)")
            }
            for given in ["Phone A", "iOS"] {
                #expect(refusal(command + ["--destination", given])?
                    .contains("without `=`, only macOS and a simulator's UDID are understood") == true, "\(command[0]) \(given)")
            }
        }
        #expect(refusal(run + ["--destination", "macOS", "--destination", "Phone A"])?.contains("--destination Phone A") == true)
    }

    /// Each further rule of `run`, given once so that it refuses and once so that it does not: with these tests in the
    /// test process, self-mutation reaches every line of `Run.validate()`, where it found nothing before (#438).
    @Test(arguments: [
        // Shared processes and what needs them
        (["--shared-process", "off", "--shared-process"], "Give one of --shared-process"),
        (["--shared-process", "off", "--trust-shared-survivors"], "--trust-shared-survivors needs"),
        (["--shared-process", "off", "--no-direct-launch"], "--no-direct-launch needs"),
        (["--shared-process", "--launch-directly"], "--launch-directly is for runs without shared processes"),
        (["--shared-process", "off", "--launch-directly", "--runner", "swiftpm"], "--launch-directly needs xcodebuild"),
        (["--shared-process", "off", "--no-stop-at-first-failure"], "--no-stop-at-first-failure needs"),
        (["--no-narrow-gate"], "--no-narrow-gate needs"),
        (["--shared-process", "off", "--select-tests", "reach", "--no-narrow-gate"], "--no-narrow-gate needs"),
        (["--recheck-survivors"], "--recheck-survivors needs --select-tests reach"),
        // --launch-directly alone leaves shared processes out, and the message says so
        (["--launch-directly", "--trust-shared-survivors"], "which --launch-directly leaves out"),
        // Reports
        (["--reporter", "nothing"], "Unknown reporter: nothing"),
        (["--report", "json"], "--report takes <format>:<path>"),
        (["--report", "nothing:a"], "Unknown report format: nothing"),
        (["--report", "json:"], "the path is empty"),
        (["--report", "json:-", "--report", "markdown:-"], "can go to stdout"),
        // Test selection by an impact map
        (["--select-tests", "impact"], "--select-tests impact needs --impact-map"),
        (["--impact-map", "m.json"], "--impact-map needs --select-tests impact"),
        (["--select-tests", "impact", "--impact-map", "m.json", "--only-testing", "T"], "--select-tests impact chooses the tests itself"),
        (["--write-impact-map", "m.json"], "--write-impact-map needs --select-tests reach"),
        // Gates, limits and shards
        (["--stop-when-gate-decided"], "--stop-when-gate-decided needs a gate"),
        (["--fail-under=101"], "between 0 and 100"),
        (["--fail-under=-1"], "between 0 and 100"),
        (["--max-mutants", "0"], "--max-mutants takes a number of 1 or more"),
        (["--shard", "3/2"], "--shard takes k/n"),
        (["--shard", "1/2", "--fail-on-survived"], "--shard takes no gate"),
        (["--shard", "1/2", "--fail-under", "50"], "--shard takes no gate"),
        (["--shard", "1/2", "--baseline-report", "b.json"], "--shard takes no gate"),
        (["--retry-unresolved", "r.json", "--max-mutants", "3"], "--retry-unresolved chooses the mutants itself"),
        (["--retry-unresolved", "r.json", "--shard", "1/2"], "--retry-unresolved chooses the mutants itself"),
        (["--retry-unresolved", "r.json", "--since", "main"], "--retry-unresolved chooses the mutants itself"),
        (["--clean-unused-after=-1"], "--clean-unused-after takes a number of days"),
        (["--time-limit", "soon"], "--time-limit takes a duration"),
    ] as [([String], String)])
    func runRefuses(_ options: [String], _ message: String) {
        let package = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        #expect(refusal(package + options)?.contains(message) == true, "\(options): \(refusal(package + options) ?? "accepted")")
    }

    @Test(arguments: [
        ["--shared-process"], ["--shared-process", "auto"], ["--shared-process", "off"],
        ["--shared-process", "--trust-shared-survivors"], ["--shared-process", "--no-direct-launch"],
        ["--shared-process", "off", "--launch-directly"], ["--shared-process", "--no-stop-at-first-failure"],
        ["--shared-process", "--select-tests", "reach", "--no-narrow-gate"], ["--select-tests", "reach", "--recheck-survivors"],
        ["--reporter", "json", "--report", "markdown:m.md"], ["--report", "json:-"], ["--json-output", "r.json"],
        ["--select-tests", "impact", "--impact-map", "m.json"], ["--select-tests", "reach", "--write-impact-map", "m.json"],
        ["--stop-when-gate-decided", "--fail-on-survived"], ["--stop-when-gate-decided", "--fail-under", "80"],
        ["--stop-when-gate-decided", "--baseline-report", "b.json"],
        ["--launch-directly"], ["--select-tests", "impact", "--impact-map", "m.json", "--no-killer-suites-first"],
        ["--fail-under", "0"], ["--fail-under", "100"], ["--max-mutants", "1"], ["--shard", "2/2"], ["--shard", "1/1"],
        ["--retry-unresolved", "r.json"], ["--clean-unused-after", "0"], ["--time-limit", "1h30m"], ["--time-limit", "90"],
    ] as [[String]])
    func runAccepts(_ options: [String]) {
        let package = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        #expect(refusal(package + options) == nil, "\(options): \(refusal(package + options) ?? "")")
    }

    // MARK: Files that two options name (#477)

    /// One file must not be an input and an output of a run, or two of its outputs: the progress file is emptied at
    /// the start, before the baseline report is read, and two reports at one path leave only the last one. Paths are
    /// compared with `./`, symbolic links and hard links resolved. Two inputs may share a file.
    @Test func filesThatTwoOptionsNameAreRefused() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-uses-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        /// The refusal of `validate()`, which refuses the conflicts of the progress file, or else that of the check of
        /// `run()` (and `plan`), which refuses the others once the progress file is open
        func conflict(_ arguments: [String]) throws -> String? {
            if let refused = refusal(base + arguments) { return refused }
            let run = try #require(try XCMutate.parseAsRoot(XCMutate.rewrittenArguments(base + arguments)) as? Run)
            do {
                try run.checkFileUses(rootURL: nil)
                return nil
            } catch {
                return XCMutate.message(for: error)
            }
        }
        func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
        let baseline = path("baseline.json")
        try Data("{}".utf8).write(to: URL(fileURLWithPath: baseline))
        try FileManager.default.createSymbolicLink(atPath: path("link.json"), withDestinationPath: baseline)
        try FileManager.default.linkItem(atPath: baseline, toPath: path("hard.json"))
        let dotted = directory.path + "/./baseline.json"
        let inputVsOutput = "the run would write over its input; give --progress-file another path"
        for alias in [baseline, dotted, path("link.json"), path("hard.json")] {
            let message = try conflict(["--baseline-report", baseline, "--progress-file", alias])
            #expect(message?.contains("--progress-file and --baseline-report name the same file") == true, "\(alias): \(message ?? "")")
            #expect(message?.contains(inputVsOutput) == true, "\(alias): \(message ?? "")")
        }
        // Two outputs: the history and a report, two formats, --json-output and a report, a report at the default path
        // of another (under --work-dir), the progress file appended to with --resume and the history
        let out = path("out.json")
        for (given, first, second) in [
            (["--history", out, "--report", "markdown:\(out)"], "--history", "--report markdown"),
            (["--report", "json:\(out)", "--report", "sarif:\(out)"], "--report json", "--report sarif"),
            (["--json-output", out, "--report", "html:\(out)"], "--report html", "--json-output"),
            (["--work-dir", path("work"), "--reporter", "json", "--report", "markdown:\(path("work/report/mutation.json"))"],
             "the json report of --reporter json", "--report markdown"),
            (["--resume", "--progress-file", out, "--history", out], "--history", "--progress-file"),
        ] {
            let message = try conflict(given)
            #expect(message?.contains("\(first) and \(second) name the same file") == true, "\(given): \(message ?? "")")
            #expect(message?.contains("only one of them would be left; give one of them another path") == true, "\(given): \(message ?? "")")
        }
        // validate() refuses only the progress file's conflicts: the others are left to the run, whose progress file
        // then ends with them
        #expect(refusal(base + ["--baseline-report", baseline, "--progress-file", baseline]) != nil)
        #expect(refusal(base + ["--history", out, "--report", "markdown:\(out)"]) == nil)
        // The earlier report of --retry-unresolved, as before: neither the progress file nor a report replaces it
        #expect(try conflict(["--retry-unresolved", baseline, "--progress-file", baseline])?
            .contains("--progress-file and --retry-unresolved name the same file") == true)
        #expect(try conflict(["--retry-unresolved", baseline, "--report", "json:\(dotted)"])?
            .contains("--report json and --retry-unresolved name the same file") == true)
        #expect(try conflict(["--retry-unresolved", baseline, "--write-impact-map", baseline, "--select-tests", "reach"])?
            .contains("--write-impact-map and --retry-unresolved name the same file") == true)
        // What may be: two inputs at one file, distinct outputs, several reports at their default paths, the history and
        // the progress file of a resumed run alone
        #expect(try conflict(["--baseline-report", baseline, "--retry-unresolved", path("link.json")]) == nil)
        // Not even a report that would refresh the baseline report at the end: an interrupted run would leave a report
        // of part of its mutants there, whose mutants without a result the next run takes as known gaps
        #expect(try conflict(["--baseline-report", baseline, "--report", "json:\(dotted)"])?
            .contains("--report json and --baseline-report name the same file") == true)
        #expect(try conflict(["--baseline-report", baseline, "--history", baseline])?
            .contains("--history and --baseline-report name the same file") == true)
        #expect(try conflict(["--baseline-report", baseline, "--progress-file", path("progress.jsonl"), "--history", path("history.jsonl"),
                                "--report", "json:\(out)", "--report", "sarif:\(path("out.sarif"))", "--reporter", "json", "--reporter", "markdown",
                                "--work-dir", path("work")]) == nil)
        #expect(try conflict(["--resume", "--progress-file", path("progress.jsonl"), "--history", path("history.jsonl")]) == nil)
        #expect(try conflict(["--report", "json:-"]) == nil)
        // Two reports of one format write the same bytes: --json-output and --report json, or a report at the default
        // path of its own format
        #expect(try conflict(["--reporter", "json", "--json-output", out, "--report", "json:\(out)"]) == nil)
        #expect(try conflict(["--work-dir", path("work"), "--reporter", "json", "--report", "json:\(path("work/report/mutation.json"))"]) == nil)
        // What is not a regular file replaces nothing: standard output and error, /dev/null
        #expect(try conflict(["--progress-file", "/dev/stderr", "--report", "json:/dev/stdout"]) == nil)
        #expect(try conflict(["--report", "json:/dev/null", "--report", "sarif:/dev/null", "--history", "/dev/null"]) == nil)
        // `..` after a symbolic link goes to the parent of its target, as the kernel resolves it; a link whose target
        // does not exist yet counts as its target; on a volume that ignores case, two spellings are one new file
        try FileManager.default.createDirectory(atPath: path("a/b"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: path("sub"), withDestinationPath: "a/b")
        #expect(try conflict(["--baseline-report", baseline, "--progress-file", path("sub/../baseline.json")]) == nil)
        #expect(try conflict(["--report", "json:\(path("sub/../x.json"))", "--report", "sarif:\(path("a/x.json"))"])?
            .contains("--report json and --report sarif name the same file") == true)
        // --history is opened through standardizedFileURL, which drops `..` by its text: checked as it is opened
        #expect(try conflict(["--history", path("sub/../h.md"), "--report", "markdown:\(path("h.md"))"])?
            .contains("--history and --report markdown name the same file") == true)
        try FileManager.default.createSymbolicLink(atPath: path("dangling.json"), withDestinationPath: "target.json")
        #expect(try conflict(["--report", "json:\(path("dangling.json"))", "--report", "sarif:\(path("target.json"))"])?
            .contains("--report json and --report sarif name the same file") == true)
        if FileUses.ignoresCase(directory.path) {
            #expect(try conflict(["--report", "json:\(path("new.json"))", "--report", "sarif:\(path("NEW.json"))"])?
                .contains("--report json and --report sarif name the same file") == true)
        } else {
            #expect(try conflict(["--report", "json:\(path("new.json"))", "--report", "sarif:\(path("NEW.json"))"]) == nil)
        }
    }

    /// Without --work-dir the run chooses its work directory after it opens the progress file: a progress file at a
    /// report's default path in a work directory of the tool is refused before it is opened (it would empty that
    /// report), and one elsewhere, or at the path of a report that the run does not write, is not.
    @Test func aProgressFileAtTheDefaultPathOfAReportIsRefused() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-uses-\(UUID().uuidString)")
        let work = directory.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work.appendingPathComponent("report"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = ["run", "--package", ".", "--scheme", "S", "--destination", "platform=macOS"]
        func check(_ arguments: [String]) throws -> String? {
            let run = try #require(try XCMutate.parseAsRoot(XCMutate.rewrittenArguments(base + arguments)) as? Run)
            do {
                // The test's directory stands for the cache root, whose children are the default work directories
                try run.checkProgressFileAgainstDefaultReports(cwd: directory, cacheRoot: directory)
                return nil
            } catch {
                return XCMutate.message(for: error)
            }
        }
        let progress = work.appendingPathComponent("report/mutation.json").path
        // Not a work directory of the tool yet
        #expect(try check(["--reporter", "json", "--progress-file", progress]) == nil)
        WorkDirectoryInfo.write(to: work, root: directory, repository: nil, interruptedBy: nil)
        let message = try check(["--reporter", "json", "--progress-file", progress])
        #expect(message?.contains("--progress-file and the json report of --reporter json (from default) may name the same file") == true, "\(message ?? "")")
        #expect(try check(["--reporter", "markdown", "--progress-file", progress]) == nil)
        // Another spelling of the same file, on a volume that ignores case
        if FileUses.ignoresCase(directory.path) {
            #expect(try check(["--reporter", "json", "--progress-file", work.appendingPathComponent("Report/Mutation.json").path])?
                .contains("may name the same file") == true)
        }
        #expect(try check(["--reporter", "json", "--progress-file", work.appendingPathComponent("progress.jsonl").path]) == nil)
        // An existing file elsewhere that is a hard link to the report: found through the default work directories
        try Data("{}".utf8).write(to: URL(fileURLWithPath: progress))
        let linked = directory.appendingPathComponent("linked.jsonl").path
        try FileManager.default.linkItem(atPath: progress, toPath: linked)
        #expect(try check(["--reporter", "json", "--progress-file", linked])?.contains("may name the same file") == true)
        // With --work-dir, the reports at their default paths are checked with the other files
        #expect(try check(["--reporter", "json", "--progress-file", progress, "--work-dir", directory.appendingPathComponent("other").path]) == nil)
    }

}
