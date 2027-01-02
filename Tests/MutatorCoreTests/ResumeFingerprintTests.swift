import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

/// `--resume` continues a journal only when everything that decides what its observations mean is unchanged.
@Suite struct ResumeFingerprintTests {
    private func configuration(_ change: (inout RunConfiguration) -> Void = { _ in }) -> RunConfiguration {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: URL(fileURLWithPath: "/nonexistent/root"), files: [], changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/nonexistent/work"))
        change(&config)
        return config
    }

    private func parts(_ change: (inout RunConfiguration) -> Void = { _ in }) -> [String] {
        RunSession(config: configuration(change)).fingerprintParts([])
    }

    @Test func optionsThatDecideVerdictsAreInTheFingerprint() {
        let base = parts()
        #expect(base == parts())
        #expect(base != parts { $0.trustSharedSurvivors = true })
        #expect(base != parts { $0.sharedProcess = true })
        #expect(base != parts { $0.directLaunch = false })
        #expect(base != parts { $0.workers = 2 })
        #expect(base != parts { $0.additionalDestinations = ["id=X"] })
        #expect(base != parts { $0.confirmKills = .all })
        #expect(base != parts { $0.confirmKills = .none })
        #expect(base != parts { $0.reuse = true })
        #expect(base != parts { $0.selectTestsByReach = true })
        // With reach, whether survivors of narrowed tests are run against every test decides what a pass means
        #expect(parts { $0.selectTestsByReach = true; $0.recheckSurvivors = true } != parts { $0.selectTestsByReach = true; $0.recheckSurvivors = false })
        #expect(base != parts { $0.timeoutFactor = 5 })
        #expect(base != parts { $0.xcode.skipTesting = ["A"] })
        #expect(base != parts { $0.copyRoot = URL(fileURLWithPath: "/nonexistent") })
    }

    private func environment(_ change: (inout RunConfiguration) -> Void = { _ in }) -> String {
        Reuse.environment(config: configuration(change), toolchain: "xcodebuild: Xcode 27.2")
    }

    /// A macOS package: the same scheme, working directory and destination for xcodebuild and for SwiftPM.
    private func package(_ config: inout RunConfiguration) {
        config.xcode.workingDirectory = "/nonexistent/root/Package"
        config.xcode.scheme = "Package"
        config.xcode.destination = "platform=macOS"
    }

    /// Changing only the runner changes what `--resume` and `--reuse` compare.
    @Test func theRunnerIsPartOfBothIdentities() {
        let xcodebuild = parts { package(&$0) }
        let swiftpm = parts { package(&$0); $0.xcode.runner = .swiftpm }
        #expect(xcodebuild != swiftpm)
        #expect(environment { package(&$0) } != environment { package(&$0); $0.xcode.runner = .swiftpm })
        // Only the part that describes building and testing changed, and the message says what it covers
        let before = RunFingerprint.components(parts: xcodebuild, repositoryState: "s")
        let after = RunFingerprint.components(parts: swiftpm, repositoryState: "s")
        #expect(Set(before.keys).filter { before[$0] != after[$0] } == ["xcode"])
        let words = RunFingerprint.differences(earlier: before, now: after)
        #expect(words?.contains("the runner") == true)
        // No argument or path of the run is in the message
        #expect(words?.contains("/nonexistent") == false)
    }

    /// The same options give the same identities; the places the reports are written to are not part of them.
    @Test func identitiesAreStableAndLeaveOutTheReports() {
        let options: (inout RunConfiguration) -> Void = {
            $0.xcode.extraBuildArguments = ["-quiet", "-jobs", "4"]
            $0.xcode.buildSettings = ["A=1", "A=2"]
            $0.xcode.onlyTesting = ["T/B", "T/A"]
            $0.prepareCommand = "make"
        }
        #expect(parts(options) == parts(options))
        #expect(environment(options) == environment(options))
        let reports: (inout RunConfiguration) -> Void = { options(&$0); $0.reportPaths = ["/nonexistent/report.json"] }
        #expect(parts(options) == parts(reports))
        #expect(environment(options) == environment(reports))
        // The order of the arguments decides what xcodebuild does (a later setting wins), so it is kept
        #expect(parts(options) != parts { options(&$0); $0.xcode.buildSettings = ["A=2", "A=1"] })
        #expect(environment(options) != environment { options(&$0); $0.xcode.extraBuildArguments = ["-jobs", "4", "-quiet"] })
        // Each other input of building and testing is in both
        let changes: [(inout RunConfiguration) -> Void] = [
            { $0.xcode.container = ["-project", "/p/App.xcodeproj"] }, { $0.xcode.scheme = "Other" }, { $0.xcode.destination = "id=X" },
            { $0.xcode.testPlan = "Plan" }, { $0.xcode.extraTestArguments = ["-parallel-testing-enabled", "NO"] },
            { $0.xcode.skipTesting = ["T/C"] }, { $0.xcode.workingDirectory = "/p" }, { $0.prepareCommand = "make other" },
            { $0.selectTestsAutomatically = true }, { $0.selectTestsByReach = true }, { $0.impactMap = URL(fileURLWithPath: "/nonexistent/map.json") },
        ]
        for change in changes {
            #expect(parts(options) != parts { options(&$0); change(&$0) })
            #expect(environment(options) != environment { options(&$0); change(&$0) })
        }
        // An impact map narrows by reach among its suites only: a Killed confirmed there was not run against every
        // test, so --reuse does not hand it to a run with reach alone
        let map = URL(fileURLWithPath: "/nonexistent/map.json")
        #expect(environment { $0.selectTestsByReach = true; $0.impactMap = map } != environment { $0.selectTestsByReach = true })
        // The toolchain is part of the reuse environment
        #expect(Reuse.environment(config: configuration(options), toolchain: "a") != Reuse.environment(config: configuration(options), toolchain: "b"))
    }

    /// The toolchain of the runner; nothing when its command cannot be read.
    @Test func theToolchainFollowsTheRunner() {
        let swift = "swift-driver version: 1.148 Apple Swift version 6.4 (swiftlang-6.4.0.1)\nTarget: arm64-apple-macosx27.0"
        let xcode = "Xcode 27.2\nBuild version 27C100"
        let both: ([String]) -> String? = { $0.first == "swift" ? swift : xcode }
        #expect(BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: both) == "xcodebuild: " + xcode)
        #expect(BuildTestIdentity.toolchain(runner: .swiftpm, interruptedBy: nil, capture: both)?.contains("swift: " + swift) == true)
        #expect(BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: { _ in nil }) == nil)
        #expect(BuildTestIdentity.toolchain(runner: .swiftpm, interruptedBy: nil, capture: { $0.first == "swift" ? nil : xcode }) == nil)
        #if os(macOS)
        #expect(BuildTestIdentity.toolchain(runner: .swiftpm, interruptedBy: nil, capture: { $0.first == "swift" ? swift : nil }) == "swift: " + swift)
        #endif
        // Lines on standard error with a time and a process id are not part of it, so two runs give the same text
        let noisy: (Int) -> ([String]) -> String? = { pid in { _ in "2026-12-25 10:00:00.\(pid) xcodebuild[\(pid):99] Requested but did not find extension point\n" + xcode } }
        #expect(BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: noisy(1)) == BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: noisy(2)))
        #expect(BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: noisy(1)) == "xcodebuild: " + xcode)
        // An output without a version line gives no toolchain
        #expect(BuildTestIdentity.toolchain(runner: .xcodebuild, interruptedBy: nil, capture: { _ in "xcode-select: error: tool 'xcodebuild' requires Xcode" }) == nil)
    }

    /// The version lines are read without the spaces around them: an output with indented lines or spaces at their
    /// ends names the same toolchain as one without, and an indented version line is still found.
    @Test func theVersionLinesAreReadWithoutTheSpacesAroundThem() {
        #expect(BuildTestIdentity.versionLines("  Xcode 27.2 \n\tBuild version 27C100\t\n", xcodebuild: true) == "Xcode 27.2\nBuild version 27C100")
        #expect(BuildTestIdentity.versionLines("Apple Swift version 6.4 \n  Target: arm64-apple-macosx27.0\n", xcodebuild: false)
            == "Apple Swift version 6.4\nTarget: arm64-apple-macosx27.0")
    }

    /// The version commands run where the build runs, where a toolchain manager may pick the toolchain from a file.
    @Test func theToolchainIsReadWhereTheBuildRuns() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let printed = try #require(BuildTestIdentity.capture(["pwd", "-P"], cwd: directory.path, interruptedBy: nil))
        #expect(printed.hasSuffix("/" + directory.lastPathComponent))
    }

    /// An impact map outside the repository that changes in place: its contents are part of the fingerprint, so the
    /// run is refused before the build.
    @Test func theContentsOfAnImpactMapArePartOfTheFingerprint() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-map-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let map = directory.appendingPathComponent("map.json")
        try Data("A".utf8).write(to: map)
        let first = parts { $0.impactMap = map }
        #expect(first == parts { $0.impactMap = map })
        try Data("B".utf8).write(to: map)
        let second = parts { $0.impactMap = map }
        #expect(first != second)
        let changed = RunFingerprint.differences(earlier: RunFingerprint.components(parts: first, repositoryState: "s"),
                                                 now: RunFingerprint.components(parts: second, repositoryState: "s"))
        #expect(changed == "--select-tests or the contents of the impact map")
    }

    /// The tests a run chose are compared on `--resume` themselves, not by their number.
    @Test func aResumedRunMustChooseTheSameTests() {
        let a = TestSelectionRecord(mode: "impact", onlyTesting: ["App/ATests", "App/BTests"], fallback: false, mapDigest: "1")
        // The same path, another map that selects as many suites
        let b = TestSelectionRecord(mode: "impact", onlyTesting: ["App/CTests", "App/DTests"], fallback: false, mapDigest: "2")
        let refusal = TestSelectionRecord.resumeRefusal(earlier: a, now: b, baselineRecorded: true)
        #expect(refusal?.contains("the contents of the impact map") == true)
        #expect(refusal?.contains("not the same ones") == true)
        // The same map read again, with other suites chosen (other test targets in the build)
        #expect(TestSelectionRecord.resumeRefusal(earlier: a, now: .init(mode: "impact", onlyTesting: ["App/CTests", "App/DTests"], fallback: false, mapDigest: "1"),
                                                  baselineRecorded: true) != nil)
        // A fallback to all tests is not the same as a selection, in either direction
        let all = TestSelectionRecord(mode: "impact", onlyTesting: [], fallback: true, mapDigest: "1")
        #expect(TestSelectionRecord.resumeRefusal(earlier: a, now: all, baselineRecorded: true)?.contains("this run fell back") == true)
        #expect(TestSelectionRecord.resumeRefusal(earlier: all, now: a, baselineRecorded: true)?.contains("the run being resumed fell back") == true)
        // Another way of choosing that came to the same suites is not the same selection
        let auto = TestSelectionRecord(mode: "auto", onlyTesting: ["App/ATests", "App/BTests"], fallback: false, mapDigest: "1")
        #expect(TestSelectionRecord.resumeRefusal(earlier: a, now: auto, baselineRecorded: true) == "the way the tests were chosen")
        // The same selection, in another order, is the same
        #expect(TestSelectionRecord.resumeRefusal(earlier: a, now: .init(mode: "impact", onlyTesting: ["App/BTests", "App/ATests"], fallback: false, mapDigest: "1"),
                                                  baselineRecorded: true) == nil)
        // A journal stopped before its selection was written is continued and records it; one with a baseline and
        // no selection is not of this form
        #expect(TestSelectionRecord.resumeRefusal(earlier: nil, now: a, baselineRecorded: false) == nil)
        #expect(TestSelectionRecord.resumeRefusal(earlier: nil, now: a, baselineRecorded: true) != nil)
        // No path in the message
        #expect(refusal?.contains("/") == false)
    }

    /// The way of choosing follows the order of `RunSession`: auto first, then an impact map, else all.
    @Test func theSelectionOfTheIdentityFollowsTheOptions() {
        let map = URL(fileURLWithPath: "/nonexistent/map.json")
        #expect(BuildTestIdentity(config: configuration()).selection == .all)
        #expect(BuildTestIdentity(config: configuration { $0.impactMap = map }).selection == .impact)
        #expect(BuildTestIdentity(config: configuration { $0.selectTestsAutomatically = true }).selection == .auto)
        #expect(BuildTestIdentity(config: configuration { $0.selectTestsAutomatically = true; $0.impactMap = map }).selection == .auto)
    }

    /// The journal keeps the selection, and a new journal forgets it.
    @Test func theJournalKeepsTheSelection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-journal-\(UUID().uuidString)/observations.jsonl")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let record = TestSelectionRecord(mode: "impact", onlyTesting: ["App/ATests"], fallback: false, mapDigest: "1")
        let journal = Journal(url: url)
        try journal.start(fingerprint: "f")
        try journal.record(selection: record)
        try journal.record(baseline: BaselineEvidence(testCount: 2, passedTests: 2, skippedTests: 0))
        journal.close()
        let read = Journal(url: url)
        #expect(read.load())
        #expect(read.selection == record)
        try read.start(fingerprint: "g")
        #expect(read.selection == nil)
        read.close()
    }

    /// The fingerprint and the components that explain it come from one reading of the repository.
    @Test func oneReadingOfTheRepositoryMakesTheFingerprintAndItsComponents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("let a = 1\n".utf8).write(to: directory.appendingPathComponent("A.swift"))
        let made = RunFingerprint.snapshot(parts: ["xcode=x"], repositoryState: "state")
        #expect(made.fingerprint == RunFingerprint.compute(parts: ["xcode=x"], repositoryState: "state"))
        #expect(made.components["sources"] == RunFingerprint.componentHash("state"))
        let read = try RunFingerprint.snapshot(copyRoot: directory, parts: ["xcode=x"], interruptedBy: nil)
        let state = try #require(RunFingerprint.repositoryState(directory, interruptedBy: nil))
        #expect(try read.fingerprint == RunFingerprint.compute(copyRoot: directory, parts: ["xcode=x"], interruptedBy: nil))
        #expect(read.components["sources"] == RunFingerprint.componentHash(state))
        #expect(read == RunFingerprint.snapshot(parts: ["xcode=x"], repositoryState: state))
    }

    /// A pass that was recorded in a shared process under `--trust-shared-survivors` is not a verdict without it.
    @Test func aTrustedPassIsNotFinalWithoutTheOption() {
        let summary = TestSummary(result: "Passed", totalTestCount: 3, passedTests: 3, failedTests: 0, skippedTests: 0, expectedFailures: 0, failures: [])
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 0, timedOut: false, summary: summary, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 1, timeoutSeconds: 10)
        observation.sharedProcess = true
        #expect(!MutantExecutor.isFinal(observation, status: .survived, trustSharedSurvivors: false))
        #expect(MutantExecutor.isFinal(observation, status: .survived, trustSharedSurvivors: true))
        #expect(MutantExecutor.isFinal(observation, status: .killed, trustSharedSurvivors: false))
        observation.sharedProcess = false
        #expect(MutantExecutor.isFinal(observation, status: .survived, trustSharedSurvivors: false))
        observation.sharedProcess = nil
        #expect(MutantExecutor.isFinal(observation, status: .survived, trustSharedSurvivors: false))
    }
}
