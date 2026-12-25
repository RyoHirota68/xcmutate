import Foundation
import Testing

/// scripts/regression-batches.py: how .github/workflows/regressions.yml spreads the regression fixtures over batches,
/// runs a batch and decides the run from the results of all batches.
@Suite struct RegressionBatchesTests {
    static let script = repositoryRoot.appendingPathComponent("scripts/regression-batches.py").path

    static func run(_ arguments: [String], environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        try #require(runProcess("/usr/bin/python3", [script] + arguments, environment: environment))
    }

    /// A tree of fixtures with these names, and the planned batches of it (stdout only: the plan goes to stderr).
    static func fixtures(_ names: [String], in directory: URL) throws -> URL {
        let root = directory.appendingPathComponent("Regression")
        for name in names {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        return root
    }

    static func plan(_ root: URL, _ arguments: [String], minutes: [String: Double], json: String? = nil, in directory: URL) throws -> (status: Int32, document: [String: Any]?, output: String) {
        let file = directory.appendingPathComponent("minutes.json")
        if let json { try json.write(to: file, atomically: true, encoding: .utf8) } else {
            try JSONSerialization.data(withJSONObject: minutes).write(to: file)
        }
        let out = directory.appendingPathComponent("plan.json")
        let result = try #require(runProcess("/bin/sh", ["-c", "\"$0\" \"$@\" > \"\(out.path)\"", "/usr/bin/python3", script,
                                                         "--root", root.path, "plan", "--minutes", file.path] + arguments))
        let document = (try? Data(contentsOf: out)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (result.status, document, result.output)
    }

    static func batches(_ document: [String: Any]?) -> [[String: Any]] { document?["batches"] as? [[String: Any]] ?? [] }

    @Test func assignsTheLongestFirstToTheLightestBatch() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.fixtures(["A", "B", "C", "D", "New"], in: directory)
            let result = try Self.plan(root, ["--batches", "2"], minutes: ["A": 10, "B": 7, "C": 5, "D": 4], in: directory)
            #expect(result.status == 0, "\(result.output)")
            let batches = Self.batches(result.document)
            // A 10, New 8 (not measured), B 7, C 5, D 4: each to the batch with the fewest minutes so far
            #expect(batches.map { $0["fixtures"] as? String } == ["A C D", "New B"])
            #expect(batches.map { $0["minutes"] as? Double } == [19, 15])
            // Twice the minutes and 20 more
            #expect(batches.map { $0["timeout"] as? Int } == [58, 50])
            #expect(batches.map { $0["unmeasured"] as? [String] } == [[], ["New"]])
            #expect(result.document?["fixtures"] as? [String] == ["A", "B", "C", "D", "New"])
            // The plan is printed
            #expect(result.output.contains("batch 1: A C D (about 19 min, timeout 58 min)"), "\(result.output)")
            #expect(result.output.contains("not measured, 8 min each: New"), "\(result.output)")
        }
    }

    /// Equal minutes go by name, each to the first of the lightest batches, and the same input gives the same plan.
    @Test func breaksTiesByNameAndPlansTheSameEachTime() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.fixtures(["D", "C", "B", "A", "E"], in: directory)
            // The same minutes, written in two orders
            let first = try Self.plan(root, ["--batches", "2"], minutes: [:], json: #"{"A": 3, "B": 3, "C": 3, "D": 3, "E": 3}"#, in: directory)
            #expect(Self.batches(first.document).map { $0["fixtures"] as? String } == ["A C E", "B D"])
            let second = try Self.plan(root, ["--batches", "2"], minutes: [:], json: #"{"E": 3, "D": 3, "C": 3, "B": 3, "A": 3}"#, in: directory)
            #expect(first.output == second.output)
            #expect(NSDictionary(dictionary: first.document ?? [:]) == NSDictionary(dictionary: second.document ?? [:]))
        }
    }

    @Test func neverMakesMoreBatchesThanFixtures() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.fixtures(["A", "B"], in: directory)
            let result = try Self.plan(root, ["--batches", "5"], minutes: ["A": 1, "B": 2], in: directory)
            #expect(Self.batches(result.document).map { $0["fixtures"] as? String } == ["B", "A"])
        }
    }

    @Test func runsOneFixtureAloneOrRefusesAnUnknownOne() throws {
        try withTemporaryDirectory { directory in
            let root = try Self.fixtures(["A", "B"], in: directory)
            let only = try Self.plan(root, ["--only", "B"], minutes: [:], in: directory)
            #expect(only.document?["only"] as? String == "B")
            #expect(Self.batches(only.document).map { $0["fixtures"] as? String } == ["B"])
            #expect(only.output.contains("not the check of all of them"), "\(only.output)")

            let unknown = try Self.plan(root, ["--only", "C"], minutes: [:], in: directory)
            #expect(unknown.status != 0 && unknown.output.contains("no such fixture"), "\(unknown.output)")
            // The workflow passes the input as `--only=<value>`, so a value that starts with '-' is refused like any
            // other unknown name, with the line by which release-readiness.py leaves the run out.
            let dashed = try Self.plan(root, ["--only=-B"], minutes: [:], in: directory)
            #expect(dashed.status != 0 && dashed.output.contains("refused input: --only -B: no such fixture"), "\(dashed.output)")
        }
    }

    @Test func plansEveryFixtureOfTheTree() throws {
        let result = try Self.run(["plan"])
        #expect(result.status == 0, "\(result.output)")
        let tree = try FileManager.default.contentsOfDirectory(atPath: repositoryRoot.appendingPathComponent("Fixtures/Regression").path)
            .filter { !$0.hasPrefix(".") }.sorted()
        let document = try #require(result.output.split(separator: "\n").first { $0.hasPrefix("{") }
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] })
        let planned = Self.batches(document).flatMap { ($0["fixtures"] as? String ?? "").split(separator: " ").map(String.init) }
        #expect(planned.sorted() == tree)
        #expect(Self.batches(document).count == 2)
    }

    /// A stand-in for scripts/verify-regressions.sh that fails for the fixture `Middle`.
    static func fakeVerify(in directory: URL) throws -> URL {
        let fake = directory.appendingPathComponent("verify.sh")
        try """
        #!/bin/sh
        echo "running $1"
        [ "$1" = Middle ] && { echo "Middle (shared-process): FAILED: exit status 1, expected 0"; exit 1; }
        echo "all regression checks passed"
        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        return fake
    }

    static func results(_ file: URL) throws -> [[String: Any]] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
    }

    @Test func runsEveryFixtureOfABatchAfterAFailure() throws {
        try withTemporaryDirectory { directory in
            let fake = try Self.fakeVerify(in: directory)
            let logs = directory.appendingPathComponent("logs"), file = directory.appendingPathComponent("out/results-1.json")
            let result = try Self.run(["run", "--results", file.path, "--logs", logs.path, "First", "Middle", "Last"],
                                      environment: ["REGRESSION_VERIFY": fake.path])
            #expect(result.status == 1, "\(result.output)")
            #expect(result.output.contains("1 of 3 fixture(s) failed: Middle"), "\(result.output)")
            let rows = try Self.results(file)
            #expect(rows.map { $0["fixture"] as? String } == ["First", "Middle", "Last"])
            #expect(rows.map { $0["status"] as? String } == ["passed", "failed", "passed"])
            #expect(rows[1]["line"] as? String == "Middle (shared-process): FAILED: exit status 1, expected 0")
            for name in ["First", "Middle", "Last"] {
                let out = try String(contentsOf: logs.appendingPathComponent("\(name).out"), encoding: .utf8)
                #expect(out.hasPrefix("running \(name)\n"))
            }
        }
    }

    /// Output that is not UTF-8, or a check that cannot be started, fails that fixture only.
    @Test func goesOnAfterOutputThatIsNotUTF8OrACheckThatCannotStart() throws {
        try withTemporaryDirectory { directory in
            let fake = directory.appendingPathComponent("verify.sh")
            try "#!/bin/sh\nprintf 'caf\\351 \\377\\n'\n[ \"$1\" = Bad ] && exit 3\necho done\n".write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            let logs = directory.appendingPathComponent("logs"), file = directory.appendingPathComponent("results.json")
            let result = try Self.run(["run", "--results", file.path, "--logs", logs.path, "Bad", "Good"],
                                      environment: ["REGRESSION_VERIFY": fake.path])
            #expect(result.status == 1, "\(result.output)")
            #expect(try Self.results(file).map { $0["status"] as? String } == ["failed", "passed"])

            let missing = try Self.run(["run", "--results", file.path, "--logs", logs.path, "A", "B"],
                                       environment: ["REGRESSION_VERIFY": directory.appendingPathComponent("none").path])
            #expect(missing.status == 1, "\(missing.output)")
            let rows = try Self.results(file)
            #expect(rows.map { $0["exit"] as? Int } == [127, 127])
            #expect((rows.first?["line"] as? String)?.hasPrefix("not run: ") == true)
        }
    }

    /// The plan of the fixtures A, B and C in two batches, and the results of the batches as given.
    static func check(_ batchResults: [[(String, String)]], only: String = "", tree: [String] = ["A", "B", "C"],
                      batches: [String] = ["A C", "B"], in directory: URL) throws -> (status: Int32, output: String) {
        let root = try fixtures(tree, in: directory)
        let plan = directory.appendingPathComponent("plan.json")
        try JSONSerialization.data(withJSONObject: [
            "only": only, "fixtures": tree,
            "batches": batches.enumerated().map { ["index": $0.offset + 1, "fixtures": $0.element] },
        ]).write(to: plan)
        var files: [String] = []
        for (i, rows) in batchResults.enumerated() {
            let file = directory.appendingPathComponent("results-\(i + 1).json")
            try JSONSerialization.data(withJSONObject: rows.map {
                ["fixture": $0.0, "status": $0.1, "exit": $0.1 == "passed" ? 0 : 1, "minutes": 1.5, "line": "last line"]
            }).write(to: file)
            files.append(file.path)
        }
        return try run(["--root", root.path, "check", "--plan", plan.path] + files,
                       environment: ["GITHUB_STEP_SUMMARY": directory.appendingPathComponent("summary.md").path])
    }

    @Test func passesWhenEveryPlannedFixturePassedOnce() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "passed")]], in: directory)
            #expect(result.status == 0, "\(result.output)")
            #expect(result.output.contains("all 3 planned fixture(s) passed (3 of 3 in the tree)"), "\(result.output)")
            let summary = try String(contentsOf: directory.appendingPathComponent("summary.md"), encoding: .utf8)
            #expect(summary.contains("| `B` | passed | 1.5 |"), "\(summary)")
        }
    }

    @Test func failsForAFailedMiddleFixture() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "failed")]], in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("B: FAILED (exit 1): last line"), "\(result.output)")
            #expect(result.output.contains("A: passed") && result.output.contains("C: passed"), "\(result.output)")
        }
    }

    @Test func failsForAMissingFixture() throws {
        try withTemporaryDirectory { directory in
            // The second batch was cancelled before it wrote its results
            let result = try Self.check([[("A", "passed"), ("C", "passed")]], in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("B: MISSING"), "\(result.output)")
        }
    }

    @Test func failsForADuplicatedFixture() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "passed"), ("C", "passed")]], in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("C: DUPLICATED (2 results)"), "\(result.output)")
        }
    }

    @Test func failsForAResultOutsideThePlan() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "passed"), ("D", "passed")]], in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("D: NOT IN THE PLAN"), "\(result.output)")
        }
    }

    @Test func failsForAPlanThatLeavesOutAFixtureOfTheTree() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "passed")]], tree: ["A", "B", "C", "D"],
                                        in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("the plan leaves out: D"), "\(result.output)")
        }
    }

    @Test func failsForAPlanThatNamesAFixtureTwice() throws {
        try withTemporaryDirectory { directory in
            let result = try Self.check([[("A", "passed"), ("C", "passed")], [("B", "passed")]], batches: ["A C", "B C"],
                                        in: directory)
            #expect(result.status == 1)
            #expect(result.output.contains("the plan names a fixture twice: C"), "\(result.output)")
        }
    }

    @Test func failsWithoutAPlan() throws {
        try withTemporaryDirectory { directory in
            let plan = directory.appendingPathComponent("plan.json")
            try Data().write(to: plan)   // the job `plan` failed: its output is empty
            let result = try Self.run(["check", "--plan", plan.path])
            #expect(result.status == 1 && result.output.contains("no plan to check against"), "\(result.output)")
        }
    }

    /// A merge or a release waits for the job `regressions`: a run of one fixture must not pass it.
    @Test func neverPassesARunOfOneFixture() throws {
        try withTemporaryDirectory { directory in
            let passed = try Self.check([[("B", "passed")]], only: "B", batches: ["B"], in: directory)
            #expect(passed.status == 1, "\(passed.output)")
            #expect(passed.output.contains("B: passed"), "\(passed.output)")
            #expect(passed.output.contains("only B passed: a run to look into one fixture, not the check of all 3"),
                    "\(passed.output)")

            let failed = try Self.check([[("B", "failed")]], only: "B", batches: ["B"], in: directory)
            #expect(failed.status == 1 && failed.output.contains("B: FAILED"), "\(failed.output)")
        }
    }
}
