import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// The stages of a run between the selection and the mutants: the build (`RunSession.buildMutants`) and the baseline
/// (`RunSession.runBaseline`), with a fake in place of xcodebuild and `swift test`.
@Suite struct PreparationStageTests {
    private static let source = """
    func isPositive(_ x: Int) -> Bool { x > 0 }
    func less(_ a: Int, _ b: Int) -> Bool { a < b }
    func both(_ a: Bool, _ b: Bool) -> Bool { a && b }
    func same(_ a: Int, _ b: Int) -> Bool { a == b }
    """

    /// Builds that fail while one of `breaking` is in them, while they are among the first `failingBuilds`, or when
    /// `failsWhen` says so, with `log` as their log; runs of the tests that give `outcome` and `summary`, write `testLog` as their log and
    /// `suites` into their result bundle, and leave `trace` as the record of the switches.
    final class Fake: PreparationRunner {
        let session: RunSession
        var breaking: Set<Int> = []
        var failingBuilds = 0
        /// Given the switches of a build, whether it fails; nil: as `breaking` and `failingBuilds` say.
        var failsWhen: ((Set<Int>) -> Bool)?
        var log = "/elsewhere/Other.swift:1:1: error: cannot find 'missing' in scope\n"
        /// The switches in each build, in order.
        var builds: [Set<Int>] = []
        /// Called during each build, after its log was written, with that log and the build's result bundle.
        var duringBuild: (_ log: URL, _ bundle: URL) -> Void = { _, _ in }
        var xctestrunFiles: (chosen: URL?, others: [URL])
        var outcome = ProcessOutcome(status: 0, timedOut: false, duration: 10)
        var summary: TestSummary? = Fake.passed(3)
        var suites: [TestSuiteInfo]?
        var trace = "R 0\nA 1\n"
        /// The trace is added to what the file holds, as the helper appends its lines, instead of replacing it.
        var appendsTrace = false
        var testLog = ""
        /// Called during each run of the tests, after its log was written.
        var duringTests: () -> Void = {}
        var environments: [[String: String]] = []

        init(session: RunSession) {
            self.session = session
            xctestrunFiles = (session.derivedData.appendingPathComponent("Build/Products/S.xctestrun"), [])
        }

        static func passed(_ count: Int, failed: Int = 0) -> TestSummary {
            TestSummary(result: failed == 0 ? "Passed" : "Failed", totalTestCount: count, passedTests: count - failed, failedTests: failed, skippedTests: 0,
                        expectedFailures: 0, failures: failed == 0 ? [] : [.init(test: "T/testA()", message: "XCTAssertEqual failed")], runningAtCrash: nil)
        }

        func buildForTesting(resultBundle: URL, log: URL) throws -> ProcessOutcome {
            let built = Set(session.branchMaps.values.flatMap(\.branches.keys))
            builds.append(built)
            let fails = failsWhen?(built) ?? (!built.isDisjoint(with: breaking) || builds.count <= failingBuilds)
            try (fails ? self.log : "Build succeeded\n").write(to: log, atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: resultBundle, withIntermediateDirectories: true)
            duringBuild(log, resultBundle)
            return ProcessOutcome(status: fails ? 65 : 0, timedOut: false, duration: 2)
        }

        func xctestrun(since: Date) -> (chosen: URL?, others: [URL]) { xctestrunFiles }

        func testWithoutBuilding(_ xcode: Xcode, xctestrun: URL, environment: [String: String], resultBundle: URL, log: URL,
                                 timeout: TimeInterval?, watch: LogWatch?) throws -> ProcessOutcome {
            environments.append(environment)
            if let path = environment["TEST_RUNNER_\(session.names.trace)"] {
                let earlier = appendsTrace ? (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" : ""
                try (earlier + trace).write(toFile: path, atomically: true, encoding: .utf8)
            }
            try testLog.write(to: log, atomically: true, encoding: .utf8)
            if let suites {
                try FileManager.default.createDirectory(at: resultBundle, withIntermediateDirectories: true)
                try JSONEncoder().encode(suites).write(to: resultBundle.appendingPathComponent(SwiftPMResults.suitesFileName))
            }
            duringTests()
            return outcome
        }

        /// Called each time the summary of a run is read.
        var duringSummary: () -> Void = {}
        /// How many times the summary of a run was read.
        var summariesRead = 0

        func summary(of bundle: URL) -> TestSummary? {
            summariesRead += 1
            duringSummary()
            return summary
        }
    }

    /// A session over one file of four functions, with the files of `others` (by path) beside it, its work copy, logs
    /// and journal in place, and its selection. Those of `others` under `Sources/` are mutated too.
    func withSession(_ change: (inout RunConfiguration) -> Void = { _ in }, others: [String: String] = [:],
                             progress: ProgressRecorder = .process, stop: RunStop = RunStop(),
                             beforeJournal: (RunSession) throws -> Void = { _ in },
                             _ body: (RunSession, SelectedMutants) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreparationStageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.source.write(to: root.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        for (path, text) in others {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        let mutated = others.keys.filter { $0.hasPrefix("Sources/") }.sorted()
        var config = RunConfiguration(root: root, files: ["Calc.swift"] + mutated, changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: root.appendingPathComponent(".xcmutate-work"))
        change(&config)
        let session = RunSession(config: config, stop: stop, progress: progress)
        for directory in [session.sourceDirectory, session.logsDirectory, session.resultsDirectory, session.tracesDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Self.source.write(to: session.sourceDirectory.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        for path in mutated {
            let text = others[path] ?? ""
            let copy = session.sourceDirectory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: copy, atomically: true, encoding: .utf8)
        }
        try beforeJournal(session)
        if config.resume {
            #expect(session.journal.load())
        } else {
            try session.journal.start(fingerprint: "test")
        }
        defer { session.journal.close() }
        let selection = try SelectedMutants.make(config) { _ in }
        #expect(selection.selected.count >= 3)
        try body(session, selection)
    }

    func build(_ session: RunSession, _ selection: SelectedMutants, _ fake: Fake) throws -> BuiltMutants {
        try session.buildMutants(selection.selected, sources: selection.sources, removedBesidePackage: [], runner: fake)
    }

    /// A compiler error at `line` and `column` of the work copy's `Calc.swift`, as a log line. In the embedded file,
    /// line 1 holds mutant 0, line 2 mutant 1, line 3 mutants 2 to 4 (3 with no infection check) and line 4 mutant 5
    /// (with none); column 1 is in no mutant's branch.
    func error(_ session: RunSession, line: Int, column: Int = 1, file: String = "Calc.swift") -> String {
        session.sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent(file).path
            + ":\(line):\(column): error: cannot convert value of type 'Int' to expected argument type 'Bool'\n"
    }

    /// The position of the start of mutant `id`'s branch, or of the copy that its infection check holds, in the
    /// embedded `Calc.swift`.
    func position(of id: Int, copy: Bool = false, in session: RunSession) throws -> (line: Int, column: Int) {
        let map = try #require(session.branchMaps["Calc.swift"])
        let start = try #require(copy ? session.copyMaps["Calc.swift"]?[id]?.start : map.branches[id]?.start)
        let before = Array(map.text.utf8.prefix(start))
        let lineStart = (before.lastIndex(of: UInt8(ascii: "\n")) ?? -1) + 1
        return (before.filter { $0 == UInt8(ascii: "\n") }.count + 1, before.count - lineStart + 1)
    }

    /// The stage and message of the `RunError` that `body` throws.
    func refusal(_ body: () throws -> Void) -> (stage: String, message: String)? {
        do {
            try body()
            return nil
        } catch let RunError.stage(stage, message, log: _) {
            return (stage, message)
        } catch {
            return ("other", "\(error)")
        }
    }

    /// Whether `body` throws `RunError.interrupted`.
    func interrupts(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch RunError.interrupted {
            return true
        } catch {
            return false
        }
    }

    /// A recorder whose printed lines and progress file a test reads, on a clock that the test moves.
    final class Recording {
        let clock = ProgressRecorderTests.Clock()
        let printed = ProgressRecorderTests.Printed()
        let recorder: ProgressRecorder
        private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PreparationStageTests-progress-\(UUID().uuidString)")

        init() throws {
            recorder = ProgressRecorderTests.recorder(clock, printed)
            try recorder.open(directory.appendingPathComponent("progress.jsonl"), append: false)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        /// The phases begun, in order.
        var phases: [String] {
            ((try? ProgressRecorderTests.events(directory.appendingPathComponent("progress.jsonl"))) ?? [])
                .filter { $0["event"] as? String == "phaseStart" }.compactMap { $0["phase"] as? String }
        }

        /// A heartbeat now, as if the phase had been quiet for longer than its interval.
        func beat() {
            clock.advance(61)
            recorder.beatIfQuiet()
        }
    }

    // MARK: - The build

    @Test func aBuildThatPassesKeepsEveryMutant() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            let built = try build(session, selection, fake)
            #expect(built.active.map(\.id) == selection.selected.map(\.id))
            #expect(built.compileErrors.isEmpty && built.warnings.isEmpty)
            #expect(built.buildCount == 1 && built.buildSeconds == 2)
            #expect(fake.builds == [Set(selection.selected.map(\.id))])
            #expect(built.xctestrun == fake.xctestrunFiles.chosen)
        }
    }

    /// An error that points at no mutant: bisection finds the one that breaks the build, which gets a CompileError in
    /// the result and in the journal, and the build is repeated without it.
    @Test func aMutantThatBreaksTheBuildIsFoundByBisectionAndLeftOut() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let culprit = selection.selected[1]
            let fake = Fake(session: session)
            fake.breaking = [culprit.id]
            let built = try build(session, selection, fake)
            #expect(built.active.map(\.id) == selection.selected.map(\.id).filter { $0 != culprit.id })
            #expect(built.compileErrors.map(\.mutant.key) == [culprit.key])
            #expect(built.compileErrors.first?.status == .compileError)
            #expect(built.compileErrors.first?.detail?.hasPrefix("found by bisection: /elsewhere/Other.swift:1: cannot find 'missing' in scope") == true)
            #expect(session.journal.compileErrors[culprit.key] != nil)
            // The first build, the one without the suspects, the bisection, and the build that passed
            #expect(fake.builds.first == Set(selection.selected.map(\.id)) && fake.builds.dropFirst().first == [])
            #expect(fake.builds.last == Set(built.active.map(\.id)))
            #expect(built.buildCount == fake.builds.count && built.buildSeconds == Double(2 * fake.builds.count))
            #expect(recording.printed.lines.contains("build errors do not point to a mutant; bisecting \(selection.selected.count) mutants..."))
            #expect(recording.printed.lines.contains("excluded mutant #\(culprit.id) found by bisection"))
        }
    }

    @Test func aBuildThatFailsWithoutACompilerErrorBlamesNoMutant() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.breaking = Set(selection.selected.map(\.id))
            fake.log = "Command PhaseScriptExecution failed with a nonzero exit code\n"
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build")
            #expect(fake.builds.count == 1)
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    @Test func theRebuildsStopAtTheirLimit() throws {
        try withSession({ $0.maxRebuilds = 0 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[0].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == "build still fails after 0 rebuilds")
            #expect(fake.builds.count == 1)
        }
    }

    @Test func theBisectionStopsAtItsLimit() throws {
        try withSession({ $0.maxBisectBuilds = 1 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[2].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == "bisect build limit (1) reached")
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    /// With `--resume`, the mutants that the journal knows not to compile are never built, and come first; those of
    /// a line that the earlier run gave up are named in a warning.
    @Test func resumingLeavesOutTheKnownCompileErrorsBeforeTheFirstBuild() throws {
        for attribution in [CompileAttribution.direct, .line] {
            var known: Mutant?
            let recording = try Recording()
            try withSession({ $0.resume = true }, progress: recording.recorder, beforeJournal: { session in
                let selection = try SelectedMutants.make(session.config) { _ in }
                known = selection.selected[0]
                let earlier = Journal(url: session.journal.url)
                try earlier.start(fingerprint: "test")
                try earlier.record(compileError: selection.selected[0].key, detail: "error: earlier", attribution: attribution)
                earlier.close()
            }) { session, selection in
                let known = try #require(known)
                let fake = Fake(session: session)
                let built = try build(session, selection, fake)
                #expect(fake.builds == [Set(selection.selected.map(\.id)).subtracting([known.id])])
                #expect(built.compileErrors.map(\.mutant.key) == [known.key] && built.compileErrors.first?.detail == "error: earlier")
                #expect(!built.active.contains { $0.id == known.id })
                if attribution == .line {
                    #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
                    #expect(built.warnings.first?.message.hasPrefix("1 mutants with build errors in none of their mutated branches were removed without being examined in the run that is resumed") == true)
                    #expect(recording.printed.lines.contains("warning: " + (built.warnings.first?.message ?? "")))
                } else {
                    #expect(built.warnings.isEmpty)
                }
            }
        }
    }

    @Test func aBuildWithoutAnXctestrunFileStops() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.xctestrunFiles = (nil, [])
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message.contains("no .xctestrun was found") == true)
        }
    }

    @Test func severalXctestrunFilesWithoutATestPlanAreAWarning() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            let products = session.derivedData.appendingPathComponent("Build/Products")
            fake.xctestrunFiles = (products.appendingPathComponent("S_Unit_macosx.xctestrun"), [products.appendingPathComponent("S_UI_macosx.xctestrun")])
            let built = try build(session, selection, fake)
            #expect(built.warnings.map(\.kind) == ["testPlanChoice"])
            #expect(recording.printed.lines.contains("warning: " + (built.warnings.first?.message ?? "")))
            #expect(built.warnings.first?.message.contains("Used: S_Unit_macosx.xctestrun") == true)
            #expect(built.otherXctestruns == fake.xctestrunFiles.others)
        }
    }

    @Test func aRunStoppedDuringABuildEndsAfterIt() throws {
        let stop = RunStop()
        try withSession(stop: stop) { session, selection in
            let fake = Fake(session: session)
            fake.duringBuild = { _, _ in stop.stop(.interrupted) }
            #expect(interrupts { _ = try build(session, selection, fake) })
            #expect(fake.builds.count == 1)
        }
    }

    /// The build is a phase of its own, and its heartbeat counts what the log shows: the files that xcodebuild
    /// compiled, or the steps of `swift build`.
    @Test func theBuildIsAPhaseWhoseHeartbeatReadsItsLog() throws {
        for runner in [TestRunner.xcodebuild, .swiftpm] {
            let recording = try Recording()
            try withSession({ $0.xcode.runner = runner }, progress: recording.recorder) { session, selection in
                let fake = Fake(session: session)
                fake.duringBuild = { log, _ in
                    try? "SwiftCompile normal arm64 /work/Calc.swift (in target 'S')\n[1/4] Compiling S Calc.swift\n".write(to: log, atomically: true, encoding: .utf8)
                    recording.beat()
                }
                _ = try build(session, selection, fake)
                #expect(recording.phases == ["build"])
                #expect(recording.printed.lines.contains("build-for-testing..."))
                let heartbeat = recording.printed.lines.last { $0.contains("so far") } ?? ""
                #expect(heartbeat.contains(runner == .swiftpm ? "1 of 4 build steps done so far" : "1 source files compiled so far"), "\(runner): \(heartbeat)")
            }
        }
    }

    /// The comparison that records infection is made only when it is asked for.
    @Test func theMutantsAreObservedOnlyWhenInfectionIsRecorded() throws {
        for record in [true, false] {
            try withSession({ $0.recordInfection = record }) { session, selection in
                _ = try build(session, selection, Fake(session: session))
                #expect(session.observing.isEmpty == !record)
            }
        }
    }

    /// An error on a mutated line: the mutants there are left out at once, with no bisection, and the build repeated.
    @Test func theMutantsThatTheCompilerNamesAreLeftOutAndTheBuildRepeated() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false }, progress: recording.recorder) { session, selection in
            let onFirstLine = selection.selected.filter { $0.operator != .emptyBody && $0.regionLines.contains(1) }
            #expect(!onFirstLine.isEmpty)
            let fake = Fake(session: session)
            fake.breaking = Set(onFirstLine.map(\.id))
            fake.log = session.sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("Calc.swift").path
                + ":1:1: error: cannot convert value of type 'Int' to expected argument type 'Bool'\n"
            let built = try build(session, selection, fake)
            #expect(Set(built.compileErrors.map(\.mutant.key)) == Set(onFirstLine.map(\.key)))
            #expect(fake.builds.count == 2)
            #expect(recording.printed.lines.contains("build-for-testing..."))
            #expect(recording.printed.lines.contains("excluded \(onFirstLine.count) mutants that do not compile"))
            #expect(recording.printed.lines.contains("rebuilding without \(onFirstLine.count) mutants (attempt 1)..."))
            // The only mutant of its line, and the only difference from the build that failed: confirmed without a build
            #expect(Set(session.journal.compileErrors.keys) == Set(onFirstLine.map(\.key)))
            #expect(session.journal.compileErrors.values.allSatisfy { $0.attribution == .direct })
        }
    }

    /// The result bundle of each build is removed unless `keepResultBundles` asks for them.
    @Test func theResultBundlesOfTheBuildsAreKeptOnlyWhenAskedFor() throws {
        for keep in [false, true] {
            try withSession({ $0.keepResultBundles = keep }) { session, selection in
                let fake = Fake(session: session)
                var bundles: [URL] = []
                fake.duringBuild = { _, bundle in bundles.append(bundle) }
                _ = try build(session, selection, fake)
                #expect(bundles.count == 1)
                #expect(bundles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) == keep })
            }
        }
    }

    /// An error that the comparison of infection may have caused: the build is repeated without it, no mutant is
    /// blamed, and the report says so.
    @Test func anErrorThatTheInfectionCheckMayCauseRepeatsTheBuildWithoutIt() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.failingBuilds = 1
            fake.log = session.sourceDirectory.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("Calc.swift").path
                + ":100000:1: error: type of expression is ambiguous without a type annotation\n"
            let built = try build(session, selection, fake)
            #expect(fake.builds.count == 2)
            #expect(built.compileErrors.isEmpty && built.active.count == selection.selected.count)
            #expect(session.observing.isEmpty)
            #expect(built.warnings.map(\.kind) == ["infectionCheckDropped"])
            #expect(recording.printed.lines.contains { $0.hasPrefix("rebuilding without the infection check of ") })
        }
    }

    @Test func noBisectionStartsWithoutBuildsForIt() throws {
        try withSession({ $0.maxBisectBuilds = 0 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[1].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == "bisect build limit reached")
            #expect(fake.builds.count == 1)
        }
    }

    /// The bisection uses every build that its limit allows, and not one more.
    @Test func theBisectionUsesExactlyTheBuildsOfItsLimit() throws {
        var needed = 0
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[1].id]
            _ = try build(session, selection, fake)
            // All but the first build and the one that passed
            needed = fake.builds.count - 2
        }
        #expect(needed >= 2)
        try withSession({ $0.maxBisectBuilds = needed }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[1].id]
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.count == 1)
        }
        try withSession({ $0.maxBisectBuilds = needed - 1 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [selection.selected[1].id]
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.message == "bisect build limit (\(needed - 1)) reached")
            #expect(fake.builds.count == needed)
        }
    }

    /// A project that fails to build without any of the suspects: no mutant is blamed, and the run stops.
    @Test func aProjectThatDoesNotBuildWithoutTheSuspectsBlamesNoMutant() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.failingBuilds = .max
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message.hasPrefix("build-for-testing fails without any of the suspected mutants") == true)
            #expect(stopped?.message.contains("does not build as it is:\n    /elsewhere/Other.swift:1:1: cannot find 'missing' in scope") == true, "\(stopped?.message ?? "")")
            #expect(fake.builds.count == 2 && session.journal.compileErrors.isEmpty)
        }
    }

    /// Errors that the infection check may cause and that no position places: after two such rounds no mutant is
    /// compared any more.
    @Test func afterTwoRoundsOfErrorsThatNoPositionPlacesNoMutantIsCompared() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.failingBuilds = 2
            // The first build fails on the line of mutant 0, the second on the line of mutant 1, both outside their branches
            fake.duringBuild = { [unowned fake] log, _ in
                if fake.builds.count <= 2 { try? self.error(session, line: fake.builds.count).write(to: log, atomically: true, encoding: .utf8) }
            }
            let built = try build(session, selection, fake)
            #expect(fake.builds.count == 3)
            #expect(session.observing.isEmpty && built.compileErrors.isEmpty)
            #expect(recording.printed.lines.filter { $0.hasPrefix("rebuilding without the infection check of ") } == [
                "rebuilding without the infection check of 1 mutants (a build error may come from it)...",
                "rebuilding without the infection check of 3 mutants (a build error may come from it)...",
            ])
            #expect(built.warnings.map(\.kind) == ["infectionCheckDropped"])
            #expect(built.warnings.first?.message.contains("the infection check of 4 mutants") == true)
        }
    }

    /// In a round that leaves out the infection check, an error in the branch of a mutant without that check is the
    /// mutant's own: it is left out in the same step.
    @Test func anErrorBesideTheInfectionCheckLeavesOutItsMutantInTheSameRound() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.failingBuilds = 1
            // In the copy that the check of mutant 0 holds, and in the branch of mutant 5, which has no check
            fake.duringBuild = { [unowned fake] log, _ in
                guard fake.builds.count == 1, let copy = try? self.position(of: 0, copy: true, in: session),
                      let branch = try? self.position(of: 5, in: session) else { return }
                try? (self.error(session, line: copy.line, column: copy.column) + self.error(session, line: branch.line, column: branch.column))
                    .write(to: log, atomically: true, encoding: .utf8)
            }
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [5])
            #expect(built.compileErrors.first?.detail?.hasPrefix("Calc.swift:4:") == true, "\(built.compileErrors.first?.detail ?? "")")
            #expect(fake.builds.count == 2 && fake.builds.last?.contains(5) == false && !built.active.contains { $0.id == 5 })
            #expect(recording.printed.lines.contains("rebuilding without the infection check of 1 mutants (a build error may come from it) and without 1 mutants that do not compile..."))
        }
    }

    /// An error on a line of several mutants, in none of their branches: bisection among the mutants of that line
    /// finds the one that breaks the build.
    @Test func theMutantsOfALineWithAnErrorOutsideTheirBranchesAreBisected() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [3]
            fake.log = error(session, line: 3)
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [3])
            #expect(built.compileErrors.first?.detail?.hasPrefix("found by bisection among the mutants of line 3: Calc.swift:3:1: ") == true, "\(built.compileErrors.first?.detail ?? "")")
            #expect(built.warnings.isEmpty)
            #expect(recording.printed.lines.contains("build errors are on lines with several mutants but in none of their mutated branches; bisecting the mutants of 1 line..."))
        }
    }

    /// A line that could not be built without the suspects waits for their bisection; when that bisection has no
    /// build, the line's mutants go as collateral, and a warning names them.
    @Test func aLineThatWaitsForABisectionWithoutBuildsGoesAsCollateral() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false; $0.maxBisectBuilds = 0 }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [3]
            // On line 3 outside the branches, and below every declaration (so that every mutant of the file is a suspect)
            fake.log = error(session, line: 3) + error(session, line: 1000)
            let built = try build(session, selection, fake)
            #expect(Set(built.compileErrors.map(\.mutant.id)) == [2, 3, 4])
            #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
            #expect(built.warnings.first?.message.hasPrefix("3 mutants on 1 line with build errors in none of their mutated branches were removed without being examined: ") == true,
                    "\(built.warnings.first?.message ?? "")")
            #expect(recording.printed.lines.contains("warning: " + (built.warnings.first?.message ?? "")))
            // The progress output names the line as it goes
            #expect(recording.printed.lines.contains { $0.hasPrefix("excluded 3 mutants of Calc.swift:3 without examining them: ") }, "\(recording.printed.lines)")
            #expect(fake.builds.count == 2)
        }
    }

    /// A line that waits for the suspects' bisection (its one build without them was left for the base) stays in the
    /// build without the suspects. When that build passes, the line is not the cause: its mutants stay, and the limit
    /// of the suspects' bisection stops the run. When it fails, the line's mutants go as collateral, and the run goes on.
    @Test func aLineThatWaitsGoesOnlyWhenTheBuildWithoutTheSuspectsFails() throws {
        for culprit in [5, 3] {
            try withSession({ $0.recordInfection = false; $0.maxBisectBuilds = 1 }) { session, selection in
                let fake = Fake(session: session)
                fake.breaking = [culprit]
                fake.log = error(session, line: 3) + error(session, line: 1000)
                if culprit == 5 {
                    let stopped = refusal { _ = try build(session, selection, fake) }
                    #expect(stopped?.message == "bisect build limit (1) reached", "\(stopped?.message ?? "")")
                    #expect(session.journal.compileErrors.isEmpty)
                } else {
                    let built = try build(session, selection, fake)
                    #expect(Set(built.compileErrors.map(\.mutant.id)) == [2, 3, 4])
                    #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
                    // The lines go at once: the next build is the one without them, and it passes
                    #expect(fake.builds == [Set(0...5), [], [2, 3, 4], [0, 1, 5]], "\(fake.builds)")
                    #expect(built.warnings.first?.message.hasSuffix("the limit of bisect builds (--max-bisect-builds) was reached (Calc.swift:3)") == true,
                            "\(built.warnings.first?.message ?? "")")
                }
                // The first build, the one without the lines' mutants, and the one without the suspects (the lines' mutants)
                #expect(Array(fake.builds.prefix(3)) == [Set(0...5), [], [2, 3, 4]], "\(fake.builds)")
            }
        }
    }

    /// Every line builds without the suspects: that build is the base of the suspects' bisection, which does not
    /// build it again.
    @Test func theBuildOfTheLinesIsTheBaseOfTheSuspectsBisection() throws {
        try withSession({ $0.recordInfection = false }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [5]
            fake.log = error(session, line: 3) + error(session, line: 1000)
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [5])
            #expect(built.compileErrors.first?.detail?.hasPrefix("found by bisection: ") == true)
            // The first build, the one without the lines' mutants and the suspects, the one with the lines (and
            // without the suspects, the base of their bisection), the bisection, and the build that passed
            #expect(Array(fake.builds.prefix(3)) == [Set(0...5), [], [2, 3, 4]], "\(fake.builds)")
            #expect(fake.builds.filter { $0 == [2, 3, 4] }.count == 1, "\(fake.builds)")
        }
    }

    /// The build of every line without the suspects is the base of their bisection even when that bisection has used
    /// its builds in an earlier pass: a single suspect then needs no build, and is left out.
    @Test func aBaseBuiltByTheLinesNeedsNoBisectBuildOfItsOwn() throws {
        var needed = 0
        for limit in [100, -1] {
            try withSession({ $0.recordInfection = false; $0.maxBisectBuilds = limit < 0 ? needed : limit },
                            others: ["Sources/Other.swift": "func one(_ a: Int, _ b: Int) -> Bool { a == b }\n"]) { session, selection in
                #expect(selection.selected.map(\.id) == Array(0...6) && selection.selected[6].file == "Sources/Other.swift")
                let fake = Fake(session: session)
                // First mutant 1 fails the build with an error below every declaration of Calc.swift (every mutant of
                // the file is a suspect); without it, mutant 6 fails the build with an error below the declaration of
                // Other.swift, and line 3 of Calc.swift fails outside its mutants' branches
                fake.failsWhen = { built in built.contains(1) || (session.journal.compileErrors.count == 1 && built.contains(6)) }
                fake.duringBuild = { log, _ in
                    let text = session.journal.compileErrors.isEmpty ? self.error(session, line: 1000)
                        : self.error(session, line: 3) + self.error(session, line: 1000, file: "Sources/Other.swift")
                    try? text.write(to: log, atomically: true, encoding: .utf8)
                }
                let built = try build(session, selection, fake)
                #expect(built.compileErrors.map(\.mutant.id) == [1, 6])
                #expect(built.compileErrors.last?.detail?.hasPrefix("found by bisection: ") == true)
                // The first pass: its first build, the one without the suspects and the bisection, all of them bisect builds
                // but the first
                if limit > 0 { needed = fake.builds.firstIndex { !$0.contains(1) && $0.count == 6 }! - 1 }
            }
        }
        #expect(needed >= 2)
    }

    /// The only mutants of two lines with errors in none of their branches are removed together; when the build
    /// without them passes, each is added back: one that fails alone is a CompileError of its own, one that builds is
    /// back in the run.
    @Test func theOnlyMutantsOfLinesRemovedTogetherAreAddedBackOneByOne() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [0]
            fake.log = error(session, line: 1) + error(session, line: 2)
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [0])
            #expect(built.compileErrors.first?.collateral != true)
            #expect(built.active.map(\.id).sorted() == [1, 2, 3, 4, 5])
            #expect(Set(session.journal.compileErrors.keys) == [selection.selected[0].key])
            #expect(built.warnings.isEmpty)
            // The first build, the one without both, both added back, then one at a time
            #expect(fake.builds == [Set(0...5), [2, 3, 4, 5], Set(0...5), [0, 2, 3, 4, 5], [1, 2, 3, 4, 5]], "\(fake.builds)")
            #expect(recording.printed.lines.contains("checking 2 mutants removed with others for a build error on their line..."))
            #expect(recording.printed.lines.contains("checking 1 mutant removed with others for a build error on their line..."))
            #expect(recording.printed.lines.contains("1 mutant removed with others compiles: back in the run"))
        }
    }

    /// A mutant that fails only beside another that compiles is not counted as examined: it goes as collateral, and
    /// the run goes on with a build of those that compile.
    @Test func aMutantThatFailsOnlyWithOthersGoesAsCollateral() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.failsWhen = { $0.isSuperset(of: [0, 1]) }
            fake.log = error(session, line: 1) + error(session, line: 2)
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [1])
            #expect(built.compileErrors.first?.collateral == true)
            #expect(built.compileErrors.first?.detail?.hasPrefix("excluded as the only mutant of its line together with other mutants: it builds without them") == true,
                    "\(built.compileErrors.first?.detail ?? "")")
            #expect(built.active.map(\.id).sorted() == [0, 2, 3, 4, 5])
            #expect(session.journal.compileErrors[selection.selected[1].key]?.attribution == .line)
            #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
            #expect(built.warnings.first?.message.hasPrefix("1 mutant alone on lines with build errors in none of their mutated branches was removed without being examined: ") == true,
                    "\(built.warnings.first?.message ?? "")")
            #expect(built.warnings.first?.message.hasSuffix("(Calc.swift:2)") == true, "\(built.warnings.first?.message ?? "")")
            #expect(recording.printed.lines.contains("warning: " + (built.warnings.first?.message ?? "")))
            // ... both added back, 0 alone, 1 beside 0, 1 alone, then a build with 0 back in it
            #expect(fake.builds == [Set(0...5), [2, 3, 4, 5], Set(0...5), [0, 2, 3, 4, 5], Set(0...5), [1, 2, 3, 4, 5], [0, 2, 3, 4, 5]], "\(fake.builds)")
        }
    }

    /// The limit of bisect builds applies to these builds too: those that it leaves unchecked go as collateral, and
    /// the build without them that passed is the one whose products are tested.
    @Test func theOnlyMutantsOfLinesLeftUncheckedAtTheLimitGoAsCollateral() throws {
        try withSession({ $0.recordInfection = false; $0.maxBisectBuilds = 0 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [0]
            // The three lines with one mutant each: 1, 2 and 4
            fake.log = error(session, line: 1) + error(session, line: 2) + error(session, line: 4)
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [0, 1, 5])
            #expect(built.compileErrors.allSatisfy { $0.collateral == true && $0.detail?.contains("--max-bisect-builds, was reached") == true })
            #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
            #expect(built.warnings.first?.message.hasPrefix("3 mutants alone on lines with build errors in none of their mutated branches were removed") == true)
            #expect(built.warnings.first?.message.hasSuffix("(Calc.swift:1, Calc.swift:2, Calc.swift:4)") == true, "\(built.warnings.first?.message ?? "")")
            // No check build: the build without them that passed is the one to test, not built again (#544)
            #expect(fake.builds == [Set(0...5), [2, 3, 4]], "\(fake.builds)")
        }
    }


    /// A build without the only mutant of a line that fails on that line again: the mutant was not the cause, or not
    /// the only one, and goes as collateral; the other line's mutant, the only difference from the build that failed
    /// before the one that passed, is confirmed.
    @Test func theOnlyMutantOfALineWhoseLineFailsAgainWithoutItGoesAsCollateral() throws {
        let recording = try Recording()
        try withSession({ $0.recordInfection = false }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.failsWhen = { _ in fake.builds.count <= 2 }
            fake.duringBuild = { log, _ in
                let text = fake.builds.count == 1 ? self.error(session, line: 1) : self.error(session, line: 1) + self.error(session, line: 2)
                if fake.builds.count <= 2 { try? text.write(to: log, atomically: true, encoding: .utf8) }
            }
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.map(\.mutant.id) == [0, 1])
            #expect(built.compileErrors.map { $0.collateral == true } == [true, false])
            #expect(built.compileErrors.first?.detail?.hasPrefix("excluded as the only mutant on line Calc.swift:1, but the build still fails on that line without it") == true,
                    "\(built.compileErrors.first?.detail ?? "")")
            #expect(session.journal.compileErrors[selection.selected[0].key]?.attribution == .line)
            #expect(session.journal.compileErrors[selection.selected[1].key]?.attribution == .direct)
            #expect(recording.printed.lines.contains("mutant #0 is not examined: the build still fails on its line without it"))
            #expect(built.warnings.map(\.kind) == ["compileErrorLineUnresolved"])
            #expect(built.warnings.first?.message.hasSuffix("(Calc.swift:1)") == true, "\(built.warnings.first?.message ?? "")")
            #expect(fake.builds == [Set(0...5), [1, 2, 3, 4, 5], [2, 3, 4, 5]], "\(fake.builds)")
        }
    }

    /// A check build that fails with an error that the comparisons of the infection check may have caused blames no
    /// mutant: it is made again without the comparisons.
    @Test func aCheckBuildThatFailsOnlyWithTheInfectionCheckIsMadeAgainWithoutIt() throws {
        let recording = try Recording()
        try withSession(progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            // An error where mutant 0's comparison may have put it (its comparison goes, and no mutant is blamed), and one
            // on line 4 outside the branch of mutant 5, its only mutant, which has no infection check: 5 is removed, but
            // the build that passes differs by more than 5 (the comparison of 0 went too), so a build adds 5 back. That
            // build fails with an error that a comparison may cause
            fake.failsWhen = { _ in fake.builds.count == 1 || fake.builds.count == 3 }
            fake.duringBuild = { log, _ in
                let branch = (try? self.position(of: 0, in: session)) ?? (line: 0, column: 0)
                let text = fake.builds.count == 1 ? self.error(session, line: branch.line, column: branch.column) + self.error(session, line: 4)
                    : self.error(session, line: 100000)
                try? text.write(to: log, atomically: true, encoding: .utf8)
            }
            let built = try build(session, selection, fake)
            #expect(built.compileErrors.isEmpty)
            #expect(built.active.map(\.id).sorted() == Array(0...5))
            #expect(session.journal.compileErrors.isEmpty)
            #expect(session.observing.isEmpty)
            #expect(built.warnings.map(\.kind) == ["infectionCheckDropped"])
            #expect(fake.builds == [Set(0...5), [0, 1, 2, 3, 4], Set(0...5), Set(0...5)], "\(fake.builds)")
            #expect(recording.printed.lines.contains("1 mutant removed with others compiles: back in the run"))
            #expect(recording.printed.lines.filter { $0 == "checking 1 mutant removed with others for a build error on their line..." }.count == 2)
        }
    }

    /// A check of mutants removed together whose build fails without a compiler error blames none of them: the run
    /// stops, and nothing unconfirmed is journaled.
    @Test func aCheckBuildThatFailsWithoutACompilerErrorStopsTheRun() throws {
        try withSession({ $0.recordInfection = false }) { session, selection in
            let fake = Fake(session: session)
            fake.failsWhen = { _ in fake.builds.count != 2 }
            fake.duringBuild = { log, _ in
                if fake.builds.count == 3 { try? "Command PhaseScriptExecution failed with a nonzero exit code\n".write(to: log, atomically: true, encoding: .utf8) }
            }
            fake.log = error(session, line: 1) + error(session, line: 2)
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build")
            #expect(fake.builds.count == 3)
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    /// While a line waits for the suspects' bisection, a build without the suspects that fails without a compiler
    /// error gives up no line: the run stops as for any such build.
    @Test func aBuildWithoutTheSuspectsThatFailsWithoutACompilerErrorGivesUpNoLine() throws {
        try withSession({ $0.recordInfection = false; $0.maxBisectBuilds = 1 }) { session, selection in
            let fake = Fake(session: session)
            fake.breaking = [3]
            fake.log = error(session, line: 3) + error(session, line: 1000)
            fake.duringBuild = { log, _ in
                if fake.builds.count == 3 { try? "Command PhaseScriptExecution failed with a nonzero exit code\n".write(to: log, atomically: true, encoding: .utf8) }
            }
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build")
            #expect(stopped?.message.contains("bisect build limit") == false, "\(stopped?.message ?? "")")
            #expect(Array(fake.builds) == [Set(0...5), [], [2, 3, 4]], "\(fake.builds)")
            #expect(session.journal.compileErrors.isEmpty)
        }
    }

    @Test func aSwiftPMBuildWithoutTestProductsSaysSo() throws {
        try withSession({ $0.xcode.runner = .swiftpm }) { session, selection in
            let fake = Fake(session: session)
            fake.xctestrunFiles = (nil, [])
            let stopped = refusal { _ = try build(session, selection, fake) }
            #expect(stopped?.stage == "build" && stopped?.message == Xcode.missingSwiftPMTestProducts(scratchPath: session.xcode.scratchPath))
        }
    }

    // MARK: - The tests

    /// Without `--select-tests` and test options, every test runs, and the journal records that choice.
    @Test func withoutASelectionEveryTestRunsAndTheChoiceIsRecorded() throws {
        try withSession { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!)
            #expect(chosen.selection?.mode == "all" && chosen.selection?.fallback == false && chosen.xcode.options.onlyTesting.isEmpty)
            #expect(chosen.warnings.isEmpty)
            #expect(session.journal.selection == TestSelectionRecord(mode: "all", onlyTesting: [], fallback: false))
        }
    }

    /// `--resume` continues only a run that chose the same tests.
    @Test func resumingNeedsTheTestsOfTheEarlierRun() throws {
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(selection: TestSelectionRecord(mode: "all", onlyTesting: ["CalcTests"], fallback: false))
            earlier.close()
        }) { session, selection in
            let stopped = refusal { _ = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!) }
            #expect(stopped?.stage == "resume" && stopped?.message.contains("the suites chosen (1 then, 0 now)") == true)
        }
    }

    @Test func selectingTestsAutomaticallyIsRecordedAsSuch() throws {
        try withSession({ $0.selectTestsAutomatically = true }) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!)
            #expect(chosen.selection?.mode == "auto")
        }
    }

    /// `--select-tests auto` runs the tests of the test files named after the mutated files, found among the Swift files
    /// in test paths; a mutated file without such a test file makes it run every test, and so does finding none.
    @Test func selectingTestsAutomaticallyNarrowsOnlyWhenEveryMutatedFileHasItsTests() throws {
        let testFiles = [
            "Tests/UnitTests/CalcTests.swift": "final class CalcTests: XCTestCase {}\n",
            // Neither a Swift file nor a file in a test path: never read for tests
            "Tests/UnitTests/CalcTests.txt": "final class CalcTests: XCTestCase {}\n",
            "Support/Helpers.swift": "final class CalcTests {}\n",
        ]
        func xctestrun(_ session: RunSession) throws -> URL {
            let url = Fake(session: session).xctestrunFiles.chosen!
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist: [String: Any] = ["TestConfigurations": [["TestTargets": [["BlueprintName": "UnitTests"]]]]]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url)
            return url
        }
        let found = [TestSelector.Match(sourceFile: "Calc.swift", testFile: "Tests/UnitTests/CalcTests.swift", typeName: "CalcTests")]
        let recording = try Recording()
        try withSession({ $0.selectTestsAutomatically = true }, others: testFiles, progress: recording.recorder) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: try xctestrun(session))
            #expect(chosen.selection?.mode == "auto" && chosen.selection?.fallback == false)
            #expect(chosen.selection?.matches == found && chosen.selection?.unmatchedFiles == nil && chosen.selection?.skipTesting == nil)
            #expect(chosen.xcode.options.onlyTesting == ["UnitTests/CalcTests"] && chosen.warnings.isEmpty)
            #expect(recording.printed.lines.contains("selected tests: UnitTests/CalcTests"))
        }
        // A mutated file without a test file of its name
        var others = testFiles
        others["Sources/Other.swift"] = "func one(_ a: Int, _ b: Int) -> Bool { a == b }\n"
        try withSession({ $0.selectTestsAutomatically = true }, others: others) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: try xctestrun(session))
            #expect(chosen.selection?.fallback == true && chosen.selection?.unmatchedFiles == ["Sources/Other.swift"])
            #expect(chosen.xcode.options.onlyTesting.isEmpty)
            #expect(chosen.warnings.map(\.kind) == ["testSelectionFallback"])
            #expect(chosen.warnings.first?.message == "--select-tests auto found no test file named after Sources/Other.swift; ran all tests for every mutant instead of the tests found for the other files")
        }
        // Five such files are all named, without a count; the progress output says it too
        var five = testFiles
        for n in 1...5 { five["Sources/Other\(n).swift"] = "func one\(n)(_ a: Int, _ b: Int) -> Bool { a == b }\n" }
        let fallback = try Recording()
        try withSession({ $0.selectTestsAutomatically = true }, others: five, progress: fallback.recorder) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: try xctestrun(session))
            let names = (1...5).map { "Sources/Other\($0).swift" }.joined(separator: ", ")
            let message = "--select-tests auto found no test file named after \(names); ran all tests for every mutant instead of the tests found for the other files"
            #expect(chosen.warnings.first?.message == message, "\(chosen.warnings.first?.message ?? "")")
            #expect(fallback.printed.lines.contains(message), "\(fallback.printed.lines)")
        }
        // No test file at all, with --only-testing
        let alone = try Recording()
        try withSession({ $0.selectTestsAutomatically = true; $0.xcode.onlyTesting = ["UnitTests"] }, progress: alone.recorder) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: try xctestrun(session))
            #expect(chosen.selection?.fallback == true && chosen.selection?.unmatchedFiles == ["Calc.swift"])
            #expect(chosen.xcode.options.onlyTesting == ["UnitTests"])
            #expect(chosen.warnings.map(\.message) == ["--select-tests auto found no tests for the mutated files; ran the --only-testing tests instead"])
            #expect(alone.printed.lines.contains("no matching tests found; running the --only-testing tests"))
        }
    }

    /// `--only-testing` or `--skip-testing` alone makes the selection manual; the tests skipped are reported.
    @Test func eitherTestOptionMakesTheSelectionManual() throws {
        try withSession({ $0.xcode.onlyTesting = ["CalcTests"] }) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!)
            #expect(chosen.selection?.mode == "manual" && chosen.selection?.onlyTesting == ["CalcTests"] && chosen.selection?.skipTesting == nil)
        }
        try withSession({ $0.xcode.skipTesting = ["CalcTests/testSlow"] }) { session, selection in
            let chosen = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!)
            #expect(chosen.selection?.mode == "manual" && chosen.selection?.skipTesting == ["CalcTests/testSlow"])
        }
    }

    /// A journal with a baseline but without the tests chosen is not continued.
    @Test func resumingAJournalWithABaselineAndNoChoiceOfTestsIsRefused() throws {
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(baseline: BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
            earlier.close()
        }) { session, selection in
            let stopped = refusal { _ = try session.chooseTests(active: selection.selected, xctestrun: Fake(session: session).xctestrunFiles.chosen!) }
            #expect(stopped?.stage == "resume" && stopped?.message.contains("the journal does not say which tests the run being resumed chose") == true)
        }
    }

    // MARK: - The baseline

    func baseline(_ session: RunSession, _ selection: SelectedMutants, _ fake: Fake, mode: String? = "all") throws -> BaselineResult {
        try session.runBaseline(Xcode(options: session.config.xcode, derivedData: session.derivedData), xctestrun: fake.xctestrunFiles.chosen!,
                                active: selection.selected, sampling: nil, shard: nil, testSelectionMode: mode, runner: fake)
    }

    @Test func aBaselineThatPassesGivesTheEvidenceTheReachAndTheTimeout() throws {
        try withSession({ $0.timeoutFactor = 2; $0.timeoutConstant = 5 }) { session, selection in
            let fake = Fake(session: session)
            let result = try baseline(session, selection, fake)
            #expect(fake.environments.count == 1)
            #expect(result.reached == [0, 1] && result.selector == nil)
            #expect(result.evidence == BaselineEvidence(testCount: 3, passedTests: 3, skippedTests: 0))
            #expect(session.journal.baseline == result.evidence)
            #expect(result.timeout == 25 && result.report.timeoutSeconds == 25 && result.report.reachedCount == 2 && result.report.testCount == 3)
            #expect(result.warnings.isEmpty)
        }
    }

    @Test func aBaselineThatReachesNoSwitchWarnsWithTheLimitedSelection() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.trace = ""
            let result = try baseline(session, selection, fake, mode: "auto")
            #expect(result.warnings.map(\.kind) == ["noReach"])
            #expect(result.warnings.first?.message.contains("The tests were limited (auto)") == true)
        }
    }

    /// With every mutant removed before the build, the build has no switch: nothing can be reached, and the trace
    /// file is not what to check (#622).
    @Test func aBaselineWithoutSwitchesDoesNotWarnAboutReach() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.trace = ""
            let result = try session.runBaseline(Xcode(options: session.config.xcode, derivedData: session.derivedData), xctestrun: fake.xctestrunFiles.chosen!,
                                                 active: [], sampling: nil, shard: nil, testSelectionMode: "all", runner: fake)
            #expect(result.warnings.isEmpty)
            #expect(result.reached.isEmpty)
        }
    }

    @Test func aBaselineThatFailsStopsTheRun() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.outcome = ProcessOutcome(status: 65, timedOut: false, duration: 10)
            fake.summary = Fake.passed(3, failed: 1)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.hasPrefix("tests fail with all mutants off (status 65)") == true)
            #expect(stopped?.message.contains("T/testA()") == true)
            #expect(session.journal.baseline == nil)
        }
    }

    @Test func aBaselineThatRunsNoTestStopsTheRun() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.summary = Fake.passed(0)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.hasPrefix("no tests ran") == true)
        }
    }

    @Test func aBaselineThatDoesNotEndInTimeSaysWhatRan() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.outcome = ProcessOutcome(status: 137, timedOut: true, duration: 600)
            fake.summary = nil
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message.contains("did not end within") == true)
            #expect(stopped?.message.contains("Command (with the tool's environment variables): xcodebuild test-without-building") == true)
        }
    }

    /// `--resume` continues only a run whose baseline ran the same tests.
    @Test func resumingNeedsTheBaselineOfTheEarlierRun() throws {
        try withSession({ $0.resume = true }, beforeJournal: { session in
            let earlier = Journal(url: session.journal.url)
            try earlier.start(fingerprint: "test")
            try earlier.record(baseline: BaselineEvidence(testCount: 4, passedTests: 4, skippedTests: 0))
            earlier.close()
        }) { session, selection in
            let fake = Fake(session: session)
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "resume" && stopped?.message.hasPrefix("the baseline ran 3 tests (0 skipped); the run being resumed ran 4 (0 skipped)") == true)
            fake.summary = Fake.passed(4)
            let resumed = try baseline(session, selection, fake)
            #expect(resumed.evidence.testCount == 4)
        }
    }

    @Test func aRunStoppedDuringTheBaselineEndsAfterIt() throws {
        let stop = RunStop()
        try withSession(stop: stop) { session, selection in
            let fake = Fake(session: session)
            fake.duringTests = { stop.stop(.interrupted) }
            #expect(interrupts { _ = try baseline(session, selection, fake) })
            #expect(session.journal.baseline == nil)
        }
    }

    /// The baseline is a phase of its own; with `--select-tests reach` it records which test reaches which switch.
    @Test func theBaselineIsAPhaseThatRecordsTheReachPerTestOnlyWhenAsked() throws {
        for perTest in [false, true] {
            let recording = try Recording()
            try withSession({ $0.selectTestsByReach = perTest; $0.timeoutFactor = 2; $0.timeoutConstant = 5 }, progress: recording.recorder) { session, selection in
                let fake = Fake(session: session)
                fake.suites = []
                let result = try baseline(session, selection, fake)
                #expect(recording.phases == ["baseline"])
                #expect(recording.printed.lines.contains("baseline (all mutants off, recording reached switches\(perTest ? " per test" : ""))..."))
                #expect((fake.environments.first?["TEST_RUNNER_\(session.names.testTrace)"] == "1") == perTest)
                #expect((result.selector != nil) == perTest)
                if !perTest {
                    #expect(recording.printed.lines.contains("baseline passed: 3 tests in 10.0s, 2 of \(selection.selected.count) switches reached, timeout 25s"))
                }
            }
        }
    }

    /// `--select-tests reach` narrows only when the suites of the result bundle add up to the tests that ran; one
    /// suite alone is said to narrow nothing.
    @Test func narrowingByReachNeedsSuitesThatAddUpToTheTests() throws {
        func suite(_ name: String, _ count: Int) -> TestSuiteInfo { TestSuiteInfo(bundle: "CalcTests", name: name, identifier: name, testCount: count, seconds: nil) }
        let single = "--select-tests reach: the tests are a single suite, so no mutant can be run against fewer tests than all of them; the record still finds the mutants that no test reaches (NotReached)"
        for (suites, usable, one) in [([suite("A", 2)], false, false), ([suite("A", 3)], true, true), ([suite("A", 1), suite("B", 2)], true, false)] {
            let recording = try Recording()
            try withSession({ $0.selectTestsByReach = true }, progress: recording.recorder) { session, selection in
                let fake = Fake(session: session)
                fake.suites = suites
                let result = try baseline(session, selection, fake)
                #expect(result.selector?.usable == usable)
                // (The trace names no test, so no switch counts as reached)
                #expect(result.warnings.map(\.kind) == (usable ? ["noReach"] : ["reachSelectionUnavailable", "noReach"]))
                if !usable {
                    #expect(result.warnings.first?.message == "--select-tests reach: the tests that reach each mutant could not be attributed reliably (the suites in the result bundle do not add up to the 3 tests that ran); every mutant was run against the whole selection")
                }
                #expect(recording.printed.lines.contains(single) == one, "\(suites)")
            }
        }
    }

    /// A baseline that does not end in time says how far it got: from its log, and with `--select-tests reach` from
    /// the trace too, into which the test process then writes the lines of its tests.
    @Test func aBaselineThatDoesNotEndInTimeReadsTheTraceOnlyWhenItHoldsTheTests() throws {
        for perTest in [false, true] {
            try withSession({ $0.selectTestsByReach = perTest }) { session, selection in
                let fake = Fake(session: session)
                fake.outcome = ProcessOutcome(status: 137, timedOut: true, duration: 600)
                fake.summary = nil
                fake.testLog = "Testing started\n"
                fake.trace = "Test Case '-[CalcTests testA]' passed (0.100 seconds).\n"
                let message = refusal { _ = try baseline(session, selection, fake) }?.message ?? ""
                #expect(message.contains(perTest ? "; 1 test had ended when it was stopped." : "; no test was named in the log."), "\(message)")
                #expect(!message.contains("XCTest ran with --parallel"))
            }
        }
    }

    @Test func aSwiftPMBaselineThatDoesNotEndInTimeExplainsItsParallelRun() throws {
        try withSession({ $0.xcode.runner = .swiftpm; $0.selectTestsByReach = true }) { session, selection in
            let fake = Fake(session: session)
            fake.outcome = ProcessOutcome(status: 137, timedOut: true, duration: 600)
            fake.summary = nil
            let message = refusal { _ = try baseline(session, selection, fake) }?.message ?? ""
            #expect(message.contains(". XCTest ran with --parallel (--select-tests reach records one test at a time)"), "\(message)")
        }
    }

    /// A `--only-testing` value that matches no test is named when the baseline ran cleanly and its suites are known,
    /// and not from the suites of a baseline that was stopped or gave no summary.
    @Test func aTestOptionThatMatchesNoTestIsNamedOnlyFromSuitesThatCanBeTrusted() throws {
        let missing = "CalcTests/MissingTests"
        let suites = [TestSuiteInfo(bundle: "CalcTests", name: "CalcTests", identifier: "CalcTests", testCount: 1, seconds: nil)]
        func message(_ outcome: ProcessOutcome, _ summary: TestSummary?, suites: [TestSuiteInfo]?) throws -> String {
            var text = ""
            try withSession({ $0.xcode.onlyTesting = [missing] }) { session, selection in
                let fake = Fake(session: session)
                fake.outcome = outcome
                fake.summary = summary
                fake.suites = suites
                text = refusal { _ = try baseline(session, selection, fake) }?.message ?? ""
            }
            return text
        }
        let named = "\n    --only-testing \(missing)"
        let ranNone = try message(ProcessOutcome(status: 0, timedOut: false, duration: 1), Fake.passed(0), suites: nil)
        #expect(ranNone.hasPrefix("no tests ran") && ranNone.contains(named), "\(ranNone)")
        let failed = try message(ProcessOutcome(status: 0, timedOut: false, duration: 1), Fake.passed(1, failed: 1), suites: suites)
        #expect(failed.contains(named), "\(failed)")
        let noSummary = try message(ProcessOutcome(status: 0, timedOut: false, duration: 1), nil, suites: suites)
        #expect(noSummary.hasPrefix("tests fail with all mutants off") && !noSummary.contains(named), "\(noSummary)")
        let stopped = try message(ProcessOutcome(status: 0, timedOut: true, duration: 600), Fake.passed(0), suites: nil)
        #expect(stopped.contains("did not end within") && !stopped.contains(named), "\(stopped)")
    }

    /// A run of `swift test` whose results give no evidence: the baseline says why, from its log.
    @Test func aBaselineWithoutResultsSaysWhyFromItsLog() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.summary = nil
            fake.testLog = "\(Xcode.unreadableNote): no line named a test; no verdict without them\n"
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline" && stopped?.message == "the run without mutants gives no result: XCTest's lines do not tell what ran: no line named a test")
        }
    }

    /// A baseline whose Swift Testing result file a NUL in a failure's message cut off (#621): its tests fail, and the
    /// console names them.
    @Test func aBaselineWithAnIncompleteSwiftTestingFileSaysThatTestsFail() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            fake.summary = nil
            fake.testLog = "✘ Test aFails() failed after 0.001 seconds with 1 issue.\n\(Xcode.swiftTestingIncompleteNote), and its failed test aFails() is not in it and matches no test by its name; no verdict without it; log: /tmp/b.log\n"
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.stage == "baseline")
            #expect(stopped?.message.hasPrefix("tests fail with all mutants off (status ") == true, "\(stopped?.message ?? "")")
            #expect(stopped?.message.contains("): aFails() (Swift Testing's result file is incomplete, and its failed test aFails() is not in it and matches no test by its name; log: /tmp/b.log)") == true, "\(stopped?.message ?? "")")
            // Five failed tests are named all
            fake.testLog = (1...5).map { "✘ Test a\($0)() failed after 0.001 seconds with 1 issue.\n" }.joined() + "\(Xcode.swiftTestingIncompleteNote), and its lines that the run ended count 6 tests, its headers 8; no verdict without it; log: /tmp/b.log\n"
            let five = refusal { _ = try baseline(session, selection, fake) }
            #expect(five?.message.contains("): a1(), a2(), a3(), a4(), a5() (Swift Testing's") == true, "\(five?.message ?? "")")
            // In the lines of the run with --parallel that wrote the note, each once
            fake.testLog = "✘ Test a1() failed after 0.001 seconds with 1 issue.\n\(Xcode.parallelRerunNote) (a1()): it runs again with --parallel\n" + String(repeating: "✘ Test a2() failed after 0.001 seconds with 1 issue.\n", count: 2) + "\(Xcode.swiftTestingIncompleteNote), and its lines that the run ended count 6 tests, its headers 8; no verdict without it; log: /tmp/b.log\n"
            let rerun = refusal { _ = try baseline(session, selection, fake) }
            #expect(rerun?.message.contains("): a2() (Swift Testing's") == true, "\(rerun?.message ?? "")")
            // Without a failed test in the console: no result
            fake.testLog = "\(Xcode.swiftTestingIncompleteNote), and its lines that the run ended count 6 tests, its headers 8; no verdict without it; log: /tmp/b.log\n"
            let unended = refusal { _ = try baseline(session, selection, fake) }
            #expect(unended?.message == "the run without mutants gives no result: Swift Testing's result file is incomplete, and its lines that the run ended count 6 tests, its headers 8; log: /tmp/b.log")
            // The last note decides: the run with --parallel that followed gave no evidence for another reason
            fake.testLog += "\(Xcode.unreadableNote) (the process of A/b() ended before the test did); no verdict without them\n"
            let later = refusal { _ = try baseline(session, selection, fake) }
            #expect(later?.message == "the run without mutants gives no result: XCTest's lines do not tell what ran (the process of A/b() ended before the test did)")
        }
    }

    /// A baseline whose Swift Testing failures are counted and not all named (#633): the message says why, and the
    /// entry of the tests that are not named comes first.
    @Test func aBaselineWithFailedTestsThatAreNotNamedSaysWhy() throws {
        try withSession { session, selection in
            let fake = Fake(session: session)
            var summary = TestSummary(result: "Failed", totalTestCount: 8, passedTests: 5, failedTests: 2, skippedTests: 1, expectedFailures: 0,
                                      failures: [TestSummary.Failure(test: "?", message: "1 failed Swift Testing test not named"),
                                                 TestSummary.Failure(test: "T/t()", message: "Expectation failed")])
            summary.failuresIncomplete = "Swift Testing's result file is incomplete, and its failed test aFails() is not in it and has a name that 2 tests have"
            fake.summary = summary
            let stopped = refusal { _ = try baseline(session, selection, fake) }
            #expect(stopped?.message.contains("(Swift Testing's result file is incomplete, and its failed test aFails() is not in it and has a name that 2 tests have)\n    ?: 1 failed Swift Testing test not named\n    T/t(): Expectation failed") == true, "\(stopped?.message ?? "")")
            // The failed tests that Swift Testing's console names, also those that are not named in the summary
            fake.testLog = "✘ Test aFails() failed after 0.001 seconds with 1 issue.\n✘ Test bFails() failed after 0.001 seconds with 1 issue.\n"
            let named = refusal { _ = try baseline(session, selection, fake) }
            #expect(named?.message.contains("): aFails(), bFails() (Swift Testing's result file is incomplete, and its failed test aFails() is not in it and has a name that 2 tests have)\n    ?: 1 failed Swift Testing test not named") == true, "\(named?.message ?? "")")
            fake.testLog = ""
            // The run without mutants after the last mutant
            #expect(RunSession.finalFailures(summary, crashes: []) == "T/t(), and failed tests that are not named")
            summary.failuresIncomplete = nil
            #expect(RunSession.finalFailures(summary, crashes: []) == "T/t()")
            #expect(RunSession.finalFailures(nil, crashes: []) == "unknown")
        }
    }

    /// The note of a SwiftPM baseline that passed only with `--parallel` is printed.
    @Test func aSwiftPMBaselineThatPassedOnlyInParallelSaysSo() throws {
        let recording = try Recording()
        try withSession({ $0.xcode.runner = .swiftpm }, progress: recording.recorder) { session, selection in
            let fake = Fake(session: session)
            fake.testLog = "\(Xcode.parallelRerunNote); ran again with --parallel\n"
            _ = try baseline(session, selection, fake)
            #expect(recording.printed.lines.contains { $0.hasPrefix("the run without mutants in one process did not pass; ran again with --parallel (") })
        }
    }
}
