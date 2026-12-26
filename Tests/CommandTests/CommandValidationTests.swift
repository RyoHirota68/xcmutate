import ArgumentParser
import Foundation
import MutatorCore
@testable import MutatorRunner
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
        let refusedHere = Run.onMacOS ? "runs the tests on this Mac: leave out --destination, or give 'platform=macOS'." : "runs the tests on this machine:"
        #expect(refusal(package + ["--runner", "swiftpm", "--destination", "id=A"])?.contains(refusedHere) == true)
        // With --runner swiftpm, only this machine: not a simulator, not Mac Catalyst
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=macOS"]) == nil)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=iOS Simulator,name=iPhone 16"])?
            .contains(refusedHere) == true)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=macOS,variant=Mac Catalyst"])?
            .contains(refusedHere) == true)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm"]) == nil)
        #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "macOS"]) == nil)
        // Linux's branches of `#if` only where the tests run on Linux
        let linux = refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=Linux"])
        if Run.onMacOS {
            #expect(linux?.contains("runs the tests on this Mac: leave out --destination, or give 'platform=macOS'") == true)
        } else {
            #expect(linux == nil)
            #expect(refusal(["run", "--package", ".", "--runner", "swiftpm", "--destination", "platform=iOS Simulator"])?
                .contains("runs the tests on this machine: leave out --destination, or give 'platform=macOS'") == true)
        }
        #expect(refusal(["run", "--project", "A.xcodeproj", "--scheme", "S", "--runner", "swiftpm"])?
            .contains("--runner swiftpm needs --package") == true)
        #expect(refusal(package + ["--runner", "swiftpm", "--select-tests", "auto"])?.contains("does not support") == true)
        #expect(refusal(package + ["--no-killer-suites-first"])?.contains("needs --select-tests reach") == true)
        #expect(refusal(package + ["--select-tests", "reach", "--no-killer-suites-first"]) == nil)
    }

    /// `--runner swiftpm` evaluates `#if` for macOS, and on Linux for Linux too when it is given as the destination.
    @Test func swiftPMEvaluatesIfConfigForMacOSOrForLinuxOnLinux() {
        #expect(Run.swiftPMPlatforms(onMacOS: true) == [TargetPlatform(os: "macOS")])
        #expect(Run.swiftPMPlatforms(onMacOS: false) == [TargetPlatform(os: "macOS"), TargetPlatform(os: "Linux")])
        // A run for Linux is a series of its own in --history; the others keep theirs
        #expect(Run.historyPlatform(TargetPlatform(os: "Linux")) == ["platform Linux"])
        #expect(Run.historyPlatform(TargetPlatform(os: "macOS")).isEmpty)
        #expect(Run.historyPlatform(TargetPlatform(os: "iOS", isSimulator: true)).isEmpty)
        #expect(Run.historyPlatform(nil).isEmpty)
    }

    /// `list --destination` takes the forms that `run` takes; a platform that is not known stops it with the forms.
    @Test func listTakesADestinationOfRun() throws {
        #expect(refusal(["list", "--destination", "platform=Linux", "A.swift"]) == nil)
        #expect(refusal(["list", "--destination", "macOS", "A.swift"]) == nil)
        #expect(refusal(["list", "A.swift"]) == nil)
        #expect(refusal(["list", "--destination", "Linux", "A.swift"])?.contains("without `=`, only macOS and a simulator's UDID") == true)
        #expect(refusal(["list", "--destination", "platform=Plan 9", "A.swift"])?.contains("its platform is not known") == true)
        #expect(try List.parse(["--destination", "platform=Linux", "A.swift"]).platform() == TargetPlatform(os: "Linux"))
        #expect(try List.parse(["--destination", "macOS", "A.swift"]).platform() == TargetPlatform(os: "macOS"))
        #expect(try List.parse(["A.swift"]).platform() == nil)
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
    /// Each parse has its own invocation: two profiles, a run without one, a plan, a parse that fails and the run
    /// that a plan checks share no option, warning, default or argument, in one process (#478). Each root has its own
    /// config file, given with --root, so that nothing depends on the current directory.
    @Test func everyParseKeepsItsOwnInvocation() throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-invocation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: parent) }
        do {
            let first = parent.appendingPathComponent("first"), second = parent.appendingPathComponent("second")
            for directory in [first, second] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            try "run:\n  package: .\n  runner: swiftpm\n  scheme: Lib\n  since: HEAD\n  schema: typo\nprofiles:\n  pr: {maxMutants: 5}\n"
                .write(to: first.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)
            try "profiles:\n  nightly: {package: ., runner: swiftpm, scheme: Lib, timeLimit: 3h}\n"
                .write(to: second.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)

            let pr = try #require(try XCMutate.parse(["run", "--root", first.path, "--profile", "pr", "--", "--since=Example.swift", "with space.swift"]) as? Run)
            let nightly = try #require(try XCMutate.parse(["run", "--root", second.path, "--profile", "nightly", "--since", "main"]) as? Run)
            let plain = try #require(try XCMutate.parse(["run", "--root", second.path, "--package", ".", "--runner", "swiftpm"]) as? Run)
            #expect(throws: (any Error).self) { try XCMutate.parse(["run", "--root", first.path, "--profile", "missing"]) }
            let plan = try #require(try XCMutate.parse(["plan", "--root", first.path, "--json", "--", "--since=Example.swift"]) as? Plan)

            // The profile's values, the files after `--` byte for byte, and the file's base
            #expect(pr.target.since == "HEAD" && pr.limits.maxMutants == 5 && pr.target.files == ["--since=Example.swift", "with space.swift"])
            #expect(pr.invocation.expansion.profile == "pr" && pr.invocation.expansion.overridden.isEmpty)
            #expect(pr.invocation.expansion.warnings.count == 1 && pr.invocation.expansion.warnings[0].contains("`schema`"))
            #expect(pr.invocation.typed == ["--root", first.path, "--profile", "pr", "--", "--since=Example.swift", "with space.swift"])
            #expect(nightly.target.since == "main" && nightly.limits.maxMutants == nil && nightly.limits.timeLimit == "3h")
            #expect(nightly.invocation.expansion.profile == "nightly" && nightly.invocation.expansion.warnings.isEmpty)
            #expect(nightly.invocation.expansion.sources == ["package": "profile nightly", "runner": "profile nightly", "scheme": "profile nightly", "timeLimit": "profile nightly"])
            // The second file has no `run` object: nothing of it is used without its profile
            #expect(plain.invocation.expansion.arguments.isEmpty && plain.invocation.expansion.sources.isEmpty && plain.invocation.expansion.profile == nil)
            #expect(plan.invocation.typed == ["--root", first.path, "--json", "--", "--since=Example.swift"] && plan.invocation.expansion.values["since"] == "HEAD")

            // The record of each run is made from its own invocation, after the others were parsed: a value of the
            // file's `run` object is left out of the command that reproduces the run, one of a profile is written out
            let reproduction = { (run: Run, root: URL) in run.reproduction(cwd: root, rootURL: root).projectArguments }
            #expect(!reproduction(pr, first).contains("--scheme"))
            #expect(reproduction(nightly, second).contains("--scheme"))
            #expect(reproduction(plain, second) == ["--package", ".", "--runner", "swiftpm"])
        }
    }

    /// The options that find the config file are read in both spellings (`--root dir` and `--root=dir`), and an
    /// option left without its value at the end of the options is no value at all (the parser then reports it).
    @Test func theConfigOptionsAreReadInBothSpellingsAndWithoutAValue() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-prepare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "profiles:\n  pr: {package: ., runner: swiftpm, scheme: Lib, maxMutants: 5}\n"
            .write(to: root.appendingPathComponent("xcmutate.yml"), atomically: true, encoding: .utf8)

        let joined = try XCMutate.prepare(["run", "--root=\(root.path)", "--profile=pr"])
        #expect(joined.expansion.profile == "pr" && joined.expansion.values["maxMutants"] == "5")
        // `--profile` last: no profile is chosen, and nothing is read past the options
        let bare = try XCMutate.prepare(["plan", "--root", root.path, "--profile"])
        #expect(bare.expansion.profile == nil && bare.expansion.arguments.isEmpty)
        let beforeFiles = try XCMutate.prepare(["plan", "--root", root.path, "--profile", "--", "pr"])
        #expect(beforeFiles.expansion.profile == nil)
        #expect(throws: (any Error).self) { try XCMutate.parse(["plan", "--root", root.path, "--profile"]) }
    }
}

/// The profiles that `init` writes are read back by the parser of `run`, with its rules (#482): for each choice
/// (shared processes with restore, the selection by reach alone, every mutant against all tests, SwiftPM), the file
/// parses, holds the options chosen, and never asks for an impact map without --select-tests reach.
@Suite struct InitProfileParsingTests {
    func trial(seconds: Double, processes: Int = 1, restored: Int? = nil) -> ProjectSetup.Trial {
        var trial = ProjectSetup.Trial(exitCode: 0)
        for index in 0..<10 { trial.results["k\(index)"] = index < 8 ? "Killed" : "NotReached" }
        trial.statuses = trial.results
        trial.testCount = 100
        trial.baselineSeconds = 60
        trial.phaseSeconds = seconds
        trial.executed = 8
        trial.mutants = 10
        trial.secondsPerMutant = seconds / 8
        trial.sharedProcesses = processes
        trial.restoredStates = restored
        trial.restoreFallbacks = restored.map { _ in 0 }
        return trial
    }

    /// The arguments of `profile` in the file that `init` writes for `recommendation`, as `run` gets them, and the
    /// usage error that parsing them ends with (nil when they parse).
    func parsed(_ recommendation: ProjectSetup.Recommendation, profile: String) throws -> (arguments: [String], refusal: String?) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-init-profiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("xcmutate.yml")
        try ProjectSetup.output(recommendation, target: file, legacy: nil).text.write(to: file, atomically: true, encoding: .utf8)
        let arguments = try RunProfile.expand(configAt: file, profile: profile, given: ["run"]).arguments
        do {
            _ = try XCMutate.parseAsRoot(XCMutate.rewrittenArguments(["run"] + arguments))
            return (arguments, nil)
        } catch {
            return (arguments, XCMutate.message(for: error))
        }
    }

    func value(_ option: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: option).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }

    // On Linux `run` refuses --select-tests reach and the simulator destinations that these profiles hold
    #if os(macOS)
    @Test func everyChoiceOfInitParsesAsARun() throws {
        var facts = ProjectSetup.Facts(container: ("project", "App.xcodeproj"), scheme: "App", destination: "id=0000-AAAA", isSimulator: true)
        facts.cores = 4
        facts.memoryGB = 8
        facts.appHosted = true
        facts.defaultBranch = "origin/main"
        facts.impactMap = (".build/xcmutate/impact.json", "in .build, which git ignores")
        let fastOptions = ["--select-tests", "reach", "--shared-process", "--confirm-kills", "restore"]
        let plain = trial(seconds: 400)
        var differing = trial(seconds: 50)
        differing.results["k0"] = "Survived"
        differing.statuses["k0"] = "Survived"
        let choices: [(name: String, recommendation: ProjectSetup.Recommendation, reach: Bool, shared: String?, restore: Bool)] = [
            ("shared and restore", ProjectSetup.recommend(facts: facts, plain: plain, fast: trial(seconds: 50, restored: 3), fastOptions: fastOptions), true, "auto", true),
            ("reach alone", ProjectSetup.recommend(facts: facts, plain: plain, fast: differing, fastOptions: fastOptions, reach: trial(seconds: 200)), true, nil, false),
            ("all tests", ProjectSetup.recommend(facts: facts, plain: plain, fast: differing, fastOptions: fastOptions, reach: trial(seconds: 500)), false, nil, false),
        ]
        for c in choices {
            for profile in ["pr", "nightly"] {
                let (arguments, refusal) = try parsed(c.recommendation, profile: profile)
                #expect(refusal == nil, "\(c.name) \(profile): \(refusal ?? "")")
                #expect((value("--select-tests", in: arguments) == "reach") == c.reach, "\(c.name) \(profile): \(arguments)")
                // The map needs the selection by reach: written with it on the nightly profile, never without it
                #expect(arguments.contains("--write-impact-map") == (c.reach && profile == "nightly"), "\(c.name) \(profile): \(arguments)")
                // One worker on this Mac: the nightly profile keeps restore too
                #expect(arguments.contains("--confirm-kills") == c.restore, "\(c.name) \(profile): \(arguments)")
                if profile == "pr" {
                    // The profile writes the shared mode as RunProfile hands it on: auto, or off from `run`
                    #expect(arguments.contains(c.shared == "auto" ? "--shared-process-auto" : "--shared-process-off"), "\(c.name): \(arguments)")
                    #expect(value("--since", in: arguments) == "origin/main", "\(c.name): \(arguments)")
                }
            }
        }
        // SwiftPM on macOS: no map in any case, and the profiles parse
        var package = ProjectSetup.Facts(container: ("package", "."), scheme: "", destination: "platform=macOS", isSimulator: false)
        package.runner = .swiftpm
        package.defaultBranch = "origin/main"
        for reach in [trial(seconds: 200), trial(seconds: 500)] {
            let recommendation = ProjectSetup.recommend(facts: package, plain: plain, fast: differing, fastOptions: ["--select-tests", "reach", "--shared-process"], reach: reach)
            for profile in ["pr", "nightly"] {
                let (arguments, refusal) = try parsed(recommendation, profile: profile)
                #expect(refusal == nil && !arguments.contains("--write-impact-map"), "swiftpm \(profile): \(refusal ?? "") \(arguments)")
            }
        }
    }
    #endif
}
