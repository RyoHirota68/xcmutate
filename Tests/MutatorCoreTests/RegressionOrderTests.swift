import Foundation
import Testing

/// scripts/checks-for-change.py names the regression fixtures that a change most likely breaks, and
/// scripts/verify-regressions.sh --first runs them first. The order is advisory: every fixture still runs, each once with
/// all its modes, a failure anywhere keeps the run red, and scripts/regression-order-replay.py finds a run with a
/// missing result.
@Suite struct RegressionOrderTests {
    static let verify = repositoryRoot.appendingPathComponent("scripts/verify-regressions.sh").path
    static let replay = repositoryRoot.appendingPathComponent("scripts/regression-order-replay.py").path

    static func list(_ arguments: [String] = []) throws -> [[String]] {
        let result = try #require(runProcess("/bin/bash", [verify, "--list"] + arguments))
        #expect(result.status == 0, "\(result.output)")
        return result.output.split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
    }

    static func first(_ files: [String]) throws -> String {
        let result = try #require(runProcess("/usr/bin/python3", [ChecksForChangeTests.script, "--regression-first", "--files"] + files))
        #expect(result.status == 0, "\(result.output)")
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The runs with a first group are those of the default order, each once, with the first group's fixtures first,
    /// and every directory of Fixtures/Regression has runs.
    @Test func aFirstGroupKeepsEveryRun() throws {
        let plain = try Self.list()
        let ordered = try Self.list(["--first", "ToolEnvironment,DependentSuites"])
        #expect(plain.count > 50)
        #expect(plain.allSatisfy { $0.count == 3 && $0[2] == "rest" })
        #expect(Set(plain.map { $0[0] + " " + $0[1] }).count == plain.count, "a fixture and mode twice")
        #expect(plain.map { $0[0] + " " + $0[1] }.sorted() == ordered.map { $0[0] + " " + $0[1] }.sorted())
        let firsts = ordered.prefix { $0[2] == "first" }.map { $0[0] }
        #expect(Array(Set(firsts)).sorted() == ["DependentSuites", "ToolEnvironment"])
        #expect(firsts.first == "ToolEnvironment")
        #expect(ordered.dropFirst(firsts.count).allSatisfy { $0[2] == "rest" && !["ToolEnvironment", "DependentSuites"].contains($0[0]) })
        // The modes of a fixture stay together, in their order
        #expect(plain.filter { $0[0] == "DependentSuites" }.map { $0[1] } == ordered.filter { $0[0] == "DependentSuites" }.map { $0[1] })
        let directories = try FileManager.default.contentsOfDirectory(atPath: repositoryRoot.appendingPathComponent("Fixtures/Regression").path)
            .filter { !$0.hasPrefix(".") }
        #expect(Set(plain.map { $0[0] }) == Set(directories))
    }

    @Test func anUnknownFixtureInTheFirstGroupIsAnError() throws {
        let result = try #require(runProcess("/bin/bash", [Self.verify, "--list", "--first", "StateLeak NoSuchFixture"]))
        #expect(result.status == 2)
        #expect(result.output.contains("no fixture named NoSuchFixture"), "\(result.output)")
    }

    /// Every fixture that REGRESSION_HINTS names is a directory of Fixtures/Regression.
    @Test func theHintsNameFixturesThatExist() throws {
        let fixtures = Set(try Self.list().map { $0[0] })
        for file in ["Sources/MutatorRunner/WorkCopy.swift", "Sources/MutatorRunner/SharedProcess.swift",
                     "Sources/MutatorRunner/TestReach.swift"] {
            let names = try Self.first([file]).split(separator: " ").map(String.init)
            #expect(!names.isEmpty, "\(file)")
            #expect(Set(names).isSubset(of: fixtures), "\(file): \(names)")
        }
    }

    @Test(arguments: [
        (["Sources/MutatorRunner/WorkCopyLeftovers.swift"], "WorkCopyLeftover LeftoverElsewhere"),
        (["Sources/MutatorRunner/SharedProcess.swift"], "SharedState StateLeak"),
        (["Sources/MutatorRunner/TestSelector.swift"], "DependentSuites HiddenByOtherSuite"),
        // Combined for a change of several areas, in the order of the areas
        (["Sources/MutatorRunner/TestReach.swift", "Sources/MutatorRunner/WorkCopy.swift"],
         "WorkCopyLeftover LeftoverElsewhere DependentSuites HiddenByOtherSuite"),
        // A file that needs no regressions does not change the order of those that do
        (["docs/usage.md", "Sources/MutatorRunner/TestReach.swift"], "DependentSuites HiddenByOtherSuite"),
        // The default order: verdict logic, the fixtures and their expectations, how they run, a path of no area
        (["Sources/MutatorRunner/Judgement.swift"], ""),
        (["Sources/MutatorRunner/MutantExecutor.swift"], ""),
        (["Sources/MutatorRunner/WorkCopy.swift", "Fixtures/Regression/StateLeak/expected.json"], ""),
        (["Sources/MutatorRunner/SharedProcess.swift", "scripts/verify-regressions.sh"], ""),
        (["Sources/MutatorRunner/WorkCopy.swift", "Sources/MutatorRunner/RunSession.swift"], ""),
        // No regressions, no order
        (["docs/usage.md"], ""),
        (["Sources/MutatorRunner/ToolInfo.swift"], ""),
    ])
    func theFirstGroupOfAChange(files: [String], expected: String) throws {
        #expect(try Self.first(files) == expected, "\(files)")
    }

    /// By the words of the changed lines: an area's word in a file of no area puts its fixtures first; a word of
    /// verdict logic keeps the default order, also in a file of an area.
    @Test func theWordsOfTheChangedLines() throws {
        func first(_ diff: String) throws -> String {
            let file = Scratch.unique("regression-order", suffix: ".diff")
            try diff.write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            let result = try #require(runProcess("/usr/bin/python3", [ChecksForChangeTests.script, "--regression-first", "--diff-file", file.path]))
            #expect(result.status == 0, "\(result.output)")
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        #expect(try first(ChecksForChangeTests.diff("Sources/MutatorRunner/RunSession.swift",
                                                    removed: ["        let leftovers = 1"], added: ["        let leftovers = 2"]))
                == "WorkCopyLeftover LeftoverElsewhere")
        #expect(try first(ChecksForChangeTests.diff("Sources/MutatorRunner/SharedProcess.swift",
                                                    removed: ["        let gate = 1"], added: ["        let gate = 2"])) == "")
        let text = try #require(runProcess("/usr/bin/python3", [ChecksForChangeTests.script, "--files", "Sources/MutatorRunner/WorkCopy.swift"]))
        #expect(text.output.contains("order (advisory, every fixture still runs once): first WorkCopyLeftover LeftoverElsewhere"), "\(text.output)")
        #expect(text.output.contains("WorkCopyLeftover: Sources/MutatorRunner/WorkCopy.swift (work-copy cleanup)"), "\(text.output)")
        let plain = try #require(runProcess("/usr/bin/python3", [ChecksForChangeTests.script, "--files", "Sources/MutatorRunner/RunSession.swift"]))
        #expect(plain.output.contains("order: the default order (Sources/MutatorRunner/RunSession.swift is in no area"), "\(plain.output)")
    }

    /// A stand-in for the tool and the comparison: every run passes except those named in FAKE_FAIL.
    static func standIns(in directory: URL) throws -> (tool: String, checker: String) {
        // Written through a descriptor that is closed on exec (writeExecutable): the two runs of runAll go side by
        // side, and a process that one starts while the other's file is open for writing would keep it open, so
        // running the stand-in would fail with ETXTBSY (exit status 126)
        let tool = directory.appendingPathComponent("xcmutate")
        try writeExecutable("""
        #!/bin/bash
        while [ $# -gt 0 ]; do [ "$1" = --json-output ] && echo '{}' > "$2"; shift; done
        exit 0
        """, to: tool)
        let checker = directory.appendingPathComponent("check.py")
        try writeExecutable("""
        import os, sys
        label = sys.argv[sys.argv.index("--label") + 1]
        if label in os.environ.get("FAKE_FAIL", "").split(","):
            print(label + ": FAILED")
            sys.exit(1)
        print(label + ": ok")
        """, to: checker)
        return (tool.path, checker.path)
    }

    static func runAll(first: String, failing: [String], in directory: URL) throws -> (status: Int32, output: String, results: URL) {
        let (tool, checker) = try standIns(in: directory)
        let out = directory.appendingPathComponent("out")
        let result = try #require(runProcess("/bin/bash", [verify, "--first", first], environment: [
            "XCMUTATE_BIN": tool, "XCMUTATE_REGRESSION_CHECKER": checker, "XCMUTATE_REGRESSION_OUT": out.path,
            "FAKE_FAIL": failing.joined(separator: ","),
        ]))
        return (result.status, result.output, out.appendingPathComponent("results.tsv"))
    }

    /// Controlled faults: a failure of the last fixture only, outside the first group, keeps the run red and is listed;
    /// a failure in the first group does not stop the runs after it. The replay finds both complete and counts the miss.
    @Test func aFailureOutsideTheFirstGroupIsListedAndRed() async throws {
        let directory = Scratch.unique("regression-order")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let all = try Self.list()

        let late = directory.appendingPathComponent("late")
        try FileManager.default.createDirectory(at: late, withIntermediateDirectories: true)
        let lastRun = try #require(all.last)
        let early = directory.appendingPathComponent("early")
        try FileManager.default.createDirectory(at: early, withIntermediateDirectories: true)
        // The two runs of the script do not depend on each other (each has its stand-ins, its output and its scratch
        // folder): side by side
        let runs = try await concurrently([(failing: "\(lastRun[0]) (\(lastRun[1]))", in: late), (failing: "SharedState (workers)", in: early)],
                                          width: 2) { run in
            Result { try Self.runAll(first: "SharedState StateLeak", failing: [run.failing], in: run.in) }
        }.map { try $0.get() }
        let (onlyLate, inFirst) = (runs[0], runs[1])
        #expect(onlyLate.status == 1, "\(onlyLate.output)")
        #expect(onlyLate.output.contains("failures outside the first group (SharedState StateLeak):\n  \(lastRun[0]) (\(lastRun[1]))"),
                "\(onlyLate.output)")
        #expect(onlyLate.output.contains("1 regression check(s) failed"), "\(onlyLate.output)")

        #expect(inFirst.status == 1, "\(inFirst.output)")
        #expect(inFirst.output.contains("first failure: after"), "\(inFirst.output)")
        #expect(!inFirst.output.contains("failures outside the first group"), "\(inFirst.output)")
        let lines = try String(contentsOf: inFirst.results, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
        #expect(lines.count == all.count + 1, "a header and one line per run")

        let replayed = try #require(runProcess("/usr/bin/python3", [Self.replay, onlyLate.results.path, inFirst.results.path]))
        #expect(replayed.status == 0, "\(replayed.output)")
        #expect(replayed.output.contains("2 run(s), 2 with failures"), "\(replayed.output)")
        #expect(replayed.output.contains("1 failed run(s) outside the first group in 1 run(s)"), "\(replayed.output)")
    }

    /// A run whose results lack a line, or have one twice, is incomplete: the replay exits 1 and names it.
    @Test func aMissingResultIsIncomplete() throws {
        let directory = Scratch.unique("regression-order")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let run = try Self.runAll(first: "", failing: [], in: directory)
        #expect(run.status == 0, "\(run.output)")
        // A run with a replaced comparison says so, and never claims to be the regression check
        #expect(run.output.contains("XCMUTATE_REGRESSION_CHECKER: the reports are compared by"), "\(run.output)")
        #expect(run.output.contains("not a regression check"), "\(run.output)")
        #expect(!run.output.contains("all regression checks passed"), "\(run.output)")
        let text = try String(contentsOf: run.results, encoding: .utf8)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let removed = try #require(lines.lastIndex { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("fixture\t") })
        let gone = lines.remove(at: removed)
        let truncated = directory.appendingPathComponent("truncated.tsv")
        try lines.joined(separator: "\n").write(to: truncated, atomically: true, encoding: .utf8)
        let missing = try #require(runProcess("/usr/bin/python3", [Self.replay, truncated.path]))
        #expect(missing.status == 1, "\(missing.output)")
        let parts = gone.split(separator: "\t")
        #expect(missing.output.contains("no result for \(parts[0]) (\(parts[1]))"), "\(missing.output)")

        let doubled = directory.appendingPathComponent("doubled.tsv")
        try (text + gone + "\n").write(to: doubled, atomically: true, encoding: .utf8)
        let twice = try #require(runProcess("/usr/bin/python3", [Self.replay, doubled.path]))
        #expect(twice.status == 1, "\(twice.output)")
        #expect(twice.output.contains("2 results for \(parts[0]) (\(parts[1]))"), "\(twice.output)")
    }
}
