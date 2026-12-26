import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("実行部品（シミュレータ不要）")
struct RunnerTests {
    @Test func parsesCompilerErrorsFromBuildLog() {
        let log = """
        CompileSwift normal arm64 /work/src/A.swift
        /work/src/A.swift:12:30: error: referencing operator function '!=' requires that 'Token' conform to 'BinaryInteger'
        /work/src/A.swift:12:30: error: referencing operator function '!=' requires that 'Token' conform to 'BinaryInteger'
        /work/src/B.swift:3:1: warning: unused variable
        /work/src/Dir With Space/C.swift:7:2: error: missing return
        error: Filename "X.swift" used twice
        """
        let errors = CompilerDiagnostic.errors(inLog: log)
        #expect(errors.map { "\($0.path):\($0.line):\($0.column)" } == ["/work/src/A.swift:12:30", "/work/src/Dir With Space/C.swift:7:2"])
    }

    @Test func readsTraceFile() throws {
        let url = Scratch.unique("trace")
        try "R 1\nR 2\nA 3\ngarbage\nR 4\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = Trace.read(url)
        #expect(trace.reached == [1, 2, 3, 4])
        #expect(trace.activated == [3])
        #expect(Trace.read(url.appendingPathExtension("missing")).reached.isEmpty)
    }

    @Test func crashDetectionInSummary() {
        let crash = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                failures: [.init(test: "T/test()", message: "SampleApp (1234) encountered an error (Crash: SampleApp at TestKinds.element)")])
        #expect(crash.hasCrash)
        let assertion = TestSummary(result: "Failed", totalTestCount: 3, passedTests: 2, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                    failures: [.init(test: "T/test()", message: "XCTAssertEqual failed: (\"1\") is not equal to (\"0\")")])
        #expect(!assertion.hasCrash)
    }

    @Test func simulatorUDIDFromDestination() {
        let options = XcodeOptions(container: [], scheme: nil, destination: "platform=iOS Simulator,id=ABC-123", testPlan: nil,
                                   extraBuildArguments: [], extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        #expect(Xcode(options: options, derivedData: URL(fileURLWithPath: "/tmp")).simulatorUDID == "ABC-123")
    }

    /// `--runner swiftpm` uses no destination (on Linux the default `platform=macOS` would be wrong): messages name
    /// `swift test` and the worker's build directory instead.
    @Test func swiftPMRunsAreNotNamedByADestination() {
        var options = XcodeOptions(container: [], scheme: nil, destination: "platform=macOS", testPlan: nil,
                                   extraBuildArguments: [], extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        #expect(Xcode(options: options, derivedData: URL(fileURLWithPath: "/tmp")).placeDescription == "platform=macOS")
        options.runner = .swiftpm
        var worker = Xcode(options: options, derivedData: URL(fileURLWithPath: "/tmp"))
        #expect(worker.placeDescription == "swift test")
        worker.scratchName = "SwiftPM-w1"
        #expect(worker.placeDescription == "swift test, build directory SwiftPM-w1")
    }

    @Test func subprocessTimeoutKillsProcessGroup() throws {
        let log = Scratch.unique("sub", suffix: ".log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        // 子プロセスの孫（sleep）までグループごと止まること
        let outcome = try Subprocess.run(["/bin/sh", "-c", "sleep 30 & sleep 30; echo never"], logPath: log, timeout: 1, interruptedBy: nil)
        #expect(outcome.timedOut)
        // SIGTERM is enough: the child does not inherit "ignore SIGTERM", so there is no wait for SIGKILL
        #expect(outcome.duration < 3)
        let ok = try Subprocess.run(["/bin/sh", "-c", "echo hello; exit 3"], logPath: log, interruptedBy: nil)
        #expect(ok.status == 3)
        #expect(!ok.timedOut)
        #expect(try String(contentsOfFile: log, encoding: .utf8) == "hello\n")
    }

    /// A child that ignores SIGTERM itself is killed after the grace period, or at once when nothing it writes is needed.
    @Test func aChildThatIgnoresSIGTERMIsKilled() throws {
        let log = Scratch.unique("sub", suffix: ".log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let stubborn = ["/bin/sh", "-c", "trap '' TERM; sleep 30 & wait"]
        let graceful = try Subprocess.run(stubborn, logPath: log, timeout: 0.5, stop: .graceful(seconds: 1), interruptedBy: nil)
        #expect(graceful.timedOut)
        #expect(graceful.duration > 1.4 && graceful.duration < 4, "\(graceful.duration)")
        let immediate = try Subprocess.run(stubborn, logPath: log, timeout: 0.5, stop: .immediate, interruptedBy: nil)
        #expect(immediate.timedOut)
        #expect(immediate.duration < 1.5, "\(immediate.duration)")
        #expect(immediate.status == 128 + SIGKILL)
    }

    /// The tool ignores SIGINT, SIGTERM and SIGHUP in itself (it handles them through Dispatch). A child must
    /// not inherit that, or the signals that stop it do nothing. This runs in a process of its own (`/bin/sh` with
    /// the signals ignored, which starts the test's command through the tool's own spawn is not possible), so the
    /// check is on the disposition that a child reports: `trap` lists nothing as ignored.
    @Test func childrenGetTheDefaultSignalActions() throws {
        let log = Scratch.unique("sub", suffix: ".log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        // Ignore the signals in this process for the length of the spawn, as `InterruptHandler.install(routingTo:)` does
        let signals = [SIGTERM, SIGHUP]
        let previous = signals.map { signal($0, SIG_IGN) }
        defer { for (sig, handler) in zip(signals, previous) { signal(sig, handler) } }
        // A shell started with a signal ignored cannot trap or reset it and keeps ignoring it: SIGTERM would not end it
        let outcome = try Subprocess.run(["/bin/sh", "-c", "sleep 30"], logPath: log, timeout: 0.5, stop: .graceful(seconds: 20), interruptedBy: nil)
        #expect(outcome.timedOut)
        #expect(outcome.duration < 3, "SIGTERM did not stop the child: \(outcome.duration)s")
    }

    /// A child gets this process's environment with the given variables over it, unless it is to get those alone.
    @Test func childrenGetThisProcesssEnvironmentUnlessToldOtherwise() throws {
        let log = Scratch.unique("sub", suffix: ".log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        let script = ["/bin/sh", "-c", "echo \"${HOME-unset} $EXTRA\""]
        #expect(try Subprocess.run(script, environment: ["EXTRA": "x"], logPath: log, interruptedBy: nil).status == 0)
        #expect(try String(contentsOfFile: log, encoding: .utf8) == "\(home) x\n")
        func spawned(_ child: RunningProcess) throws -> String {
            while child.poll() == nil { usleep(10_000) }
            return try String(contentsOfFile: log, encoding: .utf8)
        }
        #expect(try spawned(Subprocess.spawn(script, environment: ["EXTRA": "x"], logPath: log)) == "\(home) x\n")
        #expect(try spawned(Subprocess.spawn(script, environment: ["EXTRA": "x"], logPath: log, inheritsEnvironment: false)) == "unset x\n")
    }

    /// The line of the log that says what went wrong is shown, with what to do about it where that is known.
    @Test func aBuildFailureShowsWhatXcodebuildSaid() {
        let scheme = RunSession.buildFailureWithoutCompilerErrors(log: """
        Command line invocation:
            /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild build-for-testing -scheme NoSuchScheme
        xcodebuild: error: The project named "StockKit" does not contain a scheme named "NoSuchScheme". The "-list" option can be used to find the names of the schemes in the project.
        """)
        #expect(scheme.contains("does not contain a scheme named \"NoSuchScheme\""))
        #expect(scheme.contains("Check --scheme"))
        #expect(scheme.contains("<name>-Package"))
        #expect(!scheme.contains("signing"))
        #expect(!scheme.contains("With --package"))
        // #185: a scheme of a workspace that was removed from beside the package: not a scheme of the package
        let besidePackage = RunSession.buildFailureWithoutCompilerErrors(log: "xcodebuild: error: The workspace named \"Kit\" does not contain a scheme named \"KitApp\".\n", removedBesidePackage: ["Kit.xcworkspace"])
        #expect(besidePackage.contains("it removed Kit.xcworkspace beside Package.swift from its copy") && besidePackage.contains("give --workspace or --project in place of --package"))
        #expect(!RunSession.buildFailureWithoutCompilerErrors(log: "error: Signing for \"App\" requires a development team.\n", removedBesidePackage: ["Kit.xcworkspace"]).contains("With --package"))
        let signing = RunSession.buildFailureWithoutCompilerErrors(log: "error: Signing for \"App\" requires a development team. Select a development team in the Signing & Capabilities editor. (in target 'App')\n** TEST BUILD FAILED **\n")
        #expect(signing.contains("CODE_SIGNING_ALLOWED=NO"))
        // Without Xcode (only the Command Line Tools, or a developer directory that does not exist)
        for log in ["xcrun: error: missing DEVELOPER_DIR path: /nonexistent\n",
                    "xcode-select: error: tool 'xcodebuild' requires Xcode, but active developer directory '/Library/Developer/CommandLineTools' is a command line tools instance\n"] {
            let missing = RunSession.buildFailureWithoutCompilerErrors(log: log)
            #expect(missing.contains("Xcode was not found"))
            #expect(missing.contains("xcode-select -s"))
        }
        let packages = RunSession.buildFailureWithoutCompilerErrors(log: "xcodebuild: error: Could not resolve package dependencies:\n  Authentication failed\n")
        #expect(packages.contains("--package-cache"))
        // #174: package macros that were not trusted: no compiler error, and the option for a run and for the config file
        #expect(CompilerDiagnostic.errors(inLog: InitAndTimingTests.untrustedMacrosLog).isEmpty)
        let macros = RunSession.buildFailureWithoutCompilerErrors(log: InitAndTimingTests.untrustedMacrosLog)
        #expect(macros.contains("PerceptionMacros") && macros.contains("have not been trusted on this machine"))
        #expect(macros.contains("Pass --build-arg=-skipMacroValidation, or write `buildArg: -skipMacroValidation` into `run`") && !macros.contains("Give init"))
        let withCompiler = RunSession.buildFailureWithoutCompilerErrors(log: InitAndTimingTests.untrustedMacrosWithCompilerErrorsLog)
        #expect(withCompiler.hasPrefix("build-for-testing failed (package macros were not enabled; not caused by a mutant):\n    /w/SourcePackages/checkouts/swift-case-paths"))
        #expect(withCompiler.contains("Pass --build-arg=-skipMacroValidation"))
        // Without macros, the last five error lines, where xcodebuild says what stopped it
        let many = RunSession.buildFailureWithoutCompilerErrors(log: (1...7).map { "error: step \($0) failed\n" }.joined())
        #expect(!many.contains("step 2 failed") && many.contains("step 3 failed") && many.contains("step 7 failed"))
        // A destination that names no device here: which one, where it came from, and how to name a simulator
        let log = "xcodebuild: error: Unable to find a destination matching the provided destination specifier:\n\t\t{ platform:iOS Simulator, OS:27.2, name:iPhone Duo }\n"
        let destination = RunSession.buildFailureWithoutCompilerErrors(log: log, destination: "platform=iOS Simulator,name=iPhone Duo,OS=27.2", destinationSource: "--profile pr in xcmutate.yml")
        #expect(destination.contains("The destination platform=iOS Simulator,name=iPhone Duo,OS=27.2 names no device that xcodebuild finds on this machine. It came from --profile pr in xcmutate.yml."))
        #expect(destination.contains("Pass --destination 'platform=iOS Simulator,name=<device name>'") && destination.contains("change the destination in the file"))
        #expect(destination.contains("xcrun simctl list devices available") && !destination.contains("id=<UDID>") && !destination.contains("GitHub"))
        // From the action, the input of the action is named
        let action = RunSession.buildFailureWithoutCompilerErrors(log: log, destination: "platform=iOS Simulator,name=iPhone Duo,OS=27.2", destinationSource: "--profile pr in xcmutate.yml", githubActions: true)
        #expect(action.contains("On GitHub Actions, write the simulator of the runner in the input destination of the action (destination: platform=iOS Simulator,name=<device name>): the action boots it"))
        // Given on the command line: how to name a simulator
        let typed = RunSession.buildFailureWithoutCompilerErrors(log: log, destination: "platform=iOS Simulator,name=Nope", destinationSource: "the command line", githubActions: true)
        #expect(typed.contains("Name a simulator by its device name, for example 'platform=iOS Simulator,name=iPhone 17 Pro'") && !typed.contains("It came from"))
        typealias Setting = RunReport.Settings.Setting
        #expect(RunSession.source(of: "destination", settings: nil) == "the command line")
        #expect(RunSession.source(of: "destination", settings: .init(file: "/r/xcmutate.yml", profile: "pr", fromFile: ["destination": Setting(value: "x", source: "profile pr")], overriddenByCommandLine: [])) == "--profile pr in xcmutate.yml")
        #expect(RunSession.source(of: "destination", settings: .init(file: "/r/xcmutate.yml", profile: nil, fromFile: ["destination": Setting(value: "x", source: "config")], overriddenByCommandLine: [])) == "`run` in xcmutate.yml")
        #expect(RunSession.source(of: "destination", settings: .init(file: "/r/xcmutate.yml", profile: "pr", fromFile: [:], overriddenByCommandLine: ["destination"])) == "the command line, which replaced the value in xcmutate.yml")
        let unknown = RunSession.buildFailureWithoutCompilerErrors(log: "note: something\n** TEST BUILD FAILED **\n")
        #expect(unknown.contains("the log names no error"))
    }

    /// The error lines that say a package's macro was not enabled are those with both "Macro" and "must be enabled
    /// before it can be used"; a message shows them first, each once, then the other errors, five lines at most.
    /// Without them it shows the last five errors.
    @Test func theLinesAboutMacrosThatWereNotEnabledComeFirst() {
        let macro1 = "/w/Package.swift:PACKAGE-TARGET:AMacros: error: Macro “AMacros” from package “a” must be enabled before it can be used"
        let macro2 = "/w/Package.swift:PACKAGE-TARGET:BMacros: error: Macro “BMacros” from package “b” must be enabled before it can be used"
        let log = [macro1, "error: Macro expansion of #warning failed", "error: Plugin “Lint” must be enabled before it can be used", macro2, macro1, "** TEST BUILD FAILED **"]
            .joined(separator: "\n")
        #expect(RunSession.untrustedMacroLines(inLog: log) == [macro1, macro2])
        let errors = ["error: one", macro1, "error: two", macro2, "error: three", "error: four", "error: five"]
        #expect(RunSession.shownErrorLines(errors, macros: [macro1, macro2]) == [macro1, macro2, "error: one", "error: two", "error: three"])
        #expect(RunSession.shownErrorLines(errors, macros: []) == ["error: two", macro2, "error: three", "error: four", "error: five"])
    }

    /// A scheme with several test plans: the file of this build is used, and the others are reported.
    @Test func theXctestrunOfThisBuildIsChosen() throws {
        try withTemporaryDirectory { directory in
            let products = directory.appendingPathComponent("Build/Products")
            try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
            func make(_ name: String, age: TimeInterval) throws -> URL {
                let url = products.appendingPathComponent(name)
                try Data("x".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
                return url
            }
            _ = try make("App_Old_iphonesimulator17.0-arm64.xctestrun", age: 86_400)
            let unit = try make("App_Unit_iphonesimulator18.0-arm64.xctestrun", age: 20)
            let full = try make("App_Full_iphonesimulator18.0-arm64.xctestrun", age: 10)
            func xcode(plan: String?) -> Xcode {
                Xcode(options: XcodeOptions(container: [], scheme: "App", destination: "id=X", testPlan: plan, extraBuildArguments: [], extraTestArguments: [],
                                            onlyTesting: [], skipTesting: [], buildSettings: []), derivedData: directory)
            }
            let start = Date().addingTimeInterval(-60)
            // No plan named: the newest file of this build, and the other file of this build is reported (not the old one)
            let chosen = xcode(plan: nil).xctestrun(since: start)
            #expect(chosen.chosen?.lastPathComponent == full.lastPathComponent)
            #expect(chosen.others.map(\.lastPathComponent) == [unit.lastPathComponent])
            // A plan named: its file, nothing to report
            let named = xcode(plan: "Unit").xctestrun(since: start)
            #expect(named.chosen?.lastPathComponent == unit.lastPathComponent)
            #expect(named.others.isEmpty)
            // Nothing from this build (the build was up to date): the newest of what is there
            #expect(xcode(plan: nil).xctestrun(since: Date()).chosen?.lastPathComponent == full.lastPathComponent)
            #expect(xcode(plan: nil).xctestrun()?.lastPathComponent == full.lastPathComponent)
        }
    }

    @Test func workCopyContainsOnlyTrackedAndUntrackedFiles() throws {
        let fm = FileManager.default
        let base = Scratch.unique("wc")
        let repo = base.appendingPathComponent("repo")
        try fm.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try "a".write(to: repo.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
        try ".build/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: repo.appendingPathComponent(".build"), withIntermediateDirectories: true)
        try "x".write(to: repo.appendingPathComponent(".build/junk"), atomically: true, encoding: .utf8)
        _ = try Subprocess.capture(["git", "-C", repo.path, "init", "-q"], interruptedBy: nil)
        _ = try Subprocess.capture(["git", "-C", repo.path, "add", "Sources/A.swift", ".gitignore"], interruptedBy: nil)
        try "b".write(to: repo.appendingPathComponent("Sources/B.swift"), atomically: true, encoding: .utf8)  // 未追跡
        let copy = base.appendingPathComponent("copy")
        let count = try WorkCopy.create(from: repo, to: copy, interruptedBy: nil)
        #expect(count == 3)
        #expect(fm.fileExists(atPath: copy.appendingPathComponent("Sources/B.swift").path))
        #expect(!fm.fileExists(atPath: copy.appendingPathComponent(".build/junk").path))
        #expect(!fm.fileExists(atPath: copy.appendingPathComponent(".git").path))
    }

    @Test func reportsAndScore() throws {
        let source = "func f(_ a: Int) -> Bool {\n    a > 0 && a < 9\n}\n"
        let dir = Scratch.unique("rep")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try source.write(to: dir.appendingPathComponent("F.swift"), atomically: true, encoding: .utf8)
        let mutants = FileProcessor(options: basicOperatorOptions).process(source: source, file: "F.swift", firstID: 0).mutants
        #expect(mutants.count == 3)
        let statuses: [MutantStatus] = [.killed, .survived, .notReached]
        let results = zip(mutants, statuses).map { MutantResult(mutant: $0, status: $1, killedBy: [], durationSeconds: 1, attempts: 1, detail: nil) }
            + [MutantResult(mutant: mutants[0], status: .runnerError, killedBy: [], durationSeconds: 1, attempts: 2, detail: "x")]
        let report = RunReport(scope: "all", root: dir.path, files: ["F.swift"], skippedFiles: [:], baseline: nil,
                               durations: RunDurations(), results: results, ignored: [], warnings: [])
        #expect(report.score == 1.0 / 3.0)
        #expect(report.counts == ["Killed": 1, "Survived": 1, "NotReached": 1, "RunnerError": 1])

        let agent = AgentReport(report: report)
        #expect(agent.gaps.map(\.gap) == ["notDetected", "notReached"])
        #expect(agent.scopes.count == 1)
        #expect(agent.scopes.first?.startLine == 1)
        #expect(agent.scopes.first?.endLine == 3)
        #expect(agent.scopes.first?.source == "    1| func f(_ a: Int) -> Bool {\n    2|     a > 0 && a < 9\n    3| }")
        #expect(agent.fixes["notReached"]?.hasPrefix("No test executes") == true)
        #expect(agent.warnings.contains { $0.kind == "runnerError" })
        let text = TextReport.render(report)
        #expect(text.contains("mutation score: 33.3%"))
        #expect(text.contains("key: \(mutants[1].key)"))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: report))) as? [String: Any]
        #expect(json?["score"] as? Double == 1.0 / 3.0)
        #expect((json?["results"] as? [Any])?.count == 4)
        // The settings that made the mutants, which test-only-impact-map compares with those of the map's run
        #expect(json?["generator"] == nil)
        var withSettings = report
        withSettings.generator = ["operators default", "platform iOS simulator"]
        let settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(JSONReport(report: withSettings))) as? [String: Any]
        #expect(settings?["generator"] as? [String] == ["operators default", "platform iOS simulator"])
    }
}
