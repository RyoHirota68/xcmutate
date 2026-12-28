import Foundation
@testable import MutatorCore
@testable import MutatorRunner
import Testing

@Suite("Shared processes and workers")
struct SharedProcessTests {
    // MARK: What the heartbeat says about a shared process (#582)

    static func hint(_ events: String, mutants: Int = 46, lastEventAgo: TimeInterval? = 70, allJudged: Bool = false, testsStarted: Int = 7) -> String? {
        let now = Date(timeIntervalSince1970: 100_000)
        return MutantExecutor.sharedProcessHint(name: "2", events: events, mutants: mutants, started: now.addingTimeInterval(-125),
                                                lastEvent: lastEventAgo.map { now.addingTimeInterval(-$0) }, now: now, allJudged: allJudged) { testsStarted }
    }

    @Test func aSharedProcessInItsRunsWithoutMutantsSaysHowManyTestsStarted() {
        #expect(Self.hint("HELLO 1 0\nCONTROL 1 ok 3 1.0\n") == "shared process 2 is in its runs without mutants at the start (2m05s, 7 tests started)")
        // Even once every mutant has a result: the process has not got to its mutants
        #expect(Self.hint("HELLO 1 0\n", allJudged: true) == "shared process 2 is in its runs without mutants at the start (2m05s, 7 tests started)")
    }

    @Test func aSharedProcessPastItsStartSaysHowManyOfItsMutantsItIsDoneWith() {
        // Settled mutants and mutants handed back count; the mutant that has begun and not settled is the one running
        let events = "HELLO 1 0\nCONTROL 1 ok 3 1.0\nCONTROL 2 ok 3 1.0\nCLASSES\nBEGIN 45 1\nEND 45 pass 1 3 1.0\nSETTLED 45\n"
            + "SKIP 46 unreached\nBEGIN 47 1\nEND 47 fail 1 3 1.0\tT/test()\nCHECK 47 ok 3 1.0\nDIRECT 47\nSETTLED 47\nBEGIN 48 0\n"
        #expect(Self.hint(events) == "shared process 2 is done with 3 of its 46 mutants (mutant 48 running; last event 1m10s ago)")
        // Between two mutants
        #expect(Self.hint("READY\nPRE 45 ok 3 1.0\nBEGIN 45 1\nEND 45 pass 1 3 1.0\nSETTLED 45\n", lastEventAgo: nil) == "shared process 2 is done with 1 of its 46 mutants")
        #expect(Self.hint("CLASSES\n", lastEventAgo: 0) == "shared process 2 is done with 0 of its 46 mutants (last event 0s ago)")
    }

    @Test func aSharedProcessThatHasEndedOrHasNoMutantsSaysNothingUntilEveryMutantHasAResult() {
        #expect(Self.hint("CLASSES\nBEGIN 45 1\nEND 45 pass 1 3 1.0\nSETTLED 45\nDONE\n") == nil)
        // A process that only counts the tests of its unit
        #expect(Self.hint("CLASSES\n", mutants: 0) == nil)
        #expect(Self.hint("CLASSES\nBEGIN 45 1\n", allJudged: true) == "shared process 2 has not ended yet")
        #expect(Self.hint("CLASSES\nDONE\n", allJudged: true) == "shared process 2 has not ended yet")
    }

    // MARK: What the driver reports

    static func events(_ text: String) -> SharedProcess.Events {
        var events = SharedProcess.Events()
        for line in text.split(separator: "\n") { events.consume(String(line)) }
        return events
    }

    static let log = """
    HELLO 4242 1
    CONTROL 1 ok 94 0.21
    CONTROL 2 ok 94 0.15
    SKIP 6 launch
    SKIP 30 uneven
    SKIP 31 unreached
    BEGIN 0
    END 0 fail 3 94 0.05\tCartTests/testTotal()\tCartTests/testEmpty()
    CHECK 0 ok 94 0.14
    DIRECT 0
    SETTLED 0
    BEGIN 1
    END 1 pass 2 94 0.15
    SETTLED 1
    BEGIN 2
    END 2 pass 0 94 0.15
    SETTLED 2
    BEGIN 3
    END 3 fail 0 7 0.02\tA/b()
    CHECK 3 ok 94 0.14
    SETTLED 3
    BEGIN 4
    END 4 error 1 90 0.15
    CHECK 4 ok 94 0.14
    SETTLED 4
    BEGIN 5
    END 5 fail 1 3 0.01\tA/c()
    """

    @Test func entriesWithTheSameTestsAreRunOneAfterAnother() {
        let a = ["A"], b = ["B", "C"]
        let entries: [SharedProcess.Entry] = [
            .init(id: 5, only: b, tests: 2), .init(id: 1, only: a, tests: 1), .init(id: 2, only: nil, tests: nil),
            .init(id: 3, only: b, tests: 2), .init(id: 4, only: a, tests: 1), .init(id: 6, only: nil, tests: nil),
            .init(id: 7, only: ["C", "B"], tests: 2),
        ]
        let grouped = SharedProcess.groupedByTests(entries)
        // Groups in the order of their first entry, the entries of each in their order; the first entry stays first.
        // The same tests named in another order are another group, as the driver compares them
        #expect(grouped.map(\.id) == [5, 3, 1, 4, 2, 6, 7])
        #expect(grouped.map(\.only) == [b, b, a, a, nil, nil, ["C", "B"]])
        #expect(grouped.map(\.tests) == [2, 2, 1, 1, nil, nil, 2])
        #expect(SharedProcess.groupedByTests([]).isEmpty)
    }

    @Test func eventsAreParsed() {
        let events = Self.events(Self.log)
        #expect(events.processID == 4242)
        #expect(events.controlsPassed)
        #expect(events.controls[1]?.tests == 94)
        #expect(events.skipped == [6: "launch", 30: "uneven", 31: "unreached"])
        #expect(events.ended[0]?.failed == ["CartTests/testTotal()", "CartTests/testEmpty()"])
        #expect(events.ended[0]?.activations == 3)
        // #5 failed and its check run has not been reported: it is still the current mutant
        #expect(events.current == 5)
        #expect(!events.done)
    }

    @Test func verdictsFromAProcessThatEnded() {
        let events = Self.events(Self.log)
        func verdict(_ id: Int, _ ending: SharedProcess.Ending = .exited) -> SharedProcess.Verdict {
            SharedProcess.verdict(for: id, events: events, ending: ending)
        }
        // Failed with the switch active, and the tests passed again without it: the only case that is final
        #expect(verdict(0) == .killed(failed: ["CartTests/testTotal()", "CartTests/testEmpty()"], tests: 94, seconds: 0.05))
        #expect(verdict(1) == .survived(tests: 94, seconds: 0.15))
        func isAlone(_ v: SharedProcess.Verdict) -> Bool { if case .alone = v { true } else { false } }
        // Passed or failed without ever being evaluated as active: not a result of the mutant
        #expect(isAlone(verdict(2)))
        #expect(isAlone(verdict(3)))
        // A run with a different test count
        #expect(isAlone(verdict(4)))
        // Failed, but the process ended before the tests passed again without it
        #expect(isAlone(verdict(5)))
        // Evaluated at launch or unevenly
        #expect(isAlone(verdict(6)))
        #expect(isAlone(verdict(30)))
        // Not at all in this process: with one unit the executor runs it alone, with several it asks the other units
        #expect(verdict(31) == .unreached)
        // Never started: goes to the next process
        #expect(verdict(7) == .notRun)
    }

    /// A failing run that came after another mutant's passing run is a detection only if the mutant fails the
    /// tests again right after they have passed without mutants: the earlier mutant may have left state in the
    /// process (a singleton that its tearDown no longer clears) that fails the test, and the failing run may clear it.
    @Test func aFailingRunAfterAnotherMutantCountsOnlyWhenItFailsAgain() {
        func events(_ tail: String) -> SharedProcess.Events {
            Self.events("HELLO 1 0\nCONTROL 1 ok 3 0.1\nCONTROL 2 ok 3 0.1\nBEGIN 3\nEND 3 pass 2 3 0.1\nSETTLED 3\nBEGIN 4\nEND 4 fail 2 3 0.1\tStoreTests/testAddA()\nCHECK 4 ok 3 0.1\n" + tail)
        }
        func isAlone(_ v: SharedProcess.Verdict, _ text: String) -> Bool { if case let .alone(reason) = v { text.isEmpty || reason.contains(text) } else { false } }
        // Passed the second time: the first failure was not the mutant's doing
        let passedAgain = events("AGAIN 4 pass 2 3 0.1\nSETTLED 4\nDONE\n")
        #expect(isAlone(SharedProcess.verdict(for: 4, events: passedAgain, ending: .done), "state left by an earlier mutant"))
        #expect(passedAgain.current == nil)
        // Failed again, and the tests passed without it afterwards: detected
        let failedAgain = events("AGAIN 4 fail 2 3 0.2\tStoreTests/testAddA()\nCHECK2 4 ok 3 0.1\nSETTLED 4\nDONE\n")
        #expect(SharedProcess.verdict(for: 4, events: failedAgain, ending: .done) == .killed(failed: ["StoreTests/testAddA()"], tests: 3, seconds: 0.1 + 0.2))
        // Failed again without the switch being evaluated as active, or the tests do not pass afterwards: not judged here
        #expect(isAlone(SharedProcess.verdict(for: 4, events: events("AGAIN 4 fail 0 3 0.2\tA/b()\nCHECK2 4 ok 3 0.1\nSETTLED 4\nDONE\n"), ending: .done), "second time"))
        #expect(isAlone(SharedProcess.verdict(for: 4, events: events("AGAIN 4 fail 2 3 0.2\tA/b()\nCHECK2 4 fail 3 0.1\nSTOP dirty\nDONE\n"), ending: .done), ""))
        // The second run ran another number of tests
        #expect(isAlone(SharedProcess.verdict(for: 4, events: events("AGAIN 4 error 2 2 0.2\nCHECK2 4 ok 3 0.1\nSETTLED 4\nDONE\n"), ending: .done), "second run"))
        // Not repeated at all (a driver that stopped): the failing run alone is not enough
        #expect(isAlone(SharedProcess.verdict(for: 4, events: events("SETTLED 4\nDONE\n"), ending: .done), "not confirmed"))
        // While the driver is still at it, the mutant is the current one and has no verdict that the executor may take
        let running = events("")
        #expect(running.current == 4)
        #expect(isAlone(SharedProcess.verdict(for: 4, events: running, ending: .exited), ""))
        // --confirm-kills none: the failing run counts as it is (no confirmation)
        #expect(SharedProcess.verdict(for: 4, events: events("SETTLED 4\nDONE\n"), ending: .done, confirmation: .none)
                == .killed(failed: ["StoreTests/testAddA()"], tests: 3, seconds: 0.1))
    }

    @Test func aCheckThatFailsDoesNotCountAsKilled() {
        let events = Self.events("""
        HELLO 1 0
        CONTROL 1 ok 3 0.1
        CONTROL 2 ok 3 0.1
        BEGIN 8
        END 8 fail 1 1 0.1\tA/b()
        CHECK 8 fail 3 0.1
        STOP dirty
        DONE
        """)
        #expect(events.done)
        #expect(events.stop == "dirty")
        guard case .alone = SharedProcess.verdict(for: 8, events: events, ending: .done) else {
            Issue.record("a mutant whose check run failed must be run alone")
            return
        }
    }

    @Test func aMutantThatWasRunningWhenTheProcessEndedIsRunAlone() {
        let events = Self.events("HELLO 1 0\nCONTROL 1 ok 3 0.1\nCONTROL 2 ok 3 0.1\nBEGIN 8\n")
        #expect(events.current == 8)
        for ending in [SharedProcess.Ending.exited, .timedOut] {
            guard case .alone = SharedProcess.verdict(for: 8, events: events, ending: ending) else {
                Issue.record("expected .alone for \(ending)")
                return
            }
        }
        #expect(SharedProcess.verdict(for: 9, events: events, ending: .exited) == .notRun)
    }

    @Test func aFailingRunInASharedProcessIsKilledOnTheDriversReport() {
        let summary = TestSummary(result: "Failed", totalTestCount: 94, passedTests: 93, failedTests: 1, skippedTests: 0, expectedFailures: 0,
                                  failures: [.init(test: "CartTests/testTotal()", message: "x")])
        var observation = MutantObservation(key: "k", id: 1, attempt: 1, exitStatus: 65, timedOut: false, summary: summary, activated: true,
                                            runnerErrorPattern: nil, durationSeconds: 0.1, timeoutSeconds: 30)
        observation.sharedProcess = true
        let baseline = BaselineEvidence(testCount: 94, passedTests: 94, skippedTests: 0)
        let judged = Judgement.classify(observation, baseline: baseline)
        #expect(judged.status == .killed)
        #expect(judged.killedBy == ["CartTests/testTotal()"])
        // Another number of tests than the baseline is not judged, as with one process per mutant
        #expect(Judgement.classify(observation, baseline: BaselineEvidence(testCount: 12, passedTests: 12, skippedTests: 0)).status == .runnerError)
        // Without the activation record it is never a result of the mutant
        observation.activated = false
        #expect(Judgement.classify(observation, baseline: baseline).status == .runnerError)
    }

    // MARK: Which target a shared process can serve

    static func options(only: [String] = [], skip: [String] = [], testArguments: [String] = []) -> XcodeOptions {
        XcodeOptions(container: [], scheme: "App", destination: "id=X", testPlan: nil, extraBuildArguments: [], extraTestArguments: testArguments,
                     onlyTesting: only, skipTesting: skip, buildSettings: [])
    }

    static var unit: [String: Any] { [
        "BlueprintName": "AppTests", "ProductModuleName": "AppTests", "TestHostPath": "__TESTROOT__/Debug-iphonesimulator/App.app",
        "TestBundlePath": "__TESTHOST__/PlugIns/AppTests.xctest", "SkipTestIdentifiers": ["SlowTests", "CartTests/testFlaky"],
        "EnvironmentVariables": ["TERM": "dumb"],
    ] }
    static var ui: [String: Any] { ["BlueprintName": "AppUITests", "IsUITestBundle": true, "TestBundlePath": "__TESTHOST__/PlugIns/AppUITests.xctest"] }

    @Test func oneUnitTestTargetIsServed() throws {
        let plist: [String: Any] = ["__xctestrun_metadata__": ["FormatVersion": 1], "AppTests": Self.unit, "AppUITests": Self.ui]
        let units = try SharedProcess.units(plist: plist, productsDirectory: "/p",
                                            options: Self.options(only: ["AppTests/CartTests", "AppTests/PriceTests/rounding()"], skip: ["AppTests/CartTests/testSlow"])).get()
        #expect(units.count == 1)
        let target = units[0]
        #expect(target.blueprintName == "AppTests")
        #expect(target.hostPath == "/p/Debug-iphonesimulator/App.app")
        #expect(target.isAppHosted)
        #expect(target.environment == ["TERM": "dumb"])
        #expect(target.bundlePath == "/p/Debug-iphonesimulator/App.app/PlugIns/AppTests.xctest")
        #expect(target.only == ["CartTests", "PriceTests/rounding()"])
        // --skip-testing and the identifiers that the test plan disables
        #expect(target.skip == ["CartTests/testSlow", "SlowTests", "CartTests/testFlaky"])
        #expect(target.configurationName == nil)
        // The whole target
        #expect(try SharedProcess.units(plist: plist, productsDirectory: "/p", options: Self.options(only: ["AppTests"])).get()[0].only == [])
    }

    @Test func aUITargetIsNotServedAndSeveralConfigurationsAreSeveralUnits() throws {
        let plist: [String: Any] = ["__xctestrun_metadata__": ["FormatVersion": 1], "AppTests": Self.unit, "AppUITests": Self.ui]
        func failure(_ plist: [String: Any], _ options: XcodeOptions) -> String? {
            if case let .failure(reason) = SharedProcess.units(plist: plist, productsDirectory: "/p", options: options) { return reason.description }
            return nil
        }
        // No selection: the UI target would run too
        #expect(failure(plist, Self.options())?.contains("UI test target") == true)
        #expect(failure(plist, Self.options(only: ["AppUITests"]))?.contains("UI test target") == true)
        // Leaving the UI target out makes it one unit
        #expect(failure(plist, Self.options(skip: ["AppUITests"])) == nil)
        #expect(failure(plist, Self.options(only: ["Other"]))?.contains("no test target") == true)

        let twoConfigurations: [String: Any] = ["TestConfigurations": [["Name": "ja", "TestTargets": [Self.unit]], ["Name": "en", "TestTargets": [Self.unit]]]]
        let both = try SharedProcess.units(plist: twoConfigurations, productsDirectory: "/p", options: Self.options()).get()
        #expect(both.map(\.configurationName) == ["ja", "en"])
        #expect(both.map(\.label) == ["ja / AppTests", "en / AppTests"])
        let chosen = try SharedProcess.units(plist: twoConfigurations, productsDirectory: "/p",
                                             options: Self.options(testArguments: ["-only-test-configuration", "en"])).get()
        #expect(chosen.map(\.configurationName) == ["en"])
    }

    @Test func theSessionXctestrunRunsOnlyTheDriverInTheSameHost() throws {
        let plist: [String: Any] = ["TestConfigurations": [["Name": "ja", "TestTargets": [Self.unit, Self.ui]], ["Name": "en", "TestTargets": [Self.unit]]],
                                    "__xctestrun_metadata__": ["FormatVersion": 2]]
        let target = try SharedProcess.units(plist: plist, productsDirectory: "/p",
                                             options: Self.options(only: ["AppTests"], testArguments: ["-only-test-configuration", "ja"])).get()[0]
        let session = SharedProcess.sessionPlist(plist, productsDirectory: "/p", target: target, driverBundle: "/w/Driver.xctest", environment: ["A": "1"])
        let configurations = try #require(session["TestConfigurations"] as? [[String: Any]])
        #expect(configurations.count == 1)
        let targets = try #require(configurations[0]["TestTargets"] as? [[String: Any]])
        #expect(targets.count == 1)
        let entry = targets[0]
        #expect(entry["TestBundlePath"] as? String == "/w/Driver.xctest")
        #expect(entry["TestHostPath"] as? String == "/p/Debug-iphonesimulator/App.app")
        #expect(entry["OnlyTestIdentifiers"] as? [String] == ["XCMutateSharedProcess/testRunMutants"])
        #expect(entry["SkipTestIdentifiers"] == nil)
        #expect(entry["EnvironmentVariables"] as? [String: String] == ["TERM": "dumb", "A": "1"])
    }

    @Test func theDriverIsCompiledForThePlatformOfTheTestBundle() {
        let output = """
        /p/AppTests.xctest/AppTests:
        Load command 10
              cmd LC_BUILD_VERSION
          cmdsize 32
         platform IOSSIMULATOR
            minos 18.0
              sdk 27.2
        """
        let version = SharedProcess.buildVersion(vtoolOutput: output)
        #expect(version?.platform == "IOSSIMULATOR")
        #expect(version?.minimumOS == "18.0")
        #expect(SharedProcess.toolchainTarget(platform: "IOSSIMULATOR", minimumOS: "18.0", architecture: "arm64")?.triple == "arm64-apple-ios18.0-simulator")
        #expect(SharedProcess.toolchainTarget(platform: "MACOS", minimumOS: "14.0", architecture: "arm64")?.sdk == "macosx")
        // Platforms that were not tried are not guessed
        #expect(SharedProcess.toolchainTarget(platform: "WATCHOSSIMULATOR", minimumOS: "11.0", architecture: "arm64") == nil)
        #expect(SharedProcess.requestedConfigurations(["-only-test-configuration", "en", "-only-test-configuration:ja", "-quiet"]) == ["en", "ja"])
    }

    /// A 64-bit Mach-O header followed by the given load commands.
    static func thinMachO(cpuType: UInt32, commands: [[UInt32]]) -> Data {
        func le(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * UInt32($0))) & 0xFF) } }
        let body = commands.flatMap { $0.flatMap(le) }
        let header: [UInt32] = [0xFEED_FACF, cpuType, 0, 8, UInt32(commands.count), UInt32(body.count), 0, 0]
        return Data(header.flatMap(le) + body)
    }

    static func buildVersionCommand(platform: UInt32, minimumOS: UInt32) -> [UInt32] {
        [0x32, 24, platform, minimumOS, 0x001B_0200, 0]
    }

    @Test func thePlatformIsReadFromTheLoadCommandsWithoutAProcess() throws {
        let segment: [UInt32] = [0x19, 16, 0, 0] // another load command before LC_BUILD_VERSION
        let simulator = Self.thinMachO(cpuType: 0x0100_000C, commands: [segment, Self.buildVersionCommand(platform: 7, minimumOS: 0x0012_0000)])
        let version = try #require(MachOBuildVersion.parse(simulator, architecture: "arm64"))
        #expect(version.platform == "IOSSIMULATOR")
        #expect(version.minimumOS == "18.0")
        #expect(MachOBuildVersion.parse(Self.thinMachO(cpuType: 0x0100_000C, commands: [Self.buildVersionCommand(platform: 1, minimumOS: 0x000E_0601)]),
                                        architecture: "arm64")?.minimumOS == "14.6.1")
        // A platform without a name in vtool's list keeps its number, and the driver is not built for it
        #expect(MachOBuildVersion.parse(Self.thinMachO(cpuType: 0x0100_000C, commands: [Self.buildVersionCommand(platform: 99, minimumOS: 0x0001_0000)]),
                                        architecture: "arm64")?.platform == "99")

        // Universal: the slice of the machine's architecture, else the first
        func be(_ value: UInt32) -> [UInt8] { (0..<4).reversed().map { UInt8((value >> (8 * UInt32($0))) & 0xFF) } }
        let intel = Self.thinMachO(cpuType: 0x0100_0007, commands: [Self.buildVersionCommand(platform: 1, minimumOS: 0x000D_0000)])
        let arm = Self.thinMachO(cpuType: 0x0100_000C, commands: [Self.buildVersionCommand(platform: 7, minimumOS: 0x0011_0000)])
        let headerSize = 8 + 2 * 20
        var fat = Data(be(0xCAFE_BABE) + be(2))
        fat.append(contentsOf: be(0x0100_0007) + be(3) + be(UInt32(headerSize)) + be(UInt32(intel.count)) + be(0))
        fat.append(contentsOf: be(0x0100_000C) + be(0) + be(UInt32(headerSize + intel.count)) + be(UInt32(arm.count)) + be(0))
        fat.append(intel)
        fat.append(arm)
        #expect(MachOBuildVersion.parse(fat, architecture: "arm64")?.platform == "IOSSIMULATOR")
        #expect(MachOBuildVersion.parse(fat, architecture: "x86_64")?.platform == "MACOS")
        #expect(MachOBuildVersion.parse(fat, architecture: "riscv")?.minimumOS == "13.0")

        // Nothing is guessed: no LC_BUILD_VERSION, a command that runs past the commands, a truncated file, another format
        #expect(MachOBuildVersion.parse(Self.thinMachO(cpuType: 0x0100_000C, commands: [segment]), architecture: "arm64") == nil)
        #expect(MachOBuildVersion.parse(Self.thinMachO(cpuType: 0x0100_000C, commands: [[0x32, 200, 7, 0x0012_0000, 0, 0]]), architecture: "arm64") == nil)
        #expect(MachOBuildVersion.parse(simulator.prefix(40), architecture: "arm64") == nil)
        #expect(MachOBuildVersion.parse(fat.prefix(30), architecture: "arm64") == nil)
        #expect(MachOBuildVersion.parse(Data("#!/bin/sh\n".utf8), architecture: "arm64") == nil)
        #expect(MachOBuildVersion.read(path: "/nonexistent/binary", architecture: "arm64") == nil)
    }

    // MARK: An xcrun call of the driver build, with a fixed clock and a stand-in for the process

    struct XcrunLaunch: Equatable {
        var arguments: [String]
        var log: String
        var timeout: TimeInterval
    }

    struct LaunchFailed: Error {}

    /// Calls `xcrunOutput` at a fixed time with `remaining` seconds to the deadline, in a directory of its own that holds
    /// an unrelated file. A launch writes `log` to the log file and then ends as `end` says. Returns the result, the
    /// launches and the names left in the directory, which is removed afterwards.
    static func callXcrun(
        remaining: TimeInterval, log text: String = "partial output\n",
        end: @escaping () throws -> ProcessOutcome = { ProcessOutcome(status: 0, timedOut: false, duration: 0) }
    ) throws -> (result: Result<String, SharedProcess.Unavailable>, launches: [XcrunLaunch], left: [String], directory: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-xcrun-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "not the log\n".write(to: directory.appendingPathComponent("unrelated.txt"), atomically: false, encoding: .utf8)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var launches: [XcrunLaunch] = []
        let result = SharedProcess.xcrunOutput(["--find", "vtool"], deadline: now.addingTimeInterval(remaining), directory: directory,
                                               now: { now }) { arguments, log, timeout in
            launches.append(XcrunLaunch(arguments: arguments, log: log, timeout: timeout))
            try text.write(toFile: log, atomically: false, encoding: .utf8)
            return try end()
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        return (result, launches, left, directory.path)
    }

    /// No call is started once the budget is spent, also at the very instant of the deadline.
    @Test(arguments: [-1.0, 0.0])
    func anXcrunCallIsNotStartedWithoutTimeLeft(remaining: TimeInterval) throws {
        let call = try Self.callXcrun(remaining: remaining)
        #expect(call.result == .failure(SharedProcess.Unavailable(
            "xcrun --find vtool was not started: the xcrun calls of the driver build took \(Int(SharedProcess.xcrunTimeout)) s")))
        #expect(call.launches.isEmpty)
        #expect(call.left == ["unrelated.txt"])
    }

    /// A call with time left gets exactly that time as its timeout, its log in the given directory, and the output of a
    /// call that succeeded although the log is removed.
    @Test func anXcrunCallWithTimeLeftGetsItAsTheTimeout() throws {
        let call = try Self.callXcrun(remaining: 42.5, log: "/usr/bin/vtool\n")
        #expect(call.result == .success("/usr/bin/vtool\n"))
        #expect(call.launches.map(\.arguments) == [["--find", "vtool"]])
        #expect(call.launches.map(\.timeout) == [42.5])
        let log = try #require(call.launches.first?.log)
        #expect(log.hasPrefix(call.directory + "/"))
        #expect(!log.dropFirst(call.directory.count + 1).contains("/"))
        #expect(call.left == ["unrelated.txt"])
    }

    /// A call that could not be started, that failed or that ran out of time says so, and its log is removed and
    /// nothing else.
    @Test func anXcrunCallThatGaveNothingRemovesOnlyItsLog() throws {
        let cases: [(end: () throws -> ProcessOutcome, problem: String)] = [
            ({ throw LaunchFailed() }, "xcrun --find vtool could not be started"),
            ({ ProcessOutcome(status: 1, timedOut: false, duration: 1) }, "xcrun --find vtool failed"),
            ({ ProcessOutcome(status: 143, timedOut: true, duration: 42.5) },
             "xcrun --find vtool did not finish within the \(Int(SharedProcess.xcrunTimeout)) s of the xcrun calls of the driver build"),
        ]
        for (end, problem) in cases {
            let call = try Self.callXcrun(remaining: 42.5, end: end)
            #expect(call.result == .failure(SharedProcess.Unavailable(problem)))
            #expect(call.launches.count == 1, "\(problem)")
            #expect(call.left == ["unrelated.txt"], "\(problem)")
        }
    }

    /// Universal files in more shapes, the smallest load command, and a file too short for a magic number.
    @Test func moreShapesOfMachOFilesAreRead() throws {
        func be32(_ value: UInt32) -> [UInt8] { (0..<4).reversed().map { UInt8((value >> (8 * UInt32($0))) & 0xFF) } }
        func be64(_ value: UInt64) -> [UInt8] { (0..<8).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xFF) } }
        let intel = Self.thinMachO(cpuType: 0x0100_0007, commands: [Self.buildVersionCommand(platform: 1, minimumOS: 0x000D_0000)])
        let arm = Self.thinMachO(cpuType: 0x0100_000C, commands: [Self.buildVersionCommand(platform: 7, minimumOS: 0x0011_0000)])
        /// A universal file of `slices`: each entry names a CPU type and the index of its slice, or nil for an empty
        /// slice at the end of the file.
        func universal(_ entries: [(cpu: UInt32, slice: Int?)], _ slices: [Data], is64: Bool = false) -> Data {
            var offsets: [Int] = []
            var end = 8 + entries.count * (is64 ? 32 : 20)
            for slice in slices { offsets.append(end); end += slice.count }
            var data = Data(be32(is64 ? 0xCAFE_BABF : 0xCAFE_BABE) + be32(UInt32(entries.count)))
            for entry in entries {
                let offset = entry.slice.map { offsets[$0] } ?? end
                let size = entry.slice.map { slices[$0].count } ?? 0
                if is64 {
                    data.append(contentsOf: be32(entry.cpu) + be32(0) + be64(UInt64(offset)) + be64(UInt64(size)) + be32(0) + be32(0))
                } else {
                    data.append(contentsOf: be32(entry.cpu) + be32(0) + be32(UInt32(offset)) + be32(UInt32(size)) + be32(0))
                }
            }
            for slice in slices { data.append(slice) }
            return data
        }
        // The slice of x86_64 when it is not the first, and the 64-bit table
        #expect(MachOBuildVersion.parse(universal([(0x0100_000C, 0), (0x0100_0007, 1)], [arm, intel]), architecture: "x86_64")?.platform == "MACOS")
        #expect(MachOBuildVersion.parse(universal([(0x0100_0007, 0), (0x0100_000C, 1)], [intel, arm], is64: true), architecture: "arm64")?.platform == "IOSSIMULATOR")
        // An empty slice at the end of the file, and as many slices as are read (64) but not more
        #expect(MachOBuildVersion.parse(universal([(0x0100_0007, nil), (0x0100_000C, 0)], [arm]), architecture: "arm64")?.platform == "IOSSIMULATOR")
        #expect(MachOBuildVersion.parse(universal(Array(repeating: (0x0100_000C, 0), count: 64), [arm]), architecture: "arm64")?.platform == "IOSSIMULATOR")
        #expect(MachOBuildVersion.parse(universal(Array(repeating: (0x0100_000C, 0), count: 65), [arm]), architecture: "arm64") == nil)
        // A load command of 8 bytes, the smallest, before LC_BUILD_VERSION
        let small = Self.thinMachO(cpuType: 0x0100_000C, commands: [[0x19, 8], Self.buildVersionCommand(platform: 7, minimumOS: 0x0012_0000)])
        #expect(MachOBuildVersion.parse(small, architecture: "arm64")?.platform == "IOSSIMULATOR")
        #expect(MachOBuildVersion.parse(Data([0xCA, 0xFE]), architecture: "arm64") == nil)

        // A 32-bit table whose last entry ends right after its size (the align field cut off) is still read. The only
        // bytes such a file has are the table's, so the slice lies inside the table: a 64-bit Mach-O of 56 bytes from
        // the second word of entry 1 to the end of entry 3. Its words that fall on an entry's offset and size are 0
        // (cputype, cpusubtype, flags, reserved, minos, sdk), so every entry stays inside the file.
        let inTable = Self.thinMachO(cpuType: 0, commands: [[0x32, 24, 7, 0, 0, 0]])
        #expect(inTable.count == 56)
        var cut = Data(be32(0xCAFE_BABE) + be32(5))
        cut.append(contentsOf: be32(0x0100_000C) + be32(0) + be32(32) + be32(56) + be32(0)) // entry 0: the slice
        cut.append(contentsOf: be32(0)) // the CPU type of entry 1
        cut.append(inTable) // the rest of entries 1 to 3
        cut.append(contentsOf: be32(0) + be32(0) + be32(0) + be32(0)) // entry 4 without its align
        #expect(cut.count == 104)
        let read = MachOBuildVersion.parse(cut, architecture: "arm64")
        #expect(read?.platform == "IOSSIMULATOR")
        #expect(read?.minimumOS == "0.0")
        #expect(MachOBuildVersion.parse(cut.dropLast(), architecture: "arm64") == nil)
    }

    #if os(macOS)
    /// The same platform and minimum OS as `vtool -show-build` prints for real files.
    @Test func theLoadCommandsGiveWhatVtoolPrints() throws {
        var files = ["/usr/bin/true"]
        if let executable = Bundle.main.executablePath { files.append(executable) }
        for file in files {
            let vtool = try Subprocess.capture(["/usr/bin/xcrun", "vtool", "-show-build", file], timeout: 120, interruptedBy: nil)
            let fromVtool = try #require(SharedProcess.buildVersion(vtoolOutput: vtool.output), "\(file): \(vtool.output)")
            for architecture in ["arm64", "x86_64"] {
                let read = try #require(MachOBuildVersion.read(path: file, architecture: architecture), "\(file)")
                #expect(read.platform == fromVtool.platform, "\(file)")
                #expect(read.minimumOS == fromVtool.minimumOS, "\(file)")
            }
        }
    }

    @Test func anXcrunCallOfTheDriverBuildSaysWhyItGaveNothing() throws {
        let deadline = Date().addingTimeInterval(SharedProcess.xcrunTimeout)
        #expect(SharedProcess.xcrunOutput(["--find", "xcmutate-no-such-tool"], deadline: deadline, interruptedBy: nil)
            == .failure(SharedProcess.Unavailable("xcrun --find xcmutate-no-such-tool failed")))
        let path = try SharedProcess.xcrunOutput(["--find", "vtool"], deadline: deadline, interruptedBy: nil).get()
        #expect(path.hasSuffix("vtool\n"))
        #expect(throws: SharedProcess.Unavailable("the platform of /nonexistent/binary could not be read: xcrun vtool -show-build /nonexistent/binary failed")) {
            try SharedProcess.buildVersionFromVtool(binary: "/nonexistent/binary", deadline: deadline, interruptedBy: nil)
        }
        // The calls share one budget: none is started after it is spent
        #expect(SharedProcess.xcrunOutput(["--find", "vtool"], deadline: Date().addingTimeInterval(-1), interruptedBy: nil)
            == .failure(SharedProcess.Unavailable("xcrun --find vtool was not started: the xcrun calls of the driver build took \(Int(SharedProcess.xcrunTimeout)) s")))
    }

    /// A call that is still running at the deadline is stopped and named as out of time.
    @Test func anXcrunCallThatOutlastsTheBudgetIsStopped() {
        #expect(SharedProcess.xcrunOutput(["sleep", "30"], deadline: Date().addingTimeInterval(1), interruptedBy: nil)
            == .failure(SharedProcess.Unavailable("xcrun sleep 30 did not finish within the \(Int(SharedProcess.xcrunTimeout)) s of the xcrun calls of the driver build")))
    }
    #endif

    // MARK: The embedded helper in a shared process

    /// A program with two switches is run with a shared region: the active mutant changes between calls without a new
    /// process, and evaluations are counted in the region.
    @Test func theHelperReadsTheActiveMutantFromTheSharedRegion() throws {
        guard ExecutionOracleTests.available else { return }
        let dir = Scratch.unique("shared-process")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = """
        func classify(_ a: Int, _ b: Int) -> String { if a > b { return "more" } else { return "not more" } }
        """
        let result = process(original)
        let boundary = try #require(result.mutants.first { $0.operator == .boundary })
        // The driver's side: set cell 0 to the mutant, call, read the counters
        let main = """

        @_silgen_name("open") func testOpen(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32
        @_silgen_name("mmap") func testMmap(_ a: UnsafeMutableRawPointer?, _ l: Int, _ p: Int32, _ f: Int32, _ fd: Int32, _ o: Int64) -> UnsafeMutableRawPointer?
        let cells = testMmap(nil, 8 * 16, 3, 1, testOpen(CommandLine.arguments[1], 2), 0)!.assumingMemoryBound(to: Int.self)
        var output = classify(2, 2)
        cells[0] = \(boundary.id)
        output += "," + classify(2, 2)
        cells[0] = -1
        output += "," + classify(2, 2)
        print(output, cells[1], cells[\(Instrumenter.sharedHeaderCount) + \(boundary.id)])
        """
        let source = dir.appendingPathComponent("main.swift")
        try (result.instrumented + main).write(to: source, atomically: true, encoding: .utf8)
        let executable = dir.appendingPathComponent("program")
        let compile = try #require(runSwiftc(["-swift-version", "6", "-o", executable.path, source.path]))
        #expect(compile.status == 0, "\(compile.output)")
        let region = dir.appendingPathComponent("shared.bin")
        var cells = [Int](repeating: 0, count: 16)
        cells[0] = -1
        cells[2] = 12
        try cells.withUnsafeBytes { Data($0) }.write(to: region)
        let run = try #require(runProcess(executable.path, [region.path], environment: [Instrumenter.sharedEnvironmentVariable: region.path]))
        // off, on (`>` became `>=`), off again; evaluated once as active and three times in all
        #expect(run.output.trimmingCharacters(in: .whitespacesAndNewlines) == "not more,more,not more 1 3")
        // Without the region the same program behaves as before
        let plain = try #require(runProcess(executable.path, [region.path], environment: [:]))
        #expect(plain.output.contains("not more,not more,not more"))
    }

    /// The helper's lock holds: threads that evaluate switches at the same time lose no count in the shared region
    /// (on Apple platforms the lock is called through a function pointer that `dlsym` looked up).
    @Test func theHelpersLockKeepsTheCountsOfConcurrentEvaluations() throws {
        guard ExecutionOracleTests.available else { return }
        let dir = Scratch.unique("shared-process")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = process("""
        func classify(_ a: Int, _ b: Int) -> String { if a > b { return "more" } else { return "not more" } }
        """)
        let boundary = try #require(result.mutants.first { $0.operator == .boundary })
        let main = """

        @_silgen_name("open") func testOpen(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32
        @_silgen_name("mmap") func testMmap(_ a: UnsafeMutableRawPointer?, _ l: Int, _ p: Int32, _ f: Int32, _ fd: Int32, _ o: Int64) -> UnsafeMutableRawPointer?
        let cells = testMmap(nil, 8 * 16, 3, 1, testOpen(CommandLine.arguments[1], 2), 0)!.assumingMemoryBound(to: Int.self)
        cells[0] = \(boundary.id)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<100_000 { _ = classify(2, 2) }
        }
        print(cells[1], cells[\(Instrumenter.sharedHeaderCount) + \(boundary.id)])
        """
        let source = dir.appendingPathComponent("main.swift")
        try ("import Dispatch\n" + result.instrumented + main).write(to: source, atomically: true, encoding: .utf8)
        let executable = dir.appendingPathComponent("program")
        let compile = try #require(runSwiftc(["-O", "-swift-version", "6", "-o", executable.path, source.path]))
        #expect(compile.status == 0, "\(compile.output)")
        let region = dir.appendingPathComponent("shared.bin")
        var cells = [Int](repeating: 0, count: 16)
        cells[0] = -1
        cells[2] = 12
        try cells.withUnsafeBytes { Data($0) }.write(to: region)
        let run = try #require(runProcess(executable.path, [region.path], environment: [Instrumenter.sharedEnvironmentVariable: region.path]))
        // classify evaluates the one switch of its `>` once a call, and it is the active one
        #expect(run.output.trimmingCharacters(in: .whitespacesAndNewlines) == "800000 800000")
    }

    // MARK: Worker simulators

    @Test func workerSimulatorNamesCarryTheOwningProcess() {
        let name = SimulatorWorkers.name(processID: 4321, index: 2)
        #expect(name == "xcmutate-4321-w2")
        #expect(SimulatorWorkers.owner(ofName: name) == 4321)
        // Anything else is never taken for a worker simulator
        for other in ["iPhone 16", "xcmutate", "xcmutate-abc-w1", "xcmutate-12-x1", "xcmutate-12-w1-copy", "My-Worker-2"] {
            #expect(SimulatorWorkers.owner(ofName: other) == nil, "\(other)")
        }
    }

    @Test func onlyWorkerSimulatorsOfRunsThatAreGoneAreOrphans() throws {
        let json = Data("""
        {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
          {"udid": "A", "name": "iPhone 16", "state": "Booted", "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16"},
          {"udid": "B", "name": "xcmutate-100-w1", "state": "Booted", "deviceTypeIdentifier": "t"},
          {"udid": "C", "name": "xcmutate-200-w1", "state": "Shutdown", "deviceTypeIdentifier": "t"},
          {"udid": "D", "name": "Pool-Worker-3", "state": "Shutdown", "deviceTypeIdentifier": "t"}
        ]}}
        """.utf8)
        let orphans = SimulatorWorkers.orphans(simctlJSON: json) { $0 == 100 }
        #expect(orphans == [SimulatorWorkers.Device(udid: "C", name: "xcmutate-200-w1")])
        let template = try #require(SimulatorWorkers.template(udid: "a", simctlJSON: json))
        #expect(template.deviceType == "com.apple.CoreSimulator.SimDeviceType.iPhone-16")
        #expect(template.runtime == "com.apple.CoreSimulator.SimRuntime.iOS-27-2")
        #expect(SimulatorWorkers.template(udid: "Z", simctlJSON: json) == nil)
    }
}
