import Foundation

/// How a run starts its test processes and which tests it runs, resolved once from a `RunConfiguration` (#382).
///
/// The configuration keeps its separate fields, so that existing callers of the library keep working; this is what
/// they mean together. `RunSession.run()` checks them with `problems(in:)` before it creates anything, and reads the
/// modes from here, so that planning, the identity of the run and the messages agree.
public struct ExecutionPolicy: Equatable, Sendable {
    /// Whether several mutants may share one test process.
    public enum ProcessSharing: String, Equatable, Sendable {
        /// One process per mutant.
        case off
        /// Shared processes where they can run.
        case on
        /// Decided after the baseline (`SharedProcessChoice`).
        case auto
    }

    /// Whether the caller chose the process sharing or left it to the default.
    public enum Origin: Equatable, Sendable {
        case requested
        /// None of `--shared-process`, `--shared-process auto` and `--shared-process off` was given: the messages
        /// say that the mode is the default and how to leave shared processes out.
        case byDefault
    }

    /// Which tests run.
    public enum TestSelection: Equatable, Sendable {
        /// The selection of the scheme or test plan, with `--only-testing` and `--skip-testing`.
        case none
        /// `--select-tests auto`: the tests that correspond to the target files by name.
        case auto
        /// `--select-tests reach`: each mutant runs the suites of the tests that reached it in the baseline.
        case reach
        /// `--select-tests impact`: the suites that the map chooses, narrowed by reach within them like `reach`.
        case impact(map: URL)

        /// The mode narrows mutants to the suites of the tests that reached them (on the command line).
        public var narrowsByReach: Bool {
            switch self {
            case .reach, .impact: true
            case .none, .auto: false
            }
        }
    }

    public var processSharing: ProcessSharing
    public var processSharingOrigin: Origin
    public var testSelection: TestSelection
    /// Mutants are narrowed to the suites of the tests that reached them in the baseline (`selectTestsByReach`).
    /// The command line derives it from the mode; a caller of the library sets it apart from the mode, and could
    /// combine it with `auto`, or leave it out with `impactMap`, before the policy, which still works.
    public var narrowsByReach: Bool
    /// `--launch-directly`, as requested: without shared processes, the tool starts each mutant's test process itself.
    /// The run says when it could not (shared processes were used, or the project does not allow it) and uses
    /// `xcodebuild`. Its prerequisites and fallback differ from those of `sharedDirectLaunch`.
    public var launchDirectly: Bool
    /// The tool may start test hosts itself: for shared processes, and for `launchDirectly` (`--no-direct-launch`:
    /// false, only with shared processes).
    public var sharedDirectLaunch: Bool
    /// With shared processes: a pass in one is a verdict (`--trust-shared-survivors`).
    public var trustSharedSurvivors: Bool
    /// With narrowing: a mutant that survives its narrowed tests runs once more against the whole selection.
    public var recheckSurvivors: Bool

    /// `narrowsByReach` nil: as the mode says. `recheckSurvivors` applies only when mutants are narrowed.
    public init(processSharing: ProcessSharing, origin: Origin, testSelection: TestSelection, narrowsByReach: Bool? = nil,
                launchDirectly: Bool, sharedDirectLaunch: Bool, trustSharedSurvivors: Bool, recheckSurvivors: Bool) {
        self.processSharing = processSharing
        processSharingOrigin = origin
        self.testSelection = testSelection
        let narrows = narrowsByReach ?? testSelection.narrowsByReach
        self.narrowsByReach = narrows
        self.launchDirectly = launchDirectly
        self.sharedDirectLaunch = sharedDirectLaunch
        self.trustSharedSurvivors = trustSharedSurvivors
        self.recheckSurvivors = narrows && recheckSurvivors
    }

    /// The policy of a configuration. For one with `problems(in:)`, the first of the contradictory fields in the
    /// order that `RunSession` read them before wins; such a configuration does not start a run.
    public init(_ config: RunConfiguration) {
        let selection: TestSelection
        if config.selectTestsAutomatically {
            selection = .auto
        } else if let map = config.impactMap {
            selection = .impact(map: map)
        } else if config.selectTestsByReach {
            selection = .reach
        } else {
            selection = .none
        }
        self.init(processSharing: config.sharedProcessAuto ? .auto : config.sharedProcess ? .on : .off,
                  origin: config.sharedProcessByDefault ? .byDefault : .requested, testSelection: selection,
                  narrowsByReach: config.selectTestsByReach,
                  launchDirectly: config.launchDirectly, sharedDirectLaunch: config.directLaunch,
                  trustSharedSurvivors: config.trustSharedSurvivors, recheckSurvivors: config.recheckSurvivors)
    }

    /// The policy of the command-line options, after the config file and the profile have filled them in.
    /// - Parameters:
    ///   - processSharing: `--shared-process`, `--shared-process auto` or `--shared-process off`; nil when none was
    ///     given. Then it is `auto`, except where shared processes cannot run at all: with `--launch-directly` (one
    ///     process per mutant, started by the tool) and off macOS (they need Xcode's `xctest` agent).
    ///   - recheckSurvivors: `--recheck-survivors` / `--no-recheck-survivors`; nil: on with a selection that narrows.
    public static func commandLine(processSharing: ProcessSharing?, testSelection: TestSelection, launchDirectly: Bool,
                                   noDirectLaunch: Bool, trustSharedSurvivors: Bool, recheckSurvivors: Bool?,
                                   onMacOS: Bool) -> ExecutionPolicy {
        let sharing = processSharing ?? (launchDirectly || !onMacOS ? .off : .auto)
        return ExecutionPolicy(processSharing: sharing, origin: processSharing == nil ? .byDefault : .requested,
                               testSelection: testSelection, launchDirectly: launchDirectly, sharedDirectLaunch: !noDirectLaunch,
                               trustSharedSurvivors: trustSharedSurvivors, recheckSurvivors: recheckSurvivors ?? true)
    }

    /// Shared processes may be used (`on`, or `auto`, which decides after the baseline).
    public var mayShareProcesses: Bool { processSharing != .off }

    /// Fields of the configuration that contradict each other, as messages that name them and say what to change.
    /// Empty for every configuration that the command line makes.
    public static func problems(in config: RunConfiguration) -> [String] {
        var problems: [String] = []
        let sharing = config.sharedProcess || config.sharedProcessAuto
        if config.sharedProcess, config.sharedProcessAuto {
            problems.append("sharedProcess and sharedProcessAuto are both true: set sharedProcess for shared processes, or sharedProcessAuto to decide after the baseline.")
        }
        if config.sharedProcessByDefault, config.sharedProcess, !config.sharedProcessAuto {
            problems.append("sharedProcessByDefault says the mode is the default, which is auto, but sharedProcess (on) is set: set sharedProcessByDefault to false.")
        }
        if config.impactMap != nil, !config.xcode.onlyTesting.isEmpty {
            problems.append("impactMap chooses the suites itself and replaces xcode.onlyTesting: leave onlyTesting empty (skipTesting still leaves tests out).")
        }
        if config.selectTestsAutomatically, config.impactMap != nil {
            problems.append("selectTestsAutomatically and impactMap both choose the suites: set one of them.")
        }
        if config.writeImpactMap != nil, !config.selectTestsByReach || config.selectTestsAutomatically || config.impactMap != nil {
            problems.append("writeImpactMap needs selectTestsByReach without selectTestsAutomatically and impactMap: the map is written from the per-test record of a baseline of the whole selection.")
        }
        if config.recheckSurvivors, !config.selectTestsByReach {
            problems.append("recheckSurvivors needs selectTestsByReach: only a mutant run against narrowed tests is checked again.")
        }
        if !config.killerSuitesFirst, !config.selectTestsByReach {
            problems.append("killerSuitesFirst = false needs selectTestsByReach: the suites run first come from the per-test record.")
        }
        if config.trustSharedSurvivors, !sharing {
            problems.append("trustSharedSurvivors needs shared processes (sharedProcess or sharedProcessAuto).")
        }
        if !config.directLaunch, !sharing {
            problems.append("directLaunch = false needs shared processes (sharedProcess or sharedProcessAuto).")
        }
        // `launchDirectly` is tried when shared processes are not certain to run (off, or auto that decides against them)
        if !config.directLaunch, config.launchDirectly, !config.sharedProcess || config.sharedProcessAuto {
            problems.append("directLaunch = false keeps the tool from starting the test hosts that launchDirectly asks for: set one of them.")
        }
        // `launchDirectly` too: a mutant reaches the tool's driver only to stop at its first failing test, so without
        // that, launchDirectly would start no test host
        if !config.stopAtFirstFailure, !sharing {
            problems.append("stopAtFirstFailure = false needs shared processes (sharedProcess or sharedProcessAuto).")
        } else if !config.stopAtFirstFailure, config.launchDirectly, config.sharedProcessAuto {
            problems.append("stopAtFirstFailure = false keeps launchDirectly from starting test hosts when auto decides against shared processes: set one of them.")
        }
        if !config.narrowGate, !sharing || !config.selectTestsByReach {
            problems.append("narrowGate = false needs shared processes (sharedProcess or sharedProcessAuto) and selectTestsByReach.")
        }
        return problems
    }

    /// `problems(in:)` as the error of a run that does not start.
    static func validate(_ config: RunConfiguration) throws {
        let problems = problems(in: config)
        if !problems.isEmpty {
            throw RunError.stage("configuration", problems.joined(separator: "\n  "), log: nil)
        }
    }

    /// The parts of the run's identity that come from the policy, in the text that `--resume` and `--reuse` compare
    /// (unchanged from before the policy, so that earlier work directories and stores still match).
    var selectionFingerprint: String {
        "selectTests=\(testSelection == .auto)|reach=\(narrowsByReach)|impact=\(impactMapPath)"
    }

    var reuseSelectionPart: String {
        "selectTests=\(testSelection == .auto)|\(narrowsByReach)"
    }

    var processSharingFingerprint: String {
        processSharing == .auto ? "auto" : String(processSharing == .on)
    }

    private var impactMapPath: String {
        if case let .impact(map) = testSelection { return map.path }
        return ""
    }
}

extension RunConfiguration {
    /// Sets the fields that `ExecutionPolicy` reads from the policy (the command line resolves its options to one).
    public mutating func apply(_ policy: ExecutionPolicy) {
        sharedProcess = policy.processSharing == .on
        sharedProcessAuto = policy.processSharing == .auto
        sharedProcessByDefault = policy.processSharingOrigin == .byDefault
        selectTestsAutomatically = policy.testSelection == .auto
        selectTestsByReach = policy.narrowsByReach
        if case let .impact(map) = policy.testSelection { impactMap = map } else { impactMap = nil }
        launchDirectly = policy.launchDirectly
        directLaunch = policy.sharedDirectLaunch
        trustSharedSurvivors = policy.trustSharedSurvivors
        recheckSurvivors = policy.recheckSurvivors
    }
}
