import Foundation
import Testing

/// scripts/checks-for-change.py lists the checks that CONTRIBUTING.md asks for a change. Its rules must stay those of
/// the table "What to run for which change": a row without a rule, or a script that a row names and its rule does
/// not run, fails here.
@Suite struct ChecksForChangeTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/checks-for-change.py").path

    static func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments))
    }

    @Test func everyRowOfTheTableHasARule() throws {
        let result = try Self.run(["--check-table"])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("rows of CONTRIBUTING.md, each with its rule"))
    }

    /// Every check that the script can ask for is one that scripts/run-checks.py (and so checks.yml) can run.
    @Test func runChecksKnowsTheSameChecks() throws {
        let selected = try Self.run(["--list"])
        let runnable = try #require(runProcess("/usr/bin/python3",
                                               [repositoryRoot.appendingPathComponent("scripts/run-checks.py").path, "--list"]))
        #expect(selected.status == 0 && runnable.status == 0)
        let a = Set(selected.output.split(whereSeparator: \.isWhitespace).map(String.init))
        let b = Set(runnable.output.split(whereSeparator: \.isWhitespace).map(String.init))
        #expect(a.count > 15)
        #expect(a == b, "only in checks-for-change.py: \(a.subtracting(b).sorted()); only in run-checks.py: \(b.subtracting(a).sorted())")
    }

    @Test(arguments: [
        (["docs/usage.md"], ""),
        // Files that can change neither a verdict nor what a run does: self-mutation of their lines, and unit tests (CI)
        (["Sources/MutatorRunner/Reporters.swift"], "self-mutation"),
        (["Tests/MutatorCoreTests/OperatorTests.swift"], ""),
        (["scripts/run-checks.py"], "self-mutation"),
        (["CHANGELOG.md", ".github/workflows/ci.yml"], ""),
        (["Sources/MutatorRunner/Reuse.swift"], "self-mutation reuse"),
        (["Sources/MutatorRunner/ProjectSetup.swift"], "self-mutation init init-fixture"),
        (["Fixtures/SampleApp/SampleApp/Cases.swift"], "fixture"),
        (["Sources/MutatorRunner/RunSession.swift"], "fixture self-mutation"),
        (["Sources/MutatorRunner/Progress.swift"], "fixture self-mutation"),
        (["scripts/compare-reports.py"], "fixture-units fixture-units-shared compare-reports reuse"),
        (["scripts/temp-simulator.sh"], "fixture"),
        (["Sources/xcmutate/XCMutate.swift"], "fixture self-mutation"),
        (["Package.resolved"], "fixture release"),
        // The checks that take hours run before the release, not for a pull request; self-mutation of the changed lines
        // runs for the pull request
        (["Sources/MutatorCore/StableKey.swift"], "fixture self-mutation"),
        (["Sources/MutatorRunner/Judgement.swift"], "fixture self-mutation"),
        (["Sources/MutatorCore/Instrumenter.swift"], "fixture self-mutation"),
        (["Sources/MutatorRunner/SharedProcess.swift"], "fixture fixture-units fixture-units-shared fixture-unit-order self-mutation compare-reports"),
        (["Sources/MutatorCore/Resources/notes.txt"], ""),
        // Generated texts and the version: literals without a mutant
        (["Sources/MutatorRunner/ToolInfo.swift", "Sources/MutatorRunner/AgentGuideText.swift",
          "Sources/MutatorRunner/AgentSkillText.swift"], ""),
        // ... unless their own script or fixture changed
        (["scripts/verify-generated-programs.sh"], "generated-programs"),
        (["scripts/fuzz/corpus_check.py"], "public-corpus"),
        (["scripts/self-mutation.sh"], "self-mutation"),
        (["scripts/self-mutation-record.py"], "self-mutation"),
        (["Fixtures/muter/README.md"], "muter muter-shared compare-reports"),
        (["scripts/verify-muter-fixtures.sh"], "muter muter-shared compare-reports"),
        (["Fixtures/SampleApp/expected.json"], "fixture fixture-one-process compare-reports"),
        (["Fixtures/SampleApp/SampleApp.xctestplan"], "fixture fixture-one-process fixture-units fixture-units-shared fixture-unit-order compare-reports"),
        (["changelog.d/210.md", "scripts/collect-changelog.py"], ""),
        (["action.yml"], "action"),
        (["scripts/check-agent-report.py"], "agent-report"),
        (["packaging/xcmutate.rb"], "release"),
    ])
    func theChecksOfAChange(files: [String], expected: String) throws {
        let result = try Self.run(["--names", "--files"] + files)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == expected, "\(files)")
    }

    /// The checks that take hours are listed for the release, not to run for the pull request; --release-names
    /// prints what the release runs.
    @Test func theChecksThatTakeHoursAreListedForTheRelease() throws {
        let result = try Self.run(["--files", "Sources/MutatorRunner/Judgement.swift", "Sources/MutatorCore/Instrumenter.swift",
                                   "Sources/MutatorRunner/SharedProcess.swift"])
        #expect(result.status == 0, "\(result.output)")
        let parts = result.output.components(separatedBy: "The release runs these on its commit")
        try #require(parts.count == 2, "\(result.output)")
        let release = parts[1].components(separatedBy: "\n\n")[0]
        for name in ["muter", "muter-shared", "fixture-one-process", "generated-programs", "public-corpus"] {
            #expect(release.contains("  \(name) "), "\(name): \(result.output)")
            #expect(!parts[0].contains("  \(name) "), "\(name): \(result.output)")
        }
        // Self-mutation runs on the lines of the pull request; the release looks for those runs instead of running it
        #expect(!release.contains("  self-mutation "), "\(result.output)")
        #expect(parts[0].contains("  self-mutation          scripts/self-mutation.sh, as scripts/run-checks.py self-mutation"),
                "\(result.output)")
        let names = try Self.run(["--release-names"])
        #expect(names.output.trimmingCharacters(in: .whitespacesAndNewlines)
                == "fixture fixture-one-process generated-programs public-corpus muter muter-shared compare-reports")
    }

    /// The regressions run on GitHub by hand before the merge of a change to what decides a verdict, and only then.
    @Test(arguments: [
        ("Sources/MutatorRunner/Judgement.swift", true),
        ("Sources/MutatorCore/Instrumenter.swift", true),
        ("Fixtures/Regression/StateLeak/expected.json", true),
        ("scripts/verify-regressions.sh", true),
        ("scripts/regression-batches.py", true),
        ("Package.resolved", true),
        ("Sources/MutatorRunner/AgentGuideText.swift", false),
        ("Sources/MutatorRunner/ToolInfo.swift", false),
        ("Sources/xcmutate/XCMutate.swift", true),
        ("Tests/MutatorCoreTests/StableKeyTests.swift", false),
        ("docs/usage.md", false),
    ])
    func regressionsBeforeTheMerge(file: String, needed: Bool) throws {
        let result = try Self.run(["--files", file])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("must pass before the merge") == needed, "\(result.output)")
        #expect(result.output.contains("gh workflow run regressions.yml --ref") == needed, "\(file)")
    }

    /// --json holds the same selection as the text: every group, with the names under each heading of the text in
    /// the same order, the command and reasons of each check, and the notes; --names is its group "run".
    @Test(arguments: [
        ["docs/usage.md"],
        ["Sources/MutatorRunner/Reporters.swift"],
        ["Sources/MutatorRunner/Judgement.swift", "Sources/MutatorRunner/SharedProcess.swift"],
        ["scripts/run-checks.py", "action.yml", "examples/ci.sh"],
        ["Fixtures/muter/README.md", "Package.resolved"],
    ])
    func theJSONMatchesTheText(files: [String]) throws {
        let text = try Self.run(["--files"] + files)
        let json = try Self.run(["--json", "--files"] + files)
        let names = try Self.run(["--names", "--files"] + files)
        #expect(text.status == 0 && json.status == 0 && names.status == 0, "\(text.output)\(json.output)")
        let selection = try #require(try JSONSerialization.jsonObject(with: Data(json.output.utf8)) as? [String: Any])
        #expect(selection["schema"] as? Int == 1)
        #expect(selection["files"] as? [String] == files)
        let groups = try #require(selection["groups"] as? [String: [[String: Any]]])
        #expect(Set(groups.keys) == ["ci", "run", "merge", "release", "manual"])
        let headings = ["ci": "CI runs these on the pull request:", "run": "Run these:",
                        "merge": "Start these on GitHub by hand", "release": "The release runs these on its commit",
                        "manual": "These need something outside this repository:"]
        let blocks = text.output.components(separatedBy: "\n\n")
        for (kind, heading) in headings {
            let entries = groups[kind] ?? []
            let block = blocks.first { $0.hasPrefix(heading) }
            #expect((block != nil) == !entries.isEmpty, "\(kind): \(text.output)")
            let listed = (block ?? "").split(separator: "\n").dropFirst().compactMap { line -> String? in
                line.hasPrefix("  ") && !line.hasPrefix("   ") ? String(line.split(separator: " ")[0]) : nil
            }
            #expect(listed == entries.compactMap { $0["name"] as? String }, "\(kind): \(text.output)")
            for entry in entries {
                let name = try #require(entry["name"] as? String)
                let command = try #require(entry["command"] as? String)
                let reasons = try #require(entry["reasons"] as? [String])
                #expect(block?.contains("  \(name.padding(toLength: 22, withPad: " ", startingAt: 0)) \(command)") == true,
                        "\(name): \(text.output)")
                #expect(block?.contains("because of \(reasons[0])") == true, "\(name): \(text.output)")
            }
        }
        let run = (groups["run"] ?? []).compactMap { $0["name"] as? String }.joined(separator: " ")
        #expect(names.output.trimmingCharacters(in: .whitespacesAndNewlines) == run)
        let warnings = try #require(selection["warnings"] as? [[String: Any]])
        for warning in warnings {
            let message = try #require(warning["message"] as? String)
            #expect(text.output.contains(message), "\(message)")
        }
        #expect(text.output.contains("Only the general row") == warnings.contains { $0["kind"] as? String == "general-row-only" })
    }

    /// A file under Sources/ that only the general row and the row of the regressions match still gets the note
    /// that sends the author to the narrower rows.
    @Test func theNoteForTheGeneralRowStays() throws {
        let result = try Self.run(["--files", "Sources/MutatorRunner/Reporters.swift"])
        #expect(result.output.contains("Only the general row of the table matched these files"), "\(result.output)")
    }

    static func runOnDiff(_ diff: String, names: Bool = false) throws -> (status: Int32, output: String) {
        let file = Scratch.unique("checks-for-change", suffix: ".diff")
        try diff.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        return try run((names ? ["--names"] : []) + ["--diff-file", file.path])
    }

    static func diff(_ path: String, removed: [String], added: [String]) -> String {
        (["diff --git a/\(path) b/\(path)", "--- a/\(path)", "+++ b/\(path)", "@@ -10,\(removed.count) +10,\(added.count) @@"]
            + removed.map { "-" + $0 } + added.map { "+" + $0 }).joined(separator: "\n") + "\n"
    }

    /// A change of comments and of the text of help and progress lines only, in a file that decides a verdict,
    /// gets no long check, no regressions and no check by the words of comments.
    @Test func aChangeOfCommentsAndShownTextOnlyGetsNoLongCheck() throws {
        let diff = Self.diff("Sources/MutatorRunner/MutantExecutor.swift",
                             removed: [#"        progress("the baseline ran \(count) tests") // the Verdict"#,
                                       #"        @Option(help: "Seconds for one test") var limit: Int"#],
                             added: ["        // The baseline: a Verdict needs it",
                                     #"        progress("the baseline ran \(count) tests so far")"#,
                                     #"        @Option(help: "Seconds that one test may take") var limit: Int"#])
        let result = try Self.runOnDiff(diff)
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("Only comments and the text of help and progress lines changed"), "\(result.output)")
        #expect(!result.output.contains("Run these:"), "\(result.output)")
        #expect(!result.output.contains("measure-load"), "\(result.output)")
        #expect(!result.output.contains("must pass before the merge"), "\(result.output)")
        #expect(!result.output.contains("regressions.yml"), "\(result.output)")
    }

    /// The texts that scripts/generate-agent-guide.py compiles in are documents: words such as "--reuse" or
    /// "sharedProcess" in a changed line of them ask for no check of what a run does. The same line in code does.
    @Test(arguments: ["Sources/MutatorRunner/AgentGuideText.swift", "Sources/MutatorRunner/AgentSkillText.swift",
                      "Sources/MutatorRunner/AgentTaskText.swift"])
    func theWordsOfAGeneratedTextAskForNoCheck(path: String) throws {
        let line = "When a run takes minutes, add `--reuse`, `--shared-process` (sharedProcess) and `--time-limit` with `--resume`."
        let generated = try Self.runOnDiff(Self.diff(path, removed: ["Read the report."], added: [line]), names: true)
        #expect(generated.status == 0, "\(generated.output)")
        #expect(generated.output.trimmingCharacters(in: .whitespacesAndNewlines) == "", "\(path): \(generated.output)")
        let code = try Self.runOnDiff(Self.diff("Sources/MutatorRunner/RunSession.swift", removed: ["        let a = 1"],
                                                added: ["        let sharedProcess = options.reuse && resume"]), names: true)
        #expect(code.output.contains("reuse"), "\(code.output)")
    }

    /// The regressions compare reports, which hold no help text and no comment: a change of only those in any folder
    /// that decides a verdict does not ask for them, and one more file with a change of code does.
    @Test(arguments: [
        ("Sources/xcmutate/XCMutate.swift",
         [#"        @Option(help: ArgumentHelp("Run the tests with swift test", discussion: "Packages only")) var runner: String"#],
         [#"        @Option(help: ArgumentHelp("Run the tests with `swift test`", discussion: "For packages only")) var runner: String"#]),
        ("Sources/MutatorCore/DiffFilter.swift",
         ["    // The id of a mutant"], ["    // The id of a mutant, stable across runs"]),
        ("Sources/MutatorRunner/Judgement.swift",
         ["    /// Killed when a test failed"], ["    /// Killed when a test failed or crashed"]),
    ])
    func aChangeOfCommentsAndHelpTextOnlyGetsNoRegressions(path: String, removed: [String], added: [String]) throws {
        let diff = Self.diff(path, removed: removed, added: added)
        let result = try Self.runOnDiff(diff)
        #expect(result.status == 0, "\(result.output)")
        #expect(!result.output.contains("must pass before the merge"), "\(result.output)")
        #expect(result.output.contains("no long check and no regressions are listed"), "\(result.output)")
        let withCode = try Self.runOnDiff(diff + Self.diff("Sources/MutatorRunner/Reporters.swift",
                                                           removed: ["        let n = 1"], added: ["        let n = 2"]))
        #expect(withCode.output.contains("must pass before the merge"), "\(withCode.output)")
    }

    /// Such a change still gets the short checks whose words its code has: they may look for the message.
    @Test func aChangeOfShownTextKeepsTheShortChecksOfItsWords() throws {
        let result = try Self.runOnDiff(Self.diff("Sources/MutatorRunner/RunSession.swift",
                                                  removed: [#"        if timeLimit != nil { progress("stopped at the limit") }"#],
                                                  added: [#"        if timeLimit != nil { progress("stopped at the time limit") }"#]),
                                        names: true)
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "time-limit", "\(result.output)")
    }

    /// A change of code in the same file, even one hidden in an interpolation or in the text of a warning, an error
    /// or a value that is compared, gets the long checks of its rows.
    @Test(arguments: [
        (["        let n = tests.count"], ["        let n = tests.count - 1"]),
        ([#"        progress("ran \(count) tests")"#], [#"        progress("ran \(count + 1) tests")"#]),
        (["        let a = 1", "        let b = 2"], ["        let b = 2", "        let a = 1"]),
        ([#"        if line.hasSuffix("encountered an error") { return message }"#],
         [#"        if line.hasSuffix("encountered an error:") { return message }"#]),
        ([#"        warnings.append(RunWarning(kind: "stateLeak", message: "the tests failed again"))"#],
         [#"        warnings.append(RunWarning(kind: "stateLeak", message: "the tests failed once more"))"#]),
        ([#"        launch.check(fallback: "no result") { progress("disabled") }"#],
         [#"        launch.check(fallback: "no results") { progress("disabled") }"#]),
    ])
    func aChangeOfCodeGetsTheLongChecks(removed: [String], added: [String]) throws {
        let result = try Self.runOnDiff(Self.diff("Sources/MutatorRunner/MutantExecutor.swift", removed: removed, added: added))
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("fixture-one-process"), "\(result.output)")
        #expect(result.output.contains("self-mutation"), "\(result.output)")
        #expect(result.output.contains("The release runs these"), "\(result.output)")
        #expect(result.output.contains("must pass before the merge"), "\(result.output)")
        #expect(!result.output.contains("Only comments and the text of help and progress lines"), "\(result.output)")
    }

    /// The text of a string literal in a file that writes code into the project or the test host is code.
    @Test func aStringOfAFileThatWritesCodeIsCode() throws {
        let result = try Self.runOnDiff(Self.diff("Sources/MutatorCore/Instrumenter.swift",
                                                  removed: [#"        let message = "-> Bool { \(p).isOn(id) }""#],
                                                  added: [#"        let message = "-> Bool { !\(p).isOn(id) }""#]))
        #expect(result.output.contains("  fixture "), "\(result.output)")
        // For the release
        #expect(result.output.contains("  generated-programs "), "\(result.output)")
    }

    /// A diff whose paths cannot be read, or an empty one (gh pr diff that failed), is refused rather than read as no
    /// change.
    @Test(arguments: ["diff --git Sources/A.swift Sources/A.swift\n--- Sources/A.swift\n+++ Sources/A.swift\n@@ -1 +1 @@\n-a\n+b\n",
                      "", "--- old/A.swift\n+++ new/A.swift\n@@ -1 +1 @@\n-a\n+b\n"])
    func aDiffWithoutPathsIsRefused(diff: String) throws {
        let result = try Self.runOnDiff(diff)
        #expect(result.status == 2, "\(result.output)")
    }

    /// In a file whose lines cannot be read (not in this checkout), a line that may be inside a multi-line literal
    /// counts as code, even when it looks like a comment or a progress line.
    @Test func aLineOfAnUnknownFileIsCode() throws {
        let result = try Self.runOnDiff(Self.diff("Sources/MutatorRunner/NotInThisCheckout.swift",
                                                  removed: ["    see https://example.com/a"],
                                                  added: ["    see https://example.com/b"]))
        #expect(!result.output.contains("Only comments and the text of help and progress lines"), "\(result.output)")
    }

    /// The words of a changed progress line still count when another part of the file changed code.
    @Test func theWordsOfShownTextCountNextToChangedCode() throws {
        let path = "Sources/MutatorRunner/CodeQualityReport.swift"
        let diff = Self.diff(path, removed: [#"        if timeLimit != nil { progress("stopped at the limit") }"#],
                             added: [#"        if timeLimit != nil { progress("stopped at the time limit") }"#])
            + "@@ -20 +20 @@\n-        let n = 1\n+        let n = 2\n"
        let result = try Self.runOnDiff(diff, names: true)
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "self-mutation time-limit", "\(result.output)")
    }

    /// A blank line added to a file that writes code is code, and a rename without a change of content is read.
    @Test func blankLinesOfCodeAndRenamesCount() throws {
        let blank = try Self.runOnDiff(Self.diff("Sources/MutatorCore/Instrumenter.swift", removed: [], added: [""]), names: true)
        #expect(blank.output.contains("fixture"), "\(blank.output)")
        let rename = try Self.runOnDiff("diff --git a/Sources/MutatorRunner/Old Name.swift b/Sources/MutatorRunner/New Name.swift\n"
                                        + "similarity index 100%\nrename from Sources/MutatorRunner/Old Name.swift\n"
                                        + "rename to Sources/MutatorRunner/New Name.swift\n")
        #expect(rename.status == 0, "\(rename.output)")
        #expect(rename.output.contains("2 changed file(s)"), "\(rename.output)")
    }

    /// A change of code with the words of a verdict, in a file that no row names, gets the fixture check as well.
    @Test func codeWithTheWordsOfAVerdictGetsTheFixture() throws {
        let result = try Self.runOnDiff(Self.diff("Sources/MutatorRunner/ShardMerge.swift",
                                                  removed: ["        guard merged.gatePassed else { return }"],
                                                  added: ["        guard !merged.gatePassed else { return }"]), names: true)
        #expect(result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "fixture self-mutation", "\(result.output)")
    }

    /// A file under Sources/ that no narrower row names gets unit tests, self-mutation of its lines and the note; a word
    /// in the code of its changed lines still adds the short check of its row, and the same word in a message does not.
    @Test func anUnlistedFileGetsTheUnitTestsAndItsShortChecks() throws {
        let path = "Sources/MutatorRunner/CodeQualityReport.swift"
        let plain = try Self.runOnDiff(Self.diff(path, removed: [], added: ["        if lines.isEmpty { return nil }"]))
        #expect(plain.output.contains("swift-test"), "\(plain.output)")
        #expect(plain.output.components(separatedBy: "Run these:").last?.contains("  self-mutation ") == true, "\(plain.output)")
        #expect(plain.output.contains("Only the general row of the table matched these files"), "\(plain.output)")
        let word = try Self.runOnDiff(Self.diff(path, removed: [], added: ["        if config.runner == .swiftpm { return nil }"]),
                                      names: true)
        #expect(word.output.trimmingCharacters(in: .whitespacesAndNewlines) == "self-mutation swiftpm-runner", "\(word.output)")
        let message = try Self.runOnDiff(Self.diff(path, removed: [], added: [#"        progress("not with --runner swiftpm")"#]),
                                         names: true)
        #expect(message.output.trimmingCharacters(in: .whitespacesAndNewlines) == "self-mutation", "\(message.output)")
    }
}
