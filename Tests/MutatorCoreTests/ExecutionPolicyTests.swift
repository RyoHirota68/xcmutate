import Foundation
@testable import MutatorRunner
import Testing

/// The process sharing and test selection of a run, resolved once (#382).
@Suite struct ExecutionPolicyTests {
    private static func configuration(_ change: (inout RunConfiguration) -> Void = { _ in }) -> RunConfiguration {
        let xcode = XcodeOptions(container: [], scheme: "S", destination: "platform=macOS", testPlan: nil, extraBuildArguments: [],
                                 extraTestArguments: [], onlyTesting: [], skipTesting: [], buildSettings: [])
        var config = RunConfiguration(root: URL(fileURLWithPath: "/nonexistent/root"), files: [], changedLines: nil, onlyKeys: [], xcode: xcode,
                                      prepareCommand: nil, workDirectory: URL(fileURLWithPath: "/nonexistent/work"))
        change(&config)
        return config
    }

    static let map = URL(fileURLWithPath: "/nonexistent/impact.json")

    struct Case: CustomStringConvertible {
        var description: String
        var sharing: ExecutionPolicy.ProcessSharing?
        var selection: ExecutionPolicy.TestSelection = .none
        var launchDirectly = false
        var noDirectLaunch = false
        var trust = false
        var recheck: Bool?
        var onMacOS = true
        var expected: (sharing: ExecutionPolicy.ProcessSharing, origin: ExecutionPolicy.Origin, recheck: Bool)
    }

    static let cases: [Case] = [
        Case(description: "omitted", expected: (.auto, .byDefault, false)),
        Case(description: "omitted, not macOS", onMacOS: false, expected: (.off, .byDefault, false)),
        Case(description: "omitted, --launch-directly", launchDirectly: true, expected: (.off, .byDefault, false)),
        Case(description: "--shared-process", sharing: .on, expected: (.on, .requested, false)),
        Case(description: "--shared-process auto", sharing: .auto, expected: (.auto, .requested, false)),
        Case(description: "--shared-process off", sharing: .off, expected: (.off, .requested, false)),
        Case(description: "--shared-process off --launch-directly", sharing: .off, launchDirectly: true, expected: (.off, .requested, false)),
        Case(description: "--shared-process --no-direct-launch --trust-shared-survivors", sharing: .on, noDirectLaunch: true, trust: true,
             expected: (.on, .requested, false)),
        Case(description: "--select-tests auto", selection: .auto, expected: (.auto, .byDefault, false)),
        Case(description: "--select-tests reach", selection: .reach, expected: (.auto, .byDefault, true)),
        Case(description: "--select-tests reach --no-recheck-survivors", selection: .reach, recheck: false, expected: (.auto, .byDefault, false)),
        Case(description: "--select-tests reach --recheck-survivors", selection: .reach, recheck: true, expected: (.auto, .byDefault, true)),
        Case(description: "--select-tests impact", selection: .impact(map: map), expected: (.auto, .byDefault, true)),
        Case(description: "--select-tests impact --no-recheck-survivors", selection: .impact(map: map), recheck: false, expected: (.auto, .byDefault, false)),
    ]

    @Test(arguments: cases) func theCommandLineResolvesToOnePolicy(_ c: Case) {
        let policy = ExecutionPolicy.commandLine(processSharing: c.sharing, testSelection: c.selection, launchDirectly: c.launchDirectly,
                                                 noDirectLaunch: c.noDirectLaunch, trustSharedSurvivors: c.trust,
                                                 recheckSurvivors: c.recheck, onMacOS: c.onMacOS)
        #expect(policy.processSharing == c.expected.sharing)
        #expect(policy.processSharingOrigin == c.expected.origin)
        #expect(policy.recheckSurvivors == c.expected.recheck)
        #expect(policy.testSelection == c.selection)
        #expect(policy.narrowsByReach == c.selection.narrowsByReach)
        #expect(policy.launchDirectly == c.launchDirectly)
        #expect(policy.sharedDirectLaunch == !c.noDirectLaunch)
        #expect(policy.trustSharedSurvivors == c.trust)
        // Through the fields of the library and back, and the fields make no complaint
        var config = Self.configuration()
        config.apply(policy)
        #expect(ExecutionPolicy(config) == policy)
        #expect(ExecutionPolicy.problems(in: config).isEmpty, "\(ExecutionPolicy.problems(in: config))")
    }

    /// `impact` narrows by reach inside the suites it chooses, also when the map falls back to every suite: the
    /// fallback is decided in the run, and the policy keeps narrowing.
    @Test func impactNarrowsByReach() {
        let policy = ExecutionPolicy(Self.configuration { $0.selectTestsByReach = true; $0.impactMap = Self.map; $0.recheckSurvivors = true })
        #expect(policy.testSelection == .impact(map: Self.map))
        #expect(policy.narrowsByReach)
        #expect(policy.recheckSurvivors)
        #expect(!ExecutionPolicy.TestSelection.auto.narrowsByReach && !ExecutionPolicy.TestSelection.none.narrowsByReach)
        // A caller of the library that set the map without reach keeps the suites without narrowing, as before
        let unnarrowed = ExecutionPolicy(Self.configuration { $0.impactMap = Self.map; $0.recheckSurvivors = false })
        #expect(unnarrowed.testSelection == .impact(map: Self.map))
        #expect(!unnarrowed.narrowsByReach)
        var config = Self.configuration()
        config.apply(unnarrowed)
        #expect(config.impactMap == Self.map && !config.selectTestsByReach)
        // And one that combined the selection by name with narrowing
        let both = ExecutionPolicy(Self.configuration { $0.selectTestsAutomatically = true; $0.selectTestsByReach = true; $0.recheckSurvivors = true })
        #expect(both.testSelection == .auto && both.narrowsByReach && both.recheckSurvivors)
        config = Self.configuration()
        config.apply(both)
        #expect(ExecutionPolicy(config) == both)
    }

    /// The text that `--resume` and `--reuse` compare is the one written before the policy.
    @Test func theIdentityOfARunIsUnchanged() {
        func line(_ prefix: String, _ change: (inout RunConfiguration) -> Void) -> [String] {
            RunSession(config: Self.configuration(change)).fingerprintParts([]).filter { $0.hasPrefix(prefix) }
        }
        #expect(line("selectTests=") { _ in } == ["selectTests=false|reach=false|impact="])
        #expect(line("selectTests=") { $0.selectTestsAutomatically = true } == ["selectTests=true|reach=false|impact="])
        #expect(line("selectTests=") { $0.selectTestsByReach = true } == ["selectTests=false|reach=true|impact="])
        #expect(line("selectTests=") { $0.selectTestsByReach = true; $0.impactMap = Self.map } == ["selectTests=false|reach=true|impact=/nonexistent/impact.json"])
        #expect(line("selectTests=") { $0.impactMap = Self.map } == ["selectTests=false|reach=false|impact=/nonexistent/impact.json"])
        #expect(line("selectTests=") { $0.selectTestsAutomatically = true; $0.selectTestsByReach = true } == ["selectTests=true|reach=true|impact="])
        #expect(line("recheckSurvivors=") { $0.selectTestsByReach = true; $0.recheckSurvivors = true } == ["recheckSurvivors=true"])
        #expect(line("recheckSurvivors=") { _ in }.isEmpty)
        let base = "|narrowGate=true|stopAtFirstFailure=true|killerSuitesFirst=true"
        #expect(line("sharedProcess=") { _ in } == ["sharedProcess=false|trust=false|directLaunch=true\(base)|launchDirectly=false"])
        #expect(line("sharedProcess=") { $0.sharedProcess = true; $0.trustSharedSurvivors = true; $0.directLaunch = false }
            == ["sharedProcess=true|trust=true|directLaunch=false\(base)|launchDirectly=false"])
        #expect(line("sharedProcess=") { $0.sharedProcessAuto = true; $0.sharedProcessByDefault = true } == ["sharedProcess=auto|trust=false|directLaunch=true\(base)|launchDirectly=false"])
        #expect(line("sharedProcess=") { $0.launchDirectly = true } == ["sharedProcess=false|trust=false|directLaunch=true\(base)|launchDirectly=true"])
        // --reuse: the hash of the same parts as before
        for change: (inout RunConfiguration) -> Void in [{ _ in }, { $0.selectTestsAutomatically = true }, { $0.selectTestsByReach = true },
                                                         { $0.selectTestsAutomatically = true; $0.selectTestsByReach = true }] {
            let config = Self.configuration(change)
            let before = [
                "tool=\(ToolInfo.version)", "xcode=1", "container=\(config.xcode.container)", "scheme=S", "destination=platform=macOS", "testPlan=",
                "build=[]", "test=[]", "only=[]", "skip=[]", "settings=[]", "cwd=", "prepare=",
                "selectTests=\(config.selectTestsAutomatically)|\(config.selectTestsByReach)",
            ]
            #expect(Reuse.environment(config: config, policy: ExecutionPolicy(config), xcodeVersion: "1") == ReuseState.sha256(Data(before.joined(separator: "\u{0}").utf8)))
        }
    }

    @Test func contradictoryFieldsAreNamed() {
        let contradictions: [(String, (inout RunConfiguration) -> Void)] = [
            ("sharedProcess and sharedProcessAuto", { $0.sharedProcess = true; $0.sharedProcessAuto = true }),
            ("sharedProcessByDefault", { $0.sharedProcess = true; $0.sharedProcessByDefault = true }),
            ("selectTestsAutomatically and impactMap", { $0.selectTestsAutomatically = true; $0.selectTestsByReach = true; $0.impactMap = Self.map }),
            ("writeImpactMap needs selectTestsByReach", { $0.writeImpactMap = Self.map }),
            ("recheckSurvivors needs selectTestsByReach", { $0.recheckSurvivors = true }),
            ("killerSuitesFirst = false", { $0.killerSuitesFirst = false }),
            ("trustSharedSurvivors needs shared processes", { $0.trustSharedSurvivors = true }),
            ("directLaunch = false", { $0.directLaunch = false }),
            ("directLaunch = false keeps", { $0.directLaunch = false; $0.launchDirectly = true; $0.sharedProcessAuto = true }),
            ("writeImpactMap needs", { $0.selectTestsByReach = true; $0.selectTestsAutomatically = true; $0.writeImpactMap = Self.map }),
            ("writeImpactMap needs", { $0.selectTestsByReach = true; $0.impactMap = Self.map; $0.writeImpactMap = Self.map }),
            ("stopAtFirstFailure = false", { $0.stopAtFirstFailure = false }),
            ("stopAtFirstFailure = false", { $0.stopAtFirstFailure = false; $0.launchDirectly = true }),
            ("stopAtFirstFailure = false keeps launchDirectly", { $0.stopAtFirstFailure = false; $0.launchDirectly = true; $0.sharedProcessAuto = true }),
            ("impactMap chooses the suites itself", { $0.selectTestsByReach = true; $0.impactMap = Self.map; $0.xcode.onlyTesting = ["T/A"] }),
            ("narrowGate = false", { $0.sharedProcess = true; $0.narrowGate = false }),
        ]
        // Each operand of a rule decides on its own (found by self-mutation)
        let alsoNamed: [(String, (inout RunConfiguration) -> Void)] = [
            // launchDirectly is tried with sharing off, and with auto (also when on is set with it)
            ("directLaunch = false keeps", { $0.directLaunch = false; $0.launchDirectly = true }),
            ("directLaunch = false keeps", { $0.directLaunch = false; $0.launchDirectly = true; $0.sharedProcess = true; $0.sharedProcessAuto = true }),
            // narrowing without shared processes
            ("narrowGate = false", { $0.narrowGate = false; $0.selectTestsByReach = true }),
        ]
        for (text, change) in alsoNamed {
            let problems = ExecutionPolicy.problems(in: Self.configuration(change))
            #expect(problems.contains { $0.contains(text) }, "\(text): \(problems)")
        }
        for (text, change) in contradictions {
            let problems = ExecutionPolicy.problems(in: Self.configuration(change))
            #expect(problems.count == 1 && problems[0].contains(text), "\(text): \(problems)")
        }
        // Valid calls of the library stay valid: the defaults, auto sharing by default off macOS, `--launch-directly`
        // with shared processes (the run says it was not used), impact with reach, every tuning option with what it needs
        let valid: [(inout RunConfiguration) -> Void] = [
            { _ in },
            { $0.sharedProcessByDefault = true },
            { $0.sharedProcessAuto = true; $0.sharedProcessByDefault = true },
            { $0.sharedProcess = true; $0.launchDirectly = true },
            { $0.launchDirectly = true },
            { $0.sharedProcess = true; $0.launchDirectly = true; $0.directLaunch = false },
            { $0.impactMap = Self.map },
            { $0.selectTestsAutomatically = true; $0.selectTestsByReach = true; $0.recheckSurvivors = true },
            { $0.selectTestsByReach = true; $0.impactMap = Self.map; $0.recheckSurvivors = true },
            { $0.selectTestsByReach = true; $0.writeImpactMap = Self.map; $0.killerSuitesFirst = false },
            { $0.sharedProcessAuto = true; $0.selectTestsByReach = true; $0.narrowGate = false; $0.stopAtFirstFailure = false
              $0.directLaunch = false; $0.trustSharedSurvivors = true },
        ]
        for change in valid { #expect(ExecutionPolicy.problems(in: Self.configuration(change)).isEmpty) }
    }

    /// A contradictory configuration stops `run()` before the work directory, a work copy, a child process or a
    /// simulator is made.
    @Test func aContradictionStopsTheRunBeforeAnythingIsCreated() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("xcmutate-policy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        var config = Self.configuration { $0.sharedProcess = true; $0.sharedProcessAuto = true }
        config.workDirectory = work
        config.workers = 3
        do {
            _ = try RunSession(config: config).run()
            Issue.record("the run started")
        } catch let RunError.stage(stage, message, _) {
            #expect(stage == "configuration")
            #expect(message.contains("sharedProcess and sharedProcessAuto"))
        }
        #expect(!FileManager.default.fileExists(atPath: work.path))
    }
}
