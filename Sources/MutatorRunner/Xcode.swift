import Foundation
import MutatorCore

/// What builds and runs the tests.
public enum TestRunner: String, Sendable {
    /// `xcodebuild build-for-testing` and `test-without-building`.
    case xcodebuild
    /// `swift build --build-tests` and `swift test --skip-build` in the package directory (`--runner swiftpm`).
    case swiftpm
}

/// How xcodebuild is invoked (the arguments passed by the user).
public struct XcodeOptions: Sendable {
    /// What builds and runs the tests.
    public var runner: TestRunner = .xcodebuild
    /// `-project <path>` or `-workspace <path>` (converted to an absolute path inside the work copy).
    public var container: [String]
    public var scheme: String?
    public var destination: String
    public var testPlan: String?
    /// Arguments added only to build-for-testing.
    public var extraBuildArguments: [String]
    /// Arguments added only to test-without-building.
    public var extraTestArguments: [String]
    public var onlyTesting: [String]
    public var skipTesting: [String]
    /// Build setting overrides (`KEY=VALUE`).
    public var buildSettings: [String]
    /// SwiftPM package (`--package`): runs build-for-testing in this directory, without `-project` / `-workspace`.
    public var workingDirectory: String?

    public init(container: [String], scheme: String?, destination: String, testPlan: String?,
                extraBuildArguments: [String], extraTestArguments: [String],
                onlyTesting: [String], skipTesting: [String], buildSettings: [String], workingDirectory: String? = nil) {
        self.container = container
        self.scheme = scheme
        self.destination = destination
        self.testPlan = testPlan
        self.extraBuildArguments = extraBuildArguments
        self.extraTestArguments = extraTestArguments
        self.onlyTesting = onlyTesting
        self.skipTesting = skipTesting
        self.buildSettings = buildSettings
        self.workingDirectory = workingDirectory
    }
}

struct Xcode {
    var options: XcodeOptions
    var derivedData: URL
    /// Directory name, next to `derivedData`, that `test-without-building` uses for its own logs. One per worker:
    /// two invocations must not share it.
    var testDerivedDataName = "TestDerivedData"

    /// `--runner swiftpm`: the name of SwiftPM's build directory in the DerivedData of the work directory. Every worker
    /// has one of its own, since SwiftPM locks its build directory while `swift test` runs; the build is made in
    /// `SwiftPM`, and the other workers test from clones of it (`cloneScratchPath(from:)`).
    var scratchName = "SwiftPM"

    /// The stop of the run that the commands belong to: when that run is cut short, its builds and test runs are
    /// stopped. nil outside a run (the tool's tests).
    var stop: RunStop? = nil

    /// `--runner swiftpm`: what the runs of this run have learnt (the first run without mutants, the switch to
    /// `--parallel`, the Swift Testing tests of the runs without mutants). One per `RunSession`: copies of this value (the
    /// chosen tests, the workers) share it, and another session, even one of the same work directory, starts with its own.
    var lineState = SwiftPMLineState()
    /// The run that the commands belong to has been cut short.
    var isStopped: Bool { stop?.isStopped == true }

    /// Where the tests run, as messages name it: the destination, or with `--runner swiftpm`, which does not use one,
    /// `swift test` and the worker's build directory.
    var placeDescription: String {
        guard options.runner == .swiftpm else { return options.destination }
        return scratchName == "SwiftPM" ? "swift test" : "swift test, build directory \(scratchName)"
    }
    /// `--runner swiftpm`: SwiftPM's build directory (`--scratch-path`).
    var scratchPath: URL { derivedData.appendingPathComponent(scratchName) }

    /// `--runner swiftpm`: the directories where `swift build --build-tests` puts the test products. The build system
    /// that `swift build` uses by default writes to out/Products/<configuration> (`Debug` on macOS,
    /// `Debug-linux-x86_64` and the like on Linux), the native build system to <triple>/debug.
    static func swiftPMProductDirectories(scratchPath: URL) -> [URL] {
        let fm = FileManager.default
        func subdirectories(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        }
        let products = scratchPath.appendingPathComponent("out/Products")
        let configurations = subdirectories(products).filter { $0.lastPathComponent.hasPrefix("Debug") }
        // `Debug` first: the place the build system has always used on macOS
        let ordered = configurations.filter { $0.lastPathComponent == "Debug" } + configurations.filter { $0.lastPathComponent != "Debug" }
        return ordered + subdirectories(scratchPath).map { $0.appendingPathComponent("debug") }
    }

    /// The test products of one product directory: `<name>.xctest` (a bundle on macOS, an executable on Linux up to
    /// Swift 6.3), or on Linux from Swift 6.4 `<name>-test-runner`, the executable that runs the tests of the library
    /// `<name>.so`. The name and the product's file name, sorted by name.
    static func swiftPMTestProducts(in directory: URL) -> [(name: String, file: String)] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let bundles = files.filter { $0.hasSuffix(".xctest") }.map { (name: String($0.dropLast(".xctest".count)), file: $0) }
        if !bundles.isEmpty { return bundles.sorted { $0.name < $1.name } }
        let names = Set(files)
        return files.filter { $0.hasSuffix("-test-runner") }
            .map { String($0.dropLast("-test-runner".count)) }
            .filter { names.contains("\($0).so") }
            .map { (name: $0, file: "\($0).so") }
            .sorted { $0.name < $1.name }
    }

    /// `--runner swiftpm`: an `.xctestrun` file for the test products that `swift build --build-tests` made, as
    /// `xcodebuild build-for-testing` writes one for a package (format version 2, one configuration, the `xctest`
    /// agent as the host of every bundle). It is written next to the products' directory, which `__TESTROOT__` names.
    /// The tests themselves run with `swift test`; the file gives the names of the test targets (and on macOS the
    /// bundles that `--shared-process` loads). Nil when the build directory holds no test product.
    static func writeSwiftPMXctestrun(scratchPath: URL) -> URL? {
        for directory in swiftPMProductDirectories(scratchPath: scratchPath) {
            let products = swiftPMTestProducts(in: directory)
            guard !products.isEmpty else { continue }
            let root = directory.deletingLastPathComponent()
            let configuration = directory.lastPathComponent
            let targets: [[String: Any]] = products.map { product in
                [
                    "BlueprintName": product.name,
                    "ProductModuleName": product.name,
                    "TestBundlePath": "__TESTROOT__/\(configuration)/\(product.file)",
                    "TestHostPath": "__PLATFORMS__/MacOSX.platform/Developer/Library/Xcode/Agents/xctest",
                    "IsEnabled": true,
                    "EnvironmentVariables": [String: String](),
                    "CommandLineArguments": [String](),
                    "TestingEnvironmentVariables": [
                        "DYLD_LIBRARY_PATH": "__TESTROOT__/\(configuration):__PLATFORMS__/MacOSX.platform/Developer/usr/lib",
                        "DYLD_FRAMEWORK_PATH": "__TESTROOT__/\(configuration):__TESTROOT__/\(configuration)/PackageFrameworks:__PLATFORMS__/MacOSX.platform/Developer/Library/Frameworks",
                    ],
                ]
            }
            let plist: [String: Any] = [
                "__xctestrun_metadata__": ["FormatVersion": 2],
                "TestConfigurations": [["Name": "swift test", "IsEnabled": true, "TestTargets": targets]],
            ]
            let url = root.appendingPathComponent("xcmutate-swiftpm.xctestrun")
            guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
                  (try? data.write(to: url)) != nil else { return nil }
            return url
        }
        return nil
    }

    /// `--runner swiftpm`: why no `.xctestrun` was written after a build that succeeded, with the places that were
    /// searched and what they hold.
    static func missingSwiftPMTestProducts(scratchPath: URL) -> String {
        let fm = FileManager.default
        let directories = swiftPMProductDirectories(scratchPath: scratchPath).filter { fm.fileExists(atPath: $0.path) }
        let searched = directories.isEmpty
            ? "\(scratchPath.path)/out/Products/Debug* and \(scratchPath.path)/<triple>/debug (none of them exists)"
            : directories.map { directory in
                let files = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                return "\(directory.path) (\(files.isEmpty ? "empty" : files.prefix(8).joined(separator: ", ") + (files.count > 8 ? ", …" : "")))"
            }.joined(separator: "; ")
        return "swift build --build-tests succeeded but wrote no test product (<name>.xctest, or <name>-test-runner with <name>.so) to SwiftPM's build directory. Searched: \(searched). Does the package have a test target?"
    }

    /// `--runner swiftpm`: makes this worker's build directory a copy of `source`'s, as an APFS clone (no data is copied).
    func cloneScratchPath(from source: Xcode) throws {
        guard scratchPath != source.scratchPath else { return }
        try? FileManager.default.removeItem(at: scratchPath)
        #if os(macOS)
        let copy = ["/bin/cp", "-cR"]
        #else
        // GNU cp: a reflink where the file system has them (Btrfs, XFS), else a plain copy
        let copy = ["cp", "-R", "--reflink=auto"]
        #endif
        let result = try Subprocess.capture(copy + [source.scratchPath.path, scratchPath.path], timeout: 600, interruptedBy: stop)
        guard result.status == 0 else { throw RunError.stage("workers", "the build directory could not be copied for a worker: \(result.output)", log: nil) }
    }

    func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome {
        try? FileManager.default.removeItem(at: resultBundle)
        if options.runner == .swiftpm {
            let args = ["swift", "build", "--build-tests", "--scratch-path", scratchPath.path] + options.extraBuildArguments
            return try Subprocess.run(args, cwd: options.workingDirectory, logPath: log.path, interruptedBy: stop)
        }
        var args = ["xcodebuild", "build-for-testing"] + options.container
        if let scheme = options.scheme { args += ["-scheme", scheme] }
        args += ["-destination", options.destination]
        if let plan = options.testPlan { args += ["-testPlan", plan] }
        args += ["-derivedDataPath", derivedData.path, "-resultBundlePath", resultBundle.path]
        // Even if a target fails, continue with the rest that can be built. A single build then collects the errors of the mutants that
        // do not compile for all files and all targets at once (the same setting as Xcodebuild.swift in debugholic/litmus.
        // `-<user default>=<value>` applies only to that one xcodebuild invocation)
        args += ["-IDEBuildingContinueBuildingAfterErrors=YES"]
        // The index is not needed for running tests
        args += ["COMPILER_INDEX_STORE_ENABLE=NO"]
        args += options.extraBuildArguments + options.buildSettings
        return try Subprocess.run(args, cwd: options.workingDirectory, logPath: log.path, interruptedBy: stop)
    }

    /// The xctestrun created by build-for-testing (when a test plan is specified, the one containing its name).
    func xctestrun() -> URL? {
        xctestrun(since: nil).chosen
    }

    /// The `.xctestrun` file to use, and the other files it was chosen from (a scheme with several test plans
    /// produces one file per plan).
    /// - Parameter since: when the build started. Files that were last written before it come from an earlier
    ///   build (another test plan, another SDK) and are not candidates, unless nothing newer exists.
    func xctestrun(since: Date?) -> (chosen: URL?, others: [URL]) {
        // SwiftPM writes no .xctestrun: one is written for its test bundles (`--shared-process` reads it; the other
        // uses only need a file that stands for "the built tests")
        if options.runner == .swiftpm { return (Self.writeSwiftPMXctestrun(scratchPath: scratchPath), []) }
        let products = derivedData.appendingPathComponent("Build/Products")
        func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let files = ((try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "xctestrun" }
        var candidates = options.testPlan.map { plan in files.filter { $0.lastPathComponent.contains("_\(plan)_") } } ?? files
        if candidates.isEmpty { candidates = files }
        // A second of slack: file systems round modification times
        if let since {
            let fresh = candidates.filter { modified($0) >= since.addingTimeInterval(-1) }
            if !fresh.isEmpty { candidates = fresh }
        }
        let chosen = candidates.max { modified($0) < modified($1) }
        return (chosen, candidates.filter { $0 != chosen }.sorted { $0.lastPathComponent < $1.lastPathComponent })
    }

    func testWithoutBuilding(xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL, timeout: TimeInterval?,
                             watch: LogWatch? = nil) throws -> ProcessOutcome {
        try? FileManager.default.removeItem(at: resultBundle)
        if options.runner == .swiftpm { return try swiftTest(environment: environment, resultBundle: resultBundle, log: log, timeout: timeout) }
        let args = xcodebuildTestArguments(xctestrun: xctestrun, resultBundle: resultBundle)
        // A run that is out of time is stopped at once: its result bundle is not read (a Timeout is decided by the
        // record of the switch, which the helper flushes line by line), so there is nothing to wait for
        return try Subprocess.run(args, environment: environment, logPath: log.path, timeout: timeout, stop: .immediate, interruptedBy: self.stop, watch: watch)
    }

    /// The commands of one run of the tests, without the environment variables of the switches: for the messages of a
    /// run that did not end. `traced` is the run that records which tests reach which switches (`--select-tests reach`),
    /// which `swift test` makes in two commands.
    func testCommands(xctestrun: URL, resultBundle: URL, traced: Bool) -> [[String]] {
        guard options.runner == .swiftpm else { return [xcodebuildTestArguments(xctestrun: xctestrun, resultBundle: resultBundle)] }
        let (xctest, testing) = swiftTestArguments(resultBundle: resultBundle, traced: traced)
        return [xctest] + (testing.map { [$0] } ?? [])
    }

    private func xcodebuildTestArguments(xctestrun: URL, resultBundle: URL) -> [String] {
        var args = ["xcodebuild", "test-without-building", "-xctestrun", xctestrun.path,
                    "-destination", options.destination, "-collect-test-diagnostics", "never",
                    "-resultBundlePath", resultBundle.path,
                    // If not specified, a small folder is added to the default DerivedData (~/Library/Developer/Xcode/DerivedData) on every run
                    "-derivedDataPath", derivedData.deletingLastPathComponent().appendingPathComponent(testDerivedDataName).path,
                    // If parallel testing is enabled in the scheme or test plan, clones of the specified simulator are launched on their own
                    "-parallel-testing-enabled", "NO"]
        args += options.onlyTesting.map { "-only-testing:\($0)" }
        args += options.skipTesting.map { "-skip-testing:\($0)" }
        args += options.extraTestArguments
        return args
    }

    /// The `swift test` commands of one run: one, or with `traced` the XCTest one and then the Swift Testing one.
    private func swiftTestArguments(resultBundle: URL, traced: Bool) -> (first: [String], second: [String]?) {
        let filters = options.onlyTesting.flatMap { ["--filter", Self.swiftTestPattern(for: $0)] }
            + options.skipTesting.flatMap { ["--skip", Self.swiftTestPattern(for: $0)] }
        let base = ["swift", "test", "--skip-build", "--scratch-path", scratchPath.path]
        func command(_ arguments: [String]) -> [String] { base + arguments + filters + options.extraTestArguments }
        guard traced else {
            return (command((readsXCTestLines ? [] : ["--parallel", "-v"]) + ["--xunit-output", resultBundle.appendingPathComponent("tests.xml").path]), nil)
        }
        return (command(["--parallel", "-v", "--num-workers", "1", "--disable-swift-testing", "--xunit-output", resultBundle.appendingPathComponent("xctest.xml").path]),
                command(["--no-parallel", "--disable-xctest", "--xunit-output", resultBundle.appendingPathComponent("swift-testing.xml").path]))
    }

    /// Whether a run of `swift test` runs XCTest in one process and reads its lines (macOS), rather than one process
    /// per test with `--parallel` (Linux). On macOS each test process is started through `xctest` and takes long to
    /// start: 1,066 tests of SwiftFormat took 30 s in one process and 416 s with `--parallel` on a 3-core runner. On
    /// Linux the test processes start fast and run side by side: 517 tests of swift-argument-parser took 11 to 12 s in
    /// one process and 3 to 4 s with `--parallel` on a 4-core runner.
    static var readsXCTestLines: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    /// The start of the line that a log gets when XCTest's lines in a run without mutants could not be read and the
    /// tests ran again with `--parallel`.
    static let parallelRerunNote = "xcmutate: the run without mutants in one process did not pass"
    /// The start of the line that a log gets when XCTest's lines in a run with a mutant could not be read: RunnerError,
    /// with this line (without `xcmutate: `) as its detail.
    static let unreadableNote = "xcmutate: XCTest's lines do not tell what ran"
    /// The start of the line that a log gets when Swift Testing's result file is incomplete without a crash and cannot
    /// be rebuilt from its headers and the log (`SwiftPMResults.swiftTesting`, #621): RunnerError, with this line
    /// (without `xcmutate: `) as its detail.
    static let swiftTestingIncompleteNote = "xcmutate: Swift Testing's result file is incomplete"
    /// The lines that say why a run of `--runner swiftpm` gives no evidence.
    static let noEvidenceNotes = [unreadableNote, swiftTestingIncompleteNote]

    /// Appends to the log the line that says that Swift Testing's result file gives no evidence, when it does not.
    /// For a run that got no summary. True when it was appended.
    @discardableResult
    private func noteSwiftTestingWithoutEvidence(testing: URL, log: URL, text: String, crashLog: String? = nil, knownTests: [String: Set<String>]) -> Bool {
        guard case .noEvidence(let why) = SwiftPMResults.swiftTesting(testing, log: text, crashLog: crashLog, knownTests: knownTests) else { return false }
        let note = (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "xcmutate: \(why); no verdict without it; log: \(log.path)\n"
        // Appended: the log stays as the run wrote it
        if let handle = try? FileHandle(forWritingTo: log) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(note.utf8))
            try? handle.close()
        } else {
            try? (text + note).write(to: log, atomically: true, encoding: .utf8)
        }
        return true
    }
    private static let unreadableReasonPrefix = "XCTest's lines do not tell what ran: "

    /// The `swift test` command that runs XCTest with `--parallel`, one process per test, so that SwiftPM writes its
    /// result file: for a run whose XCTest lines cannot be read (`SwiftPMResults.ConsoleReading.unreadable`).
    private func swiftTestParallelArguments(resultBundle: URL) -> [String] {
        let filters = options.onlyTesting.flatMap { ["--filter", Self.swiftTestPattern(for: $0)] }
            + options.skipTesting.flatMap { ["--skip", Self.swiftTestPattern(for: $0)] }
        return ["swift", "test", "--skip-build", "--scratch-path", scratchPath.path, "--parallel", "-v", "--xunit-output",
                resultBundle.appendingPathComponent("parallel").appendingPathComponent("tests.xml").path] + filters + options.extraTestArguments
    }

    /// Whether this run reads XCTest's lines ([readsXCTestLines]): not when the arguments for `swift test` ask for
    /// `--parallel` themselves, since XCTest then writes no line for a test that passes.
    var readsXCTestLines: Bool {
        Self.readsXCTestLines && !options.extraTestArguments.contains { $0 == "--parallel" || $0 == "--num-workers" || $0.hasPrefix("--num-workers=") }
    }

    /// After a run in one process whose XCTest lines could not be read. A run with a mutant gets no verdict: the line
    /// that the log gets names the reason, and the result is RunnerError. Running it again with `--parallel` would need
    /// a limit and a run without mutants of that mode of its own. A run without mutants shows that the project's tests
    /// print such lines: it is made again with `--parallel` in the time it has left, whose result files decide, and
    /// every later run of this session uses `--parallel` at once, as before XCTest's lines were read.
    private func swiftTestAfterUnreadableLines(resultBundle: URL, log: URL, first: ProcessOutcome, reason: String, timeoutOfRun: TimeInterval?,
                                               isBaseline: Bool, variables: [String: String], state: SwiftPMLineState,
                                               run: ([String], URL, TimeInterval??) throws -> ProcessOutcome) throws -> ProcessOutcome {
        let firstText = (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let separated = firstText + (firstText.isEmpty || firstText.hasSuffix("\n") ? "" : "\n")
        // Only the first run without mutants (the baseline) decides the mode: the limits of the later runs come from it
        guard isBaseline else {
            // What the process printed last (a library that ends it with exit(1) says why) and the log, as for a run
            // that ended with a nonzero status and no failed test
            let printed = SwiftPMResults.lastOutput(firstText).map { "; it printed last: \"\($0)\"" } ?? ""
            let why = reason.hasPrefix(Self.unreadableReasonPrefix) ? String(reason.dropFirst(Self.unreadableReasonPrefix.count)) : reason
            try? (separated + "\(Self.unreadableNote) (\(why)); no verdict without them\(printed); log: \(log.path)\n")
                .write(to: log, atomically: true, encoding: .utf8)
            return first
        }
        state.parallelOnly = true
        let left = timeoutOfRun.map { $0 - first.duration }
        if let left, left <= 0 { return ProcessOutcome(status: -1, timedOut: true, duration: first.duration) }
        // The record of the switches is made again by this run
        if let trace = variables.first(where: { $0.key.hasPrefix(Instrumenter.traceEnvironmentVariable) && !$0.key.hasPrefix(Instrumenter.testTraceEnvironmentVariable) })?.value {
            try? Data().write(to: URL(fileURLWithPath: trace))
        }
        var outcome = try swiftTestParallel(resultBundle: resultBundle, log: log, timeout: .some(left), withoutMutants: true, run: run)
        let parallelText = (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        try? (separated + "\(Self.parallelRerunNote) (\(reason)): it runs again with --parallel, whose result files decide, and so do all later runs\n" + parallelText)
            .write(to: log, atomically: true, encoding: .utf8)
        outcome.duration += first.duration
        return outcome
    }

    /// A run with `--parallel`: one process per XCTest test, and SwiftPM's result files decide.
    private func swiftTestParallel(resultBundle: URL, log: URL, timeout: TimeInterval??, withoutMutants: Bool,
                                   run: ([String], URL, TimeInterval??) throws -> ProcessOutcome) throws -> ProcessOutcome {
        let parallel = resultBundle.appendingPathComponent("parallel")
        try FileManager.default.createDirectory(at: parallel, withIntermediateDirectories: true)
        let outcome = try run(swiftTestParallelArguments(resultBundle: resultBundle), log, timeout)
        guard !outcome.timedOut, !isStopped else { return outcome }
        let xctest = parallel.appendingPathComponent("tests.xml")
        writeParallelSummary(xctest: xctest, testing: SwiftPMResults.swiftTestingFile(for: xctest), resultBundle: resultBundle, log: log,
                             withoutMutants: withoutMutants)
        try? JSONEncoder().encode(SwiftPMResults.suites(xctest: xctest, testing: SwiftPMResults.swiftTestingFile(for: xctest)))
            .write(to: resultBundle.appendingPathComponent(SwiftPMResults.suitesFileName))
        return outcome
    }

    /// The summary of a run in which XCTest ran with `--parallel`, from SwiftPM's result files and XCTest's lines
    /// ([SwiftPMResults.parallelSummary]). When an XCTest test did not end (its process ended in the middle, `exit`)
    /// and no other test failed, the run passed or failed only as far as SwiftPM can tell: it gets no summary and a line
    /// in its log that says why ([unreadableNote]), which makes a run with a mutant RunnerError and stops a run without
    /// mutants. `record`: the file that holds XCTest's lines from the first switch on (the run that records the tests of
    /// `--select-tests reach`). `withoutMutants`: a run with every mutant off, whose Swift Testing targets are recorded
    /// ([testingModules]).
    private func writeParallelSummary(xctest: URL, testing: URL, resultBundle: URL, log: URL, record: URL? = nil, withoutMutants: Bool) {
        // Bytes that are not UTF-8 (a test that writes binary data) do not make the log unreadable
        let text = (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let recordText = record.flatMap { try? String(decoding: Data(contentsOf: $0), as: UTF8.self) }
        let modules = testingModules(testing: testing, withoutMutants: withoutMutants)
        let knownTests = lineState.testingTests
        let result = SwiftPMResults.parallelSummary(xctest: xctest, testing: testing, log: text, record: recordText,
                                                    testingModules: modules, knownTests: knownTests)
        if let (why, last) = result.noEvidence {
            let printed = last.map { "; it printed last: \"\($0)\"" } ?? ""
            let note = (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "\(Self.unreadableNote) (\(why)); no verdict without them\(printed); log: \(log.path)\n"
            // Appended: the log stays as the run wrote it
            if let handle = try? FileHandle(forWritingTo: log) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(note.utf8))
                try? handle.close()
            } else {
                try? note.write(to: log, atomically: true, encoding: .utf8)
            }
            return
        }
        if let summary = result.summary {
            try? JSONEncoder().encode(summary).write(to: resultBundle.appendingPathComponent(SwiftPMResults.summaryFileName))
        } else {
            // No summary because Swift Testing's result file gives no evidence (#621): that is the reason, read in the
            // lines that parallelSummary read
            let crashLog = SwiftPMResults.parallelCrashLog(xctest: xctest, testing: testing, log: text, testingModules: modules)
            noteSwiftTestingWithoutEvidence(testing: testing, log: log, text: text, crashLog: crashLog, knownTests: knownTests)
        }
    }

    /// The test targets of which this run selects a Swift Testing test that ran in a run without mutants of this
    /// session (the complete result files of such runs; a process that died leaves its target out). SwiftPM's line
    /// about the Swift Testing process of one of them is evidence of a crash when the result file holds none of its
    /// tests ([SwiftPMResults.withoutCrashLinesOfPassedTests]); a target without such a test would be missing from the
    /// file anyway.
    func testingModules(testing: URL, withoutMutants: Bool) -> Set<String> {
        let state = lineState
        if withoutMutants { state.addTestingTests(SwiftPMResults.testsOfCompleteFile(testing)) }
        return Self.selectedModules(state.testingTests, only: options.onlyTesting, skip: options.skipTesting)
    }

    /// The modules of which `--only-testing` (all when empty) and `--skip-testing` leave at least one of these tests
    /// (`Module.Suite/test()`, as `swift test --filter` matches them), as `swiftTestArguments` passes the options.
    static func selectedModules(_ tests: [String: Set<String>], only: [String], skip: [String]) -> Set<String> {
        func regex(_ identifier: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: swiftTestPattern(for: identifier)) }
        let onlyPatterns = only.map(regex)
        let skipPatterns = skip.map(regex)
        func matches(_ pattern: NSRegularExpression?, _ test: String) -> Bool {
            pattern?.firstMatch(in: test, range: NSRange(test.startIndex..., in: test)) != nil
        }
        return Set(tests.filter { _, tests in
            tests.contains { test in
                (only.isEmpty || onlyPatterns.contains { matches($0, test) }) && !skipPatterns.contains { matches($0, test) }
            }
        }.keys)
    }

    /// `swift test` with the switches of one run. The variables that `xcodebuild` passes on without their prefix
    /// `TEST_RUNNER_` are set as they are: `swift test` passes its environment to the test processes. The results are
    /// written as a summary into the result directory, where `TestSummary.load` reads them. Without the log watch of
    /// `xcodebuild` runs, only the limit of the whole run applies.
    private func swiftTest(environment: [String: String], resultBundle: URL, log: URL, timeout timeoutOfRun: TimeInterval?) throws -> ProcessOutcome {
        try FileManager.default.createDirectory(at: resultBundle, withIntermediateDirectories: true)
        // SwiftPM's lines `[n/m] Testing <test>` tell which test process wrote what with --parallel
        // (SwiftPMResults.parallelEnds); `lit` makes it write percentages instead
        var variables: [String: String] = ["SWIFTPM_TEST_RUNNER_PROGRESS_BAR": ""]
        for (key, value) in environment { variables[key.hasPrefix("TEST_RUNNER_") ? String(key.dropFirst("TEST_RUNNER_".count)) : key] = value }
        func run(_ command: [String], log: URL, timeout: TimeInterval?? = nil) throws -> ProcessOutcome {
            let outcome = try Subprocess.run(command, cwd: options.workingDirectory,
                                             environment: variables, logPath: log.path, timeout: timeout ?? timeoutOfRun, stop: .immediate, interruptedBy: self.stop)
            // With --parallel, SwiftPM starts each XCTest process in a process group of its own, which stopping
            // `swift test` does not reach: a test that never ends would go on running. Every test process runs a bundle
            // from this worker's build directory, so its path tells them apart from anything else on the Mac
            if outcome.timedOut || isStopped {
                _ = try? Subprocess.capture(["/usr/bin/pkill", "-KILL", "-f", NSRegularExpression.escapedPattern(for: scratchPath.path + "/")], timeout: 30, interruptedBy: nil)
            }
            return outcome
        }
        let outcome: ProcessOutcome
        let xctest: URL
        let testing: URL
        let traced = variables.keys.contains(where: { $0.hasPrefix(Instrumenter.testTraceEnvironmentVariable) })
        let commands = swiftTestArguments(resultBundle: resultBundle, traced: traced)
        // With --select-tests reach the run without mutants is traced and runs XCTest with --parallel, so it cannot show
        // whether XCTest's lines can be read: every run of the session keeps --parallel
        if traced, readsXCTestLines {
            let state = lineState
            if state.firstRunWithoutMutants() { state.parallelOnly = true }
        }
        if traced, let second = commands.second {
            // The run that records which tests reach which switches (--select-tests reach): the trace must show one
            // test at a time. XCTest runs with --parallel (its result file needs it) on one worker, which starts the
            // processes of its tests one after the other; then Swift Testing runs alone without parallelism.
            xctest = resultBundle.appendingPathComponent("xctest.xml")
            testing = resultBundle.appendingPathComponent("swift-testing.xml")
            let xctestLog = log.deletingPathExtension().appendingPathExtension("xctest.log")
            let testingLog = log.deletingPathExtension().appendingPathExtension("swift-testing.log")
            let first = try run(commands.first, log: xctestLog)
            var combined = first
            if !first.timedOut, !isStopped {
                let second = try run(second, log: testingLog)
                combined.status = first.status != 0 ? first.status : second.status
                combined.timedOut = second.timedOut
                combined.duration += second.duration
            }
            let text = [xctestLog, testingLog].compactMap { (try? Data(contentsOf: $0)).map { String(decoding: $0, as: UTF8.self) } }.joined(separator: "\n")
            try? text.write(to: log, atomically: true, encoding: .utf8)
            outcome = combined
        } else if readsXCTestLines {
            // XCTest runs in one process, and its lines in the log give the result of each test. Swift Testing follows
            // in a process of its own and writes its result file. When XCTest's lines cannot be read (a test printed
            // lines like them, the process ended in the middle without a signal), the tests run again with --parallel,
            // whose result files then decide
            xctest = resultBundle.appendingPathComponent("tests.xml")
            testing = SwiftPMResults.swiftTestingFile(for: xctest)
            let state = lineState
            let runParts: ([String], URL, TimeInterval??) throws -> ProcessOutcome = { try run($0, log: $1, timeout: $2) }
            let withMutant = variables.keys.contains { $0.hasPrefix(Instrumenter.environmentVariable) }
            if state.parallelOnly { return try swiftTestParallel(resultBundle: resultBundle, log: log, timeout: nil, withoutMutants: !withMutant, run: runParts) }
            let first = try run(commands.first, log: log)
            guard !first.timedOut, !isStopped else { return first }
            let reading = SwiftPMResults.readConsole((try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? "")
            let isBaseline = !withMutant && state.firstRunWithoutMutants()
            if case .unreadable(let reason) = reading {
                return try swiftTestAfterUnreadableLines(resultBundle: resultBundle, log: log, first: first, reason: Self.unreadableReasonPrefix + reason,
                                                         timeoutOfRun: timeoutOfRun, isBaseline: isBaseline, variables: variables, state: state, run: runParts)
            }
            let logText = (try? Data(contentsOf: log)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            // The Swift Testing tests of the runs without mutants name a failed test that an incomplete result file lost (#621)
            if !withMutant { state.addTestingTests(SwiftPMResults.testsOfCompleteFile(testing)) }
            let knownTests = state.testingTests
            let summary = SwiftPMResults.summary(console: reading, testing: testing, log: logText, knownTests: knownTests)
            // Tests that pass with a process of their own and fail in one (state that one test leaves for another):
            // the run without mutants is made again with --parallel, as before XCTest's lines were read
            let xctestFailed: Bool = {
                switch reading {
                case .complete(let cases, let outside): return !outside.isEmpty || cases.contains { $0.failure != nil }
                case .crashed: return true
                case .unreadable: return false
                }
            }()
            if isBaseline, xctestFailed {
                return try swiftTestAfterUnreadableLines(resultBundle: resultBundle, log: log, first: first,
                                                         reason: "\(summary?.failures.first.map { "\($0.test): \($0.message)" } ?? "status \(first.status)")",
                                                         timeoutOfRun: timeoutOfRun, isBaseline: true, variables: variables, state: state, run: runParts)
            }
            if let summary {
                try? JSONEncoder().encode(summary).write(to: resultBundle.appendingPathComponent(SwiftPMResults.summaryFileName))
            } else {
                // Not before the run without mutants is made again with --parallel above: the log keeps this run's text
                noteSwiftTestingWithoutEvidence(testing: testing, log: log, text: logText, knownTests: knownTests)
            }
            // (Only with the module in XCTest's names, as macOS writes them: -[Module.Suite test])
            if case .complete(let cases, _) = reading, cases.allSatisfy({ $0.classname.contains(".") }) {
                let testingCases = FileManager.default.contents(atPath: testing.path).flatMap(SwiftPMResults.cases) ?? []
                try? JSONEncoder().encode(SwiftPMResults.suites(cases + testingCases))
                    .write(to: resultBundle.appendingPathComponent(SwiftPMResults.suitesFileName))
            }
            return first
        } else {
            xctest = resultBundle.appendingPathComponent("tests.xml")
            testing = SwiftPMResults.swiftTestingFile(for: xctest)
            outcome = try run(commands.first, log: log)
        }
        if !outcome.timedOut {
            // The traced run writes XCTest's lines from the first switch on into the trace file, not the log
            let record = traced ? variables.first(where: { $0.key.hasPrefix(Instrumenter.traceEnvironmentVariable) && !$0.key.hasPrefix(Instrumenter.testTraceEnvironmentVariable) })
                .map { URL(fileURLWithPath: $0.value) } : nil
            writeParallelSummary(xctest: xctest, testing: testing, resultBundle: resultBundle, log: log, record: record,
                                 withoutMutants: !variables.keys.contains { $0.hasPrefix(Instrumenter.environmentVariable) })
            try? JSONEncoder().encode(SwiftPMResults.suites(xctest: xctest, testing: testing))
                .write(to: resultBundle.appendingPathComponent(SwiftPMResults.suitesFileName))
        }
        return outcome
    }

    /// The `swift test --filter` / `--skip` pattern for an identifier as `-only-testing:` takes it: `Target`,
    /// `Target/Suite` (or a Swift Testing function outside a suite) or `Target/Suite/test` (with or without `()`).
    /// SwiftPM matches the pattern against `Target.Suite/test` (XCTest) and, for Swift Testing, against
    /// `Target.Suite/test()` or `Target.Suite/test(label:)` followed by the test's source location
    /// (`/File.swift:12:5`); the names of `xcmutate`'s own lists end without it.
    static func swiftTestPattern(for identifier: String) -> String {
        let parts = identifier.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        func escaped(_ text: String) -> String { NSRegularExpression.escapedPattern(for: text) }
        switch parts.count {
        case 1: return "^" + escaped(parts[0]) + "\\."
        case 2: return "^" + escaped(parts[0]) + "\\." + escaped(parts[1]) + "(/|\\(|$)"
        default:
            let test = parts[2...].joined(separator: "/")
            let prefix = "^" + escaped(parts[0]) + "\\." + escaped(parts[1]) + "/"
            if test.hasSuffix("()") {
                // XCTest's `test`, or Swift Testing's `test()`: not `test(label:)`, another function
                return prefix + escaped(String(test.dropLast(2))) + "(\\(\\)(/|$)|$)"
            }
            // A Swift Testing function with argument labels: its whole name, then its source location or the end
            if test.hasSuffix(")") { return prefix + escaped(test) + "(/|$)" }
            // A name without parentheses: every function of that name, as before
            return prefix + escaped(test) + "(\\(|$)"
        }
    }

    /// Bundle IDs of the test host apps (to stop them on the simulator on a timeout).
    static func hostBundleIdentifiers(xctestrun: URL) -> [String] {
        guard let data = try? Data(contentsOf: xctestrun),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        var ids: Set<String> = []
        func collect(_ target: [String: Any]) {
            for key in ["TestHostBundleIdentifier", "UITargetAppBundleIdentifier"] {
                if let id = target[key] as? String, !id.isEmpty { ids.insert(id) }
            }
        }
        if let configurations = plist["TestConfigurations"] as? [[String: Any]] {
            for configuration in configurations {
                for target in configuration["TestTargets"] as? [[String: Any]] ?? [] { collect(target) }
            }
        }
        for (_, value) in plist { if let target = value as? [String: Any] { collect(target) } }
        return ids.sorted()
    }

    /// Names of the executables of the test hosts in an `.xctestrun` file (`App` for `…/App.app`, `xctest` for the
    /// agent that hosts tests without an app): the name that NSLog and os_log put before the process ID.
    static func hostExecutableNames(xctestrun: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: xctestrun),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        var names: Set<String> = []
        func collect(_ target: [String: Any]) {
            if let path = target["TestHostPath"] as? String, !path.isEmpty {
                names.insert(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
            }
        }
        if let configurations = plist["TestConfigurations"] as? [[String: Any]] {
            for configuration in configurations {
                for target in configuration["TestTargets"] as? [[String: Any]] ?? [] { collect(target) }
            }
        }
        for (_, value) in plist { if let target = value as? [String: Any] { collect(target) } }
        return names
    }

    /// Names of the test plan configurations (when the xctestrun is in the format that has configurations).
    static func testConfigurationNames(xctestrun: URL) -> [String] {
        guard let data = try? Data(contentsOf: xctestrun),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let configurations = plist["TestConfigurations"] as? [[String: Any]] else { return [] }
        return configurations.compactMap { $0["Name"] as? String }
    }

    /// The `id=<UDID>` of `-destination`.
    var simulatorUDID: String? {
        for part in options.destination.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces) == "id" {
                return kv[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// After a timeout, stops the test host apps left on the simulator.
    func terminateHostApps(xctestrun: URL, logDirectory: URL) {
        // `id=<UDID>`, or the one simulator that `platform=iOS Simulator,name=…` names
        guard let udid = simulatorUDID ?? SimulatorCheck.simulator(forDestination: options.destination, interruptedBy: stop)?.udid else { return }
        for id in Self.hostBundleIdentifiers(xctestrun: xctestrun) {
            _ = try? Subprocess.capture(["xcrun", "simctl", "terminate", udid, id], timeout: 30, interruptedBy: nil)
        }
    }
}

/// Summary of the test results in an xcresult (`xcrun xcresulttool get test-results summary`).
public struct TestSummary: Codable, Sendable, Equatable {
    public var result: String
    public var totalTestCount: Int
    public var passedTests: Int
    public var failedTests: Int
    public var skippedTests: Int
    public var expectedFailures: Int
    public var failures: [Failure]
    /// `--runner swiftpm`: the Swift Testing tests that were running when its process crashed, also when one of them
    /// is named as the test that crashed, as the failures name tests (`Suite/test()` when the result file tells the
    /// suite, else the name in the log). The others are not named as tests that detected the mutant; for the run
    /// without mutants after the crash they stand with the failed tests, as they did when they were all named.
    public var runningAtCrash: [String]? = nil
    /// `--runner swiftpm`: why the failures do not name every test that failed (Swift Testing's result file is
    /// incomplete, and the log does not name each failed test that it lost, #633), the failed tests still counted in
    /// `failedTests`. Nil when they do.
    public var failuresIncomplete: String? = nil

    public struct Failure: Codable, Sendable, Equatable {
        public var test: String
        public var message: String
        /// The test target of the test, when the run names it: `targetName` of the result bundle, the module of
        /// `swift test`, the unit of a shared process. `test` holds no target (#519).
        public var target: String? = nil
        /// `test` already starts with `target`: `swift test` names a Swift Testing function outside a suite
        /// `Module/function()`.
        public var targetInTest: Bool? = nil

        /// Whether the runner recorded the failure as a crash of the process that ran the test, set where the
        /// failure is made: `swift test`'s entries for a process that died, or a result bundle's record of a crash
        /// (`runnerRecordsACrash`). Nil in a summary of an earlier version, which is read as a result bundle's (#640).
        public var crashed: Bool? = nil

        public init(test: String, message: String, target: String? = nil, targetInTest: Bool? = nil, crashed: Bool? = nil) {
            self.test = test
            self.message = message
            self.target = target
            self.targetInTest = targetInTest
            self.crashed = crashed
        }

        /// Equal when they say the same, whether or not `crashed` was written: a summary without it reads as the
        /// field would say.
        public static func == (a: Failure, b: Failure) -> Bool {
            a.test == b.test && a.message == b.message && a.target == b.target && a.targetInTest == b.targetInTest && a.isCrash == b.isCrash
        }

        /// Whether the failure is a crash of the process that ran the test. Only the runner's record says so: a
        /// test's own message that speaks of a crash ("… - crash count") is an ordinary failure (#640).
        public var isCrash: Bool { crashed ?? Self.runnerRecordsACrash(test: test, message: message) }

        /// Whether the text of a failure in a result bundle is the runner's record of a crash, for an entry of
        /// `test`. Every text that a test writes there begins with words of its own (`XCTAssertEqual failed: …`,
        /// `failed - …` for `XCTFail`, `Issue recorded: …` for Swift Testing), so only the beginning of the text is
        /// read: `Crash: <process> …` (what Xcode writes for a test whose process crashed), `Test crashed with
        /// signal …`, `crashed: …` (`swift test`'s, in a summary of an earlier version), or `<host> (<pid>)
        /// encountered an error (…)` that speaks of a crash. An entry that stands for the host rather than a test
        /// (`namesATest`) is a crash when its text speaks of one. A process that called `exit` did not crash: Xcode's
        /// `The test runner exited with code 1 …` on a test is an ordinary failure of that test, which needs the
        /// baseline's number of tests like any other (docs/limitations.md). The one reading of such texts: for a
        /// result bundle, and for a summary without `crashed`.
        public static func runnerRecordsACrash(test: String, message: String) -> Bool {
            if message.hasPrefix("Crash: ") || message.hasPrefix("Test crashed with signal") || message.hasPrefix("crashed: ") { return true }
            let words = message.lowercased()
            let speaksOfACrash = words.contains("crash") || words.contains("unexpected exit") || words.contains("signal ")
            // The host's name: no ":", not `failed` and no `failed - `, which every text of a test has before what it
            // quotes (`XCTAssertEqual failed: …`, `Issue recorded: …`, `failed - …`, `XCTAssertTrue failed - …`)
            if speaksOfACrash,
               message.range(of: #"^(?!failed\b)(?:(?!failed - )[^:\n])+ \(\d+\) encountered an error"#, options: .regularExpression) != nil {
                return true
            }
            return !Self.namesATest(test) && speaksOfACrash
        }

        /// False for an entry that stands for the process, not for a test: "<host> (<pid>) encountered an error".
        /// (The identifier of a test is `Suite/test()`, or a function name for a Swift Testing test outside a
        /// suite; neither holds a space followed by a process id in parentheses.)
        public var namesATest: Bool { Self.namesATest(test) }

        static func namesATest(_ test: String) -> Bool {
            if test.isEmpty || test == "?" { return false }
            if test.hasSuffix("encountered an error") { return false }
            return test.range(of: #" \(\d+\) "#, options: .regularExpression) == nil
        }
    }

    /// Whether it includes failures caused by a crash.
    public var hasCrash: Bool { failures.contains(where: \.isCrash) }

    /// The tests to name for a detection, and the failure to quote. A result bundle also lists failures that are
    /// not tests ("<host> (<pid>) encountered an error", for a host that ended unexpectedly): those are never
    /// named as tests. After a crash `xcodebuild` starts the host again, and tests of later suites can then fail
    /// for want of what the earlier ones had set up: for a crash only the tests that crashed are named, not those.
    public var detection: (tests: [String], quoted: Failure?) {
        let relevant = hasCrash ? failures.filter(\.isCrash) : failures
        let tests = Array(Set(relevant.filter(\.namesATest).map(\.test))).sorted()
        return (tests, relevant.first(where: \.namesATest) ?? relevant.first)
    }

    static func load(_ bundle: URL, interruptedBy stop: RunStop?) -> TestSummary? {
        // A run of `swift test` (`--runner swiftpm`) leaves its summary in the directory
        if let data = FileManager.default.contents(atPath: bundle.appendingPathComponent(SwiftPMResults.summaryFileName).path) {
            return try? JSONDecoder().decode(TestSummary.self, from: data)
        }
        guard FileManager.default.fileExists(atPath: bundle.path),
              let result = try? Subprocess.capture(["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle.path, "--compact"], timeout: 120, interruptedBy: stop),
              result.status == 0,
              let start = result.output.firstIndex(of: "{"),
              let data = String(result.output[start...]).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return summary(resultBundle: json)
    }

    /// The summary of `xcresulttool get test-results summary`.
    static func summary(resultBundle json: [String: Any]) -> TestSummary {
        let failures = (json["testFailures"] as? [[String: Any]] ?? []).map { f in
            let test = (f["testIdentifierString"] as? String) ?? (f["testName"] as? String) ?? "?"
            let message = (f["failureText"] as? String) ?? ""
            return Failure(test: test, message: message, target: (f["targetName"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                           crashed: Failure.runnerRecordsACrash(test: test, message: message))
        }
        return TestSummary(
            result: json["result"] as? String ?? "unknown",
            totalTestCount: json["totalTestCount"] as? Int ?? 0,
            passedTests: json["passedTests"] as? Int ?? 0,
            failedTests: json["failedTests"] as? Int ?? 0,
            skippedTests: json["skippedTests"] as? Int ?? 0,
            expectedFailures: json["expectedFailures"] as? Int ?? 0,
            failures: failures)
    }
}

/// Text of a build log without the terminal escape sequences that compilers write also when the output goes to a
/// file: colors (SGR, `ESC[1;31m`) and hyperlinks (OSC 8, `ESC]8;;<url>ESC\<text>ESC]8;;ESC\`, which Swift 6.4 puts
/// around the diagnostic group of a message). The text of a hyperlink stays; its URL goes.
enum TerminalEscapes {
    static func removed(from log: String) -> String {
        guard log.contains("\u{1B}") else { return log }
        return log
            .replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
    }
}

/// A `path:line:col: error: message` in the build log.
struct CompilerDiagnostic: Hashable {
    var path: String
    var line: Int
    var column: Int
    var message: String

    static func errors(inLog log: String) -> [CompilerDiagnostic] {
        var result: [CompilerDiagnostic] = []
        // `swift build` colors its diagnostics also when writing to a file (`ESC[1;31merror: ESC[1;39m…`), and Swift 6.4
        // adds hyperlinks to them
        let plain = TerminalEscapes.removed(from: log)
        for line in plain.split(separator: "\n") {
            guard line.hasPrefix("/"), let range = line.range(of: ": error: ") else { continue }
            let location = line[..<range.lowerBound].split(separator: ":")
            guard location.count >= 3, let l = Int(location[location.count - 2]), let c = Int(location[location.count - 1]) else { continue }
            let path = location[0..<(location.count - 2)].joined(separator: ":")
            result.append(CompilerDiagnostic(path: path, line: l, column: c, message: String(line[range.upperBound...])))
        }
        return Array(Set(result)).sorted { ($0.path, $0.line, $0.column) < ($1.path, $1.line, $1.column) }
    }
}

/// Log phrases that indicate an execution infrastructure error (a failure that is not a test result).
enum RunnerErrorPatterns {
    static let all = [
        "Test runner exited before starting test execution",
        "Failed to install or launch the test runner",
        "Unable to boot",
        "Unable to find a destination matching",
        "The test runner failed to initialize",
        "Failed to create a bundle instance",
        "Early unexpected exit, operation never finished bootstrapping",
    ]

    static func match(in log: String) -> String? {
        // A run of --runner swiftpm whose results give no evidence (Xcode.noEvidenceNotes)
        if let line = log.split(separator: "\n").last(where: { line in Xcode.noEvidenceNotes.contains { line.hasPrefix($0) } }) {
            return String(line.dropFirst("xcmutate: ".count))
        }
        return all.first { log.contains($0) }
    }
}

/// What the runs of one `RunSession` have learnt about XCTest's lines (`--runner swiftpm` on macOS): whether the
/// first run without mutants (the baseline) printed lines that could not be read. Then every later run uses
/// `--parallel` at once. It also holds the Swift Testing tests of the runs without mutants. The session's `Xcode` holds
/// it ([Xcode.lineState]), and its workers share it; nothing outlives the session (#641).
final class SwiftPMLineState: @unchecked Sendable {
    private let lock = NSLock()
    private var _parallelOnly = false
    private var _withoutMutantsSeen = false
    private var _testingTests: [String: Set<String>] = [:]

    /// True for the first run without mutants of the session, false after it.
    func firstRunWithoutMutants() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { _withoutMutantsSeen = true }
        return !_withoutMutantsSeen
    }

    var parallelOnly: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _parallelOnly }
        set { lock.lock(); _parallelOnly = newValue; lock.unlock() }
    }

    /// The Swift Testing tests that ran in a run without mutants of the session, by module (`Xcode.testingModules`). A
    /// copy: what workers add later does not change it.
    var testingTests: [String: Set<String>] {
        lock.lock(); defer { lock.unlock() }
        return _testingTests
    }

    func addTestingTests(_ tests: [String: Set<String>]) {
        lock.lock(); _testingTests.merge(tests) { $0.union($1) }; lock.unlock()
    }
}
