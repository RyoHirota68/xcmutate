import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The first setup as the agent's `setup` task does it: the config file that `init` writes, checked with
/// `xcmutate plan --profile pr` against the diff of the pull request, run as the built executable on small
/// repositories. The file is made by the code that `init` writes it with (`recommend` and `output`), without the
/// trials, which need a build.
@Suite(.serialized) struct SetupVerificationTests {
    static var available: Bool { CommandLineTests.available }

    private func xcmutate(_ arguments: [String], in directory: URL) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try #require(CommandLineTests.executable))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        // Under the tool's own run of these tests (self-mutation), the executable that this test runs is
        // instrumented too, and the per-test trace would make it write its standard error into the trace once it
        // reaches a switch, so its messages would not reach the pipe. Its records would also mix with the test
        // process's in the same file. The trace and the infection record are the test process's own: they are left
        // out. The active mutant (the variable of one process per mutant, or the shared region of --shared-process,
        // where the executable reads the mutant that is on and counts its evaluations as the test process does) is
        // kept, so that a mutant of the executable is still run and seen by these expectations. What only the
        // executable reaches and evaluates is counted in the shared region (evaluations the executable really made),
        // and not with one process per mutant, where its evaluations go to the trace that is left out here.
        let records = [Instrumenter.traceEnvironmentVariable, Instrumenter.infectionEnvironmentVariable]
        process.environment = ProcessInfo.processInfo.environment.filter { variable in !records.contains { variable.key.hasPrefix($0) } }
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        nonisolated(unsafe) var errData = Data()
        let reader = Thread { errData = err.fileHandleForReading.readDataToEndOfFile() }
        reader.start()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        while !reader.isFinished { Thread.sleep(forTimeInterval: 0.01) }
        return (process.terminationStatus, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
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

    private func commit(_ message: String, in directory: URL) throws {
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", message], in: directory)
    }

    private func plan(_ arguments: [String], in directory: URL) throws -> (status: Int32, plan: [String: Any]) {
        let result = try xcmutate(["plan", "--format", "json"] + arguments, in: directory)
        let object = try #require(JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any], "\(result.stdout)\(result.stderr)")
        return (result.status, object)
    }

    /// The production Swift files of the pull request's diff: what the plan must select.
    private func changedSources(since base: String, in directory: URL) throws -> [String] {
        try git(["diff", "--name-only", "\(base)...HEAD"], in: directory).split(separator: "\n").map(String.init)
            .filter { $0.hasPrefix("Sources/") && $0.hasSuffix(".swift") }.sorted()
    }

    static let function = "func keep(_ a: Int) -> Bool {\n    return a == 0\n}\n"
    static let added = "\nfunc added(_ a: Int) -> Bool {\n    return a > 1\n}\n"

    /// A Swift package on `branch`, committed, with a config file that has comments and an exclude of the team's.
    private func withPackage(branch: String, _ body: (URL) throws -> Void) throws {
        try withTemporaryDirectory("xcmutate-setup") { parent in
            let directory = parent.appendingPathComponent("Shop")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "-b", branch, "."], in: directory)
            try write("// swift-tools-version:5.9\nimport PackageDescription\nlet package = Package(name: \"Shop\", targets: [.target(name: \"Shop\"), .testTarget(name: \"ShopTests\", dependencies: [\"Shop\"])])\n",
                      "Package.swift", in: directory)
            for file in ["Cart", "Price", "Generated"] { try write(Self.function, "Sources/Shop/\(file).swift", in: directory) }
            try write("import XCTest\n@testable import Shop\nfinal class CartTests: XCTestCase {\n    func testKeep() { XCTAssertTrue(keep(0)) }\n}\n",
                      "Tests/ShopTests/CartTests.swift", in: directory)
            try write("# the team's notes\nexclude:\n  - Sources/Shop/Generated.swift\n", "xcmutate.yml", in: directory)
            try commit("start", in: directory)
            try body(directory)
        }
    }

    /// Writes the config file as `init` does after its trials, for the default branch that git knows there.
    private func writeAsInit(in directory: URL) throws -> ProjectSetup.Recommendation {
        var facts = ProjectSetup.Facts(container: ("package", "."), scheme: "", destination: "platform=macOS", isSimulator: false)
        facts.runner = .swiftpm
        #if os(Linux)
        facts.onLinux = true
        #endif
        facts.defaultBranch = ProjectSetup.defaultBranch(root: directory, interruptedBy: nil)
        facts.impactMap = (".build/xcmutate/impact.json", "in .build, which git ignores")
        let trial = InitAndTimingTests.trial(seconds: 20)
        let recommendation = ProjectSetup.recommend(facts: facts, plain: trial, fast: facts.onLinux ? nil : InitAndTimingTests.trial(seconds: 10),
                                                    fastOptions: InitAndTimingTests.fastOptions)
        let file = directory.appendingPathComponent("xcmutate.yml")
        let output = try ProjectSetup.output(recommendation, target: file, legacy: nil)
        try output.text.write(to: file, atomically: true, encoding: .utf8)
        return recommendation
    }

    /// The default branch is found: the profile pr compares with it, and the plan selects the files of the diff since
    /// it. A pull request into another branch (`develop`) gets `--since develop` on the command line, which wins over
    /// the profile, and the plan then selects the files of that diff alone. A second `init` tries nothing and keeps
    /// the file as it is.
    @Test(.enabled(if: available)) func theProfileOfInitSelectsTheDiffOfThePullRequest() throws {
        try withPackage(branch: "main") { directory in
            let recommendation = try writeAsInit(in: directory)
            #expect(recommendation.profiles["pr"]?["since"] as? String == "main")
            let written = try String(contentsOf: directory.appendingPathComponent("xcmutate.yml"), encoding: .utf8)
            #expect(written.contains("# the team's notes") && written.contains("- Sources/Shop/Generated.swift"))
            try commit("set up xcmutate", in: directory)

            // develop has a change of its own; the pull request's branch starts from develop
            try git(["checkout", "-q", "-b", "develop"], in: directory)
            try write(Self.function + Self.added, "Sources/Shop/Price.swift", in: directory)
            try commit("price", in: directory)
            try git(["checkout", "-q", "-b", "feature"], in: directory)
            try write(Self.function + Self.added, "Sources/Shop/Cart.swift", in: directory)
            try write(Self.function + Self.added, "Sources/Shop/Generated.swift", in: directory)
            try commit("cart", in: directory)

            // The profile alone: the base is the default branch, with both changes
            let profile = try plan(["--profile", "pr"], in: directory)
            #expect(profile.status == 0, "\(profile.plan)")
            let base = try #require(profile.plan["base"] as? [String: Any])
            #expect(base["ref"] as? String == "main" && base["source"] as? String == "profile pr")
            let files = try #require(profile.plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == ["Sources/Shop/Cart.swift", "Sources/Shop/Price.swift"])
            #expect(files["mutated"] as? [String] == (try changedSources(since: "main", in: directory)).filter { !$0.contains("Generated") })

            // The pull request into develop: --since develop wins, and only its own change is selected
            let pullRequest = try plan(["--profile", "pr", "--since", "develop"], in: directory)
            #expect(pullRequest.status == 0, "\(pullRequest.plan)")
            let prBase = try #require(pullRequest.plan["base"] as? [String: Any])
            #expect(prBase["ref"] as? String == "develop" && prBase["source"] as? String == "command line")
            let prFiles = try #require(pullRequest.plan["files"] as? [String: Any])
            #expect(prFiles["mutated"] as? [String] == ["Sources/Shop/Cart.swift"])
            #expect(prFiles["mutated"] as? [String] == (try changedSources(since: "develop", in: directory)).filter { !$0.contains("Generated") })
            let run = try #require(pullRequest.plan["run"] as? [String: Any])
            #expect(run["commandLine"] as? String == "xcmutate run --profile pr --since develop")

            // A second setup: nothing is built, tried or written
            let before = try String(contentsOf: directory.appendingPathComponent("xcmutate.yml"), encoding: .utf8)
            let again = try xcmutate(["init", "--yes"], in: directory)
            #expect(again.status == 1, "\(again.stderr)")
            #expect(again.stderr.contains("so init built, tried and wrote nothing") && again.stderr.contains("plan --profile pr"), "\(again.stderr)")
            #expect(!again.stderr.contains("trial 1") && !again.stderr.contains("building for testing"))
            #expect(try String(contentsOf: directory.appendingPathComponent("xcmutate.yml"), encoding: .utf8) == before)
            #expect(try git(["status", "--porcelain"], in: directory).isEmpty)
        }
    }

    /// No default branch (a repository whose only branch is `trunk`, without a remote): the profile pr has no base,
    /// the file says why, and the plan of the profile asks for the base instead of planning a run of every file.
    /// With `--since`, it selects the diff.
    @Test(.enabled(if: available)) func withoutADefaultBranchThePlanAsksForTheBase() throws {
        try withPackage(branch: "trunk") { directory in
            let recommendation = try writeAsInit(in: directory)
            #expect(recommendation.profiles["pr"]?["since"] == nil)
            let written = try String(contentsOf: directory.appendingPathComponent("xcmutate.yml"), encoding: .utf8)
            #expect(written.contains("not written: git knows no default branch"), "\(written)")
            try commit("set up xcmutate", in: directory)
            try git(["checkout", "-q", "-b", "feature"], in: directory)
            try write(Self.function + Self.added, "Sources/Shop/Cart.swift", in: directory)
            try commit("cart", in: directory)

            let unscoped = try plan(["--profile", "pr"], in: directory)
            #expect(unscoped.status == 3, "\(unscoped.plan)")
            #expect(unscoped.plan["run"] == nil && unscoped.plan["base"] == nil)
            let questions = try #require(unscoped.plan["questions"] as? [[String: Any]])
            #expect(questions.contains { $0["kind"] as? String == "base" }, "\(questions)")

            let scoped = try plan(["--profile", "pr", "--since", "trunk"], in: directory)
            #expect(scoped.status == 0, "\(scoped.plan)")
            let files = try #require(scoped.plan["files"] as? [String: Any])
            #expect(files["mutated"] as? [String] == (try changedSources(since: "trunk", in: directory)))
        }
    }

    /// Both places a skill is installed (Claude Code's and Codex's) lead a request to set up xcmutate to the setup
    /// task, and the setup task checks the profile with `plan` instead of describing an unscoped run as the pull
    /// request's. (Which task an agent chooses needs a model; this checks the text it follows, without one.)
    @Test func bothSkillsLeadASetupRequestToThePlanCheck() throws {
        try withTemporaryDirectory("xcmutate-setup-skill") { directory in
            let home = directory.appendingPathComponent("home")
            let root = directory.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for (name, path) in [("claude", ".claude/skills/mutation-test-loop/SKILL.md"), ("codex", ".agents/skills/mutation-test-loop/SKILL.md")] {
                _ = try AgentInstall.install(name, root: root, home: home, user: false, force: false)
                let skill = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
                #expect(skill == AgentSkill.text, "\(name)")
                let row = try #require(skill.split(separator: "\n").first { $0.hasPrefix("| Set up xcmutate") }, "\(name)")
                #expect(row.hasSuffix("`setup` |"), "\(name): \(row)")
            }
        }
        let setup = try #require(AgentTaskIndex.task(named: "setup")).text
        for phrase in ["xcmutate plan --profile pr --format json", "run `xcmutate plan --profile pr --since <base> --format json`",
                       "Compare `files.mutated` with the Swift files that changed since the merge base, as `--since` counts them",
                       "A file of `files.skipped` is in both lists", "Leave out the test files (`plan` only counts them", "Do not undo it with `git checkout`",
                       "never describe a run without `--since` (or a profile's `since`) as one of its changes",
                       "`init --dry-run` builds and runs the same trials", "stops before it builds or tries anything and writes nothing",
                       "do not pass `--force` or move `xcmutate.config.json` to `xcmutate.yml` without asking",
                       "Do not leave tests out (`--skip-testing`)", "Keep everything that belongs to one machine out of the shared profile",
                       "A request to review a change or to explain a report does not set up the project", "Are this PR's tests sufficient?"] {
            #expect(setup.contains(phrase), "setup lacks: \(phrase)")
        }
        // The review and explain tasks change no file, so they never run init
        for name in ["review", "explain"] {
            #expect(try #require(AgentTaskIndex.task(named: name)).text.contains("no config file (`xcmutate init` writes one)"), "\(name)")
        }
    }
}
