import ArgumentParser
import Foundation
import MutatorCore
import MutatorRunner

/// `plan`: what `run` would do with the same options, found without building, testing or changing anything.
struct Plan: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show what a run would mutate and how it would run, without building, testing or changing anything.",
        discussion: """
        Takes the options of run (and the config file's `run` options and --profile, as run does) and prints a plan: the \
        project and the runner, where each setting comes from, the base of the diff, the changed files that would be \
        mutated, the number of mutants before the build, and what is still missing. A ready plan ends with the \
        command of the run, as a list of arguments in the JSON (--format json).

        Nothing is built or run: no xcodebuild, no swift build, no --prepare, no work directory, no simulator. Counts \
        are taken before the build, so mutants that do not compile and the tests' reach are not known yet.

        With the mutants known, the plan estimates the time of the run: from the JSON report of an earlier run of \
        the same project with the same runner, destination and modes, given with --timing-report, or else from the \
        agent guide's rough ranges where they apply, and otherwise says that it does not know and how to measure. \
        With --time-limit, it says what the limit does to the run and, where the estimate allows, offers a separate \
        command with --max-mutants. The estimate never changes the run's command.

        Exit status: 0 ready, 3 needs input (a question to answer or an option to fix), 4 no mutants to examine, \
        64 a mistake in the options.

        Examples:
          \(ToolInfo.name) plan --since origin/main
          \(ToolInfo.name) plan --profile pr --format json
          \(ToolInfo.name) plan --since origin/main --package Shop --runner swiftpm
          \(ToolInfo.name) plan --profile pr --time-limit 10m --timing-report last-run.json
        """)

    @OptionGroup(title: "What to mutate") var target: TargetOptions
    @OptionGroup(title: "How to build and test") var projectOptions: ProjectOptions
    @OptionGroup(title: "Making it faster") var speed: SpeedOptions
    @OptionGroup(title: "How verdicts are checked") var verdicts: VerdictOptions
    @OptionGroup(title: "Reports and CI gates") var reports: ReportOptions
    @OptionGroup(title: "Limits and resuming") var limits: LimitOptions
    @OptionGroup(title: "Work directory and other") var other: OtherOptions

    @Option(help: "Output format of the plan: text, or json (versioned; see docs/usage.md).")
    var format: OutputFormat = .text

    @Flag(help: "Same as --format json.")
    var json = false

    /// What this invocation was given (`XCMutate.parse`): the command that a ready plan offers is made of the typed
    /// arguments, so that `run` reads the config file again as `plan` did.
    @InvocationContext var invocation: Invocation

    @Option(help: ArgumentHelp("The JSON report of an earlier run of this project (--report json:<file>) to estimate the time from. It is used only when it records the same runner, destination, test selection and process modes as the planned run, and is otherwise refused with the reason.", valueName: "file"))
    var timingReport: String?

    /// Exit statuses of `plan`.
    enum Exit {
        static let needsInput: Int32 = 3
        static let noCandidates: Int32 = 4
    }

    /// The options of `plan` that `run` does not take: left out of the command it offers.
    static func withoutPlanOptions(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                result += arguments[index...]
                break
            }
            if argument == "--json" || argument.hasPrefix("--format=") || argument.hasPrefix("--timing-report=") {
                index += 1
                continue
            }
            if argument == "--format" || argument == "--timing-report" {
                index += 2
                continue
            }
            result.append(argument)
            index += 1
        }
        return result
    }

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let document = try Planner(plan: self, typed: Self.withoutPlanOptions(invocation.typed), cwd: cwd).make()
        if json || format == .json {
            try printJSON(document)
        } else {
            print(document.text, terminator: "")
        }
        switch document.status {
        case PlanDocument.Status.ready: return
        case PlanDocument.Status.noCandidates: throw ExitCode(Exit.noCandidates)
        default: throw ExitCode(Exit.needsInput)
        }
    }
}

/// The plan, as `plan --format json` prints it. `planVersion` changes when a field changes its meaning or is removed;
/// new fields may be added without a new version.
struct PlanDocument: Encodable {
    enum Status {
        static let ready = "ready"
        static let needsInput = "needsInput"
        static let noCandidates = "noCandidates"
    }

    var planVersion = 1
    var tool = Tool()
    /// `ready`, `needsInput` or `noCandidates`.
    var status: String
    /// One sentence that says why the plan has its status.
    var summary: String
    /// The directory the command ran in: the paths of `run.arguments` are relative to it.
    var workingDirectory: String
    var root: String
    var project: Project
    var base: Base?
    var files: Files?
    var mutants: Mutants?
    /// Every setting of the run that is known, with where it comes from.
    var settings: [Setting]
    var recommendations: [Recommendation]
    /// What can be decided only by a build or the run without mutants.
    var deferred: [Deferred]
    /// What has to be answered (or fixed) before the plan is ready.
    var questions: [Question]
    var warnings: [String]
    /// The estimated time of the run, when the mutants are known (docs/usage.md).
    var estimate: RunTimeEstimate.Estimate?
    /// Only in a ready plan.
    var run: RunCommand?

    struct Tool: Encodable {
        var name = ToolInfo.name
        var version = ToolInfo.version
    }

    struct Project: Encodable {
        /// `package`, `project`, `workspace`, or nil when it is not known.
        var kind: String?
        var path: String?
        /// `xcodebuild` or `swiftpm`.
        var runner: String
        var runnerSource: String
    }

    struct Base: Encodable {
        var ref: String
        var source: String
        /// The commit that the changes are compared with: the merge base of the ref and HEAD.
        var mergeBase: String?
    }

    struct Files: Encodable {
        /// The production files that the run would mutate (with `--since`: those that changed).
        var mutated: [String]
        /// Files that are not mutated although they are among those the run looks at (changed ones, with `--since`),
        /// with the reason (`test-code`, `generated`, `config-exclude`, …); test files only by count.
        var excluded: [Excluded]
        var excludedCounts: [String: Int]
        /// Files that cannot be mutated (a syntax error), with the reason.
        var skipped: [String: String]
        /// `--package` with a subdirectory: the directory whose files are chosen.
        var packageDirectory: String?

        struct Excluded: Encodable {
            var file: String
            var reason: String
            var detail: String?
        }
    }

    struct Mutants: Encodable {
        /// The mutants of the files (on the changed lines, with `--since`), before the build.
        var candidates: Int
        /// Those that the run would examine: after `--max-mutants` and `--shard`.
        var selected: Int
        /// Places that are deliberately not mutated (not gaps).
        var ignored: Int
        /// Selected mutants that the accepted file holds: they run, and are reported as accepted when undetected.
        var accepted: Int
        /// The stable keys of the selected mutants (as `list --keys` and the reports give them).
        var selectedKeys: [String]
        var maxMutants: Int?
        var shard: String?
        /// What the counts do not take into account yet.
        var countedBefore = ["mutants that do not compile", "the tests' reach (--select-tests reach)", "results kept by --reuse or --resume"]
    }

    struct Setting: Encodable {
        var option: String
        var value: String
        /// `command line`, `profile <name>`, `config`, `discovered`, `default` or `the default of the GitHub Action`.
        var source: String
    }

    struct Recommendation: Encodable {
        var option: String
        var reason: String
    }

    struct Deferred: Encodable {
        var setting: String
        var reason: String
    }

    struct Question: Encodable {
        /// `container`, `scheme`, `destination`, `base`, `files`, `options` or `unsupported`.
        var kind: String
        var question: String
        /// Values to choose from, when they are known.
        var choices: [String]?
    }

    struct RunCommand: Encodable {
        /// The arguments of the run, the executable's name first: pass them as they are (no shell is involved), from
        /// `workingDirectory`.
        var arguments: [String]
        /// The same, as one line for a POSIX shell.
        var commandLine: String
    }

    /// The plan for people.
    var text: String {
        var lines = ["\(ToolInfo.name) plan: \(status) — \(summary)"]
        lines.append("Project: \(project.kind.map { "\($0) \(project.path ?? "")" } ?? "not known"), runner \(project.runner) (\(project.runnerSource))")
        if let base { lines.append("Base: \(base.ref) (\(base.source))\(base.mergeBase.map { ", merge base \($0.prefix(12))" } ?? "")") }
        if let files {
            lines.append("Files to mutate: \(files.mutated.count)\(files.packageDirectory.map { " (below \($0))" } ?? "")")
            lines += files.mutated.map { "  \($0)" }
            if !files.excludedCounts.isEmpty {
                lines.append("Not mutated: " + files.excludedCounts.keys.sorted().map { "\(files.excludedCounts[$0] ?? 0) \($0)" }.joined(separator: ", "))
                lines += files.excluded.map { "  \($0.file) (\($0.reason)\($0.detail.map { ": \($0)" } ?? ""))" }
            }
            lines += files.skipped.keys.sorted().map { "  \($0) cannot be mutated (\(files.skipped[$0] ?? ""))" }
        }
        if let mutants {
            lines.append("Mutants: candidates \(mutants.candidates), selected \(mutants.selected), ignored \(mutants.ignored), accepted \(mutants.accepted) (before the build: not counting \(mutants.countedBefore.joined(separator: ", ")))")
        }
        if !settings.isEmpty {
            lines.append("Settings:")
            lines += settings.map { "  \($0.option) \($0.value) (\($0.source))" }
        }
        if !recommendations.isEmpty {
            lines.append("Recommended:")
            lines += recommendations.map { "  \($0.option): \($0.reason)" }
        }
        if !deferred.isEmpty {
            lines.append("Decided by the run:")
            lines += deferred.map { "  \($0.setting): \($0.reason)" }
        }
        if let estimate { lines += RunTimeEstimate.lines(estimate) }
        for warning in warnings { lines.append("Warning: \(warning)") }
        if !questions.isEmpty {
            lines.append("Needed before the run:")
            for question in questions {
                lines.append("  [\(question.kind)] \(question.question)")
                if let choices = question.choices, !choices.isEmpty { lines.append("    choices: \(choices.joined(separator: ", "))") }
            }
        }
        if let run {
            lines.append("Run:")
            lines.append("  \(run.commandLine)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Makes the plan: the same steps as `run` up to the list of mutants, each of them only read.
struct Planner {
    var plan: Plan
    /// The arguments typed after `plan`, without the options of `plan` itself.
    var typed: [String]
    var cwd: URL
    /// The simulators, as `xcrun simctl list devices -j` lists them: read only for a destination by id.
    var simctlJSON: () -> Data? = SimulatorCheck.deviceListJSON

    /// Whether the command line (not the config file) gives `option`.
    func typedOption(_ option: String) -> Bool {
        for argument in typed {
            if argument == "--" { break }
            if argument == option || argument.hasPrefix(option + "=") { return true }
        }
        return false
    }

    /// The values that the command line gives for `option`, in order.
    func typedValues(_ option: String) -> [String] {
        var values: [String] = []
        var index = 0
        while index < typed.count {
            let argument = typed[index]
            if argument == "--" { break }
            if argument == option, index + 1 < typed.count {
                values.append(typed[index + 1])
                index += 2
                continue
            }
            if argument.hasPrefix(option + "=") { values.append(String(argument.dropFirst(option.count + 1))) }
            index += 1
        }
        return values
    }

    func make() throws -> PlanDocument {
        let target = plan.target
        let projectOptions = plan.projectOptions
        var questions: [PlanDocument.Question] = []
        var warnings: [String] = plan.invocation.expansion.warnings
        var settings: [PlanDocument.Setting] = []
        var recommendations: [PlanDocument.Recommendation] = []
        var deferred: [PlanDocument.Deferred] = []
        /// Options that the plan adds to the command, with the reason.
        var added: [(arguments: [String], reason: String)] = []

        let rootURL = RunSelection.root(given: target.root, cwd: cwd)
        guard FileManager.default.fileExists(atPath: rootURL.path) else { throw ValidationError("--root \(rootURL.path) does not exist") }
        let rootPaths = RunSelection.RootPaths(root: rootURL, cwd: cwd)
        let configURL = try configFile(given: plan.other.config, root: rootURL, cwd: cwd)
        let mutatorConfig = try loadConfig(configURL)
        warnings += mutatorConfig.loadWarnings

        // The settings that the command line and the config file give, with their sources
        for key in RunProfile.keys {
            let options = key.kind == .sharedProcess ? ["--shared-process", "--shared-process-auto", "--shared-process-off"] : [key.option]
            if options.contains(where: typedOption) {
                var values = typedValues(key.option)
                if key.kind == .sharedProcess {
                    // The forms with a value (`--shared-process off`, `--shared-process=auto`) as the parser sees them
                    let flags = XCMutate.rewrittenArguments(typed).prefix { $0 != "--" }
                    values = [flags.contains("--shared-process-off") ? "off" : flags.contains("--shared-process-auto") ? "auto" : "on"]
                } else if key.kind == .flag {
                    values = ["true"]
                }
                settings.append(.init(option: key.option, value: values.joined(separator: ", "), source: "command line"))
            } else if let source = plan.invocation.expansion.sources[key.name] ?? plan.invocation.expansion.defaults[key.name] {
                settings.append(.init(option: key.option, value: plan.invocation.expansion.values[key.name] ?? "", source: source))
            }
        }
        let given = Set(settings.map(\.option))

        // Things that plan does not cover yet: stated, never guessed
        for (option, set) in [("--only", !target.only.isEmpty), ("--retry-unresolved", target.retryUnresolved != nil)] where set {
            questions.append(.init(kind: "unsupported", question: "\(option) chooses the mutants by their keys; plan does not cover it yet. Leave it out to plan the run of the files or of the changed lines."))
        }
        if plan.limits.resume {
            questions.append(.init(kind: "unsupported", question: "--resume continues an earlier run from its work directory, which plan does not look into; plan does not cover it yet. Leave it out to plan a new run."))
        }

        // 1. The runner and the container. A workspace or a project runs with xcodebuild; on Linux, which has no
        // xcodebuild, a package runs with SwiftPM unless a runner is given. Without a container, the one at the top of
        // the current directory (SwiftPM tests a package only)
        var kind: String?
        var path: String?
        if let package = projectOptions.package { (kind, path) = ("package", package) }
        if let project = projectOptions.project { (kind, path) = ("project", project) }
        if let workspace = projectOptions.workspace { (kind, path) = ("workspace", workspace) }
        var runner = projectOptions.runner
        var runnerSource = given.contains("--runner") ? settings.first { $0.option == "--runner" }?.source ?? "command line" : "default"
        #if !os(macOS)
        if !given.contains("--runner") {
            if kind == nil || kind == "package" {
                runner = .swiftpm
                runnerSource = "discovered: there is no xcodebuild on Linux"
                added.append((["--runner", "swiftpm"], runnerSource))
                settings.append(.init(option: "--runner", value: "swiftpm", source: runnerSource))
            } else {
                questions.append(.init(kind: "unsupported", question: "The \(kind ?? "") \(path ?? "") runs with xcodebuild, which Linux does not have. Plan and run it on a Mac, or give the Swift package to test with --package and --runner swiftpm.", choices: nil))
            }
        }
        #endif
        if kind == nil {
            let top = ProjectSetup.topLevel(of: cwd)
            if let chosen = top.chosen(runner: runner) {
                (kind, path) = chosen
                let reason = "discovered: " + (chosen.kind == "package" ? "Package.swift" : chosen.path) + " is the only candidate at the top of the current directory"
                added.append((["--\(chosen.kind)", chosen.path], reason))
                settings.append(.init(option: "--\(chosen.kind)", value: chosen.path, source: reason))
            } else if runner == .swiftpm {
                questions.append(.init(kind: "container", question: "The runner swiftpm tests a Swift package, and there is no Package.swift at the top of \(cwd.path). Which package? Give --package <directory>.", choices: nil))
            } else {
                questions.append(.init(kind: "container", question: top.all.isEmpty
                    ? "There is no workspace, project or Package.swift at the top of \(cwd.path). What does the run build? Give --workspace, --project or --package."
                    : "What does the run build? Give one of --workspace, --project or --package.", choices: top.all.isEmpty ? nil : top.all))
            }
        }
        if kind == "package", runner == .xcodebuild, !given.contains("--runner") {
            recommendations.append(.init(option: "--runner swiftpm", reason: "a Swift package whose tests do not need iOS or an app can also run with `swift test`, without --scheme and --destination (the agent guide, step 1). Keep xcodebuild when the tests need a simulator."))
        }

        // The container's path as the run resolves it: a package that exists, a workspace or project inside the root
        // (it may be made by --prepare)
        if let kind, let path {
            do {
                // Without --prepare, nothing would create a missing workspace or project, or one that git ignores: the
                // run's copy holds only the files that git knows
                _ = try rootPaths.relative(path, mustExist: kind == "package" || projectOptions.prepare == nil)
                let absolute = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : cwd.appendingPathComponent(path)).standardizedFileURL.path
                if projectOptions.prepare == nil {
                    // A workspace's members too (CocoaPods' Pods/Pods.xcodeproj)
                    let members = kind == "workspace" ? ProjectSetup.workspaceReferences(URL(fileURLWithPath: absolute)) ?? [] : []
                    if let missing = ([absolute] + members.map(\.path)).first(where: { WorkDirectoryGuard.gitIgnores($0, in: rootURL, interruptedBy: nil) }) {
                        let what = missing == absolute ? "--\(kind) \(path)" : "\(missing), which the workspace \(path) refers to"
                        questions.append(.init(kind: "options", question: "\(what): git ignores it, so the run's copy of the repository does not have it. Give the command that makes it in the copy with --prepare (for example 'xcodegen generate' or 'pod install').", choices: nil))
                    }
                }
            } catch let error as ValidationError {
                questions.append(.init(kind: "options", question: "--\(kind) \(error.message)", choices: nil))
            }
        }
        // The files that the run reads before it starts, read as it reads them
        do {
            _ = try Run.gate(failUnder: plan.reports.failUnder, failOnSurvived: plan.reports.failOnSurvived, baselineReport: plan.reports.baselineReport, cwd: cwd)
        } catch let error as ValidationError {
            questions.append(.init(kind: "options", question: error.message, choices: nil))
        }
        // A --work-dir that the run refuses (not its own, inside the copied tree, …): the same checks, which only read
        if let workDir = plan.other.workDir {
            let copyRoot = plan.other.copyScope == .gitRoot
                ? (try? GitDiff.git(["-C", rootURL.path, "rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                : nil
            let directory = URL(fileURLWithPath: Paths.canonical(URL(fileURLWithPath: workDir, relativeTo: cwd)))
            if let refusal = WorkDirectoryGuard.refusal(directory: directory, root: rootURL, copyRoot: copyRoot,
                                                        ignoredByGit: { WorkDirectoryGuard.gitIgnores($0, in: copyRoot ?? rootURL, interruptedBy: nil) }) {
                questions.append(.init(kind: "options", question: refusal.description, choices: nil))
            }
        }
        if let impactMap = plan.reports.impactMap, FileManager.default.contents(atPath: URL(fileURLWithPath: impactMap, relativeTo: cwd).path) == nil {
            questions.append(.init(kind: "options", question: "--impact-map: cannot read \(URL(fileURLWithPath: impactMap, relativeTo: cwd).path)", choices: nil))
        }

        // 3. The scheme and the destination, for xcodebuild
        if runner == .xcodebuild, let kind, let path {
            if projectOptions.scheme == nil {
                if kind == "package" {
                    questions.append(.init(kind: "scheme", question: "Which scheme of the package \(path)? `xcodebuild -list` in its directory shows them (it resolves the package's dependencies, which plan does not do): usually the product's name when the package declares exactly one product, and <package name>-Package otherwise. Give --scheme, or --runner swiftpm, which needs none.", choices: nil))
                } else if let schemes = ProjectSetup.schemesInFiles(kind: kind, path: path, directory: cwd) {
                    if schemes.count == 1 {
                        let reason = "discovered: the only scheme in the files of the \(kind)"
                        added.append((["--scheme", schemes[0]], reason))
                        settings.append(.init(option: "--scheme", value: schemes[0], source: reason))
                    } else {
                        questions.append(.init(kind: "scheme", question: "The \(kind) \(path) has several schemes. Which one tests the code? Give --scheme.", choices: schemes))
                    }
                } else {
                    questions.append(.init(kind: "scheme", question: "The files of the \(kind) \(path) do not tell all its schemes (it has no shared scheme, refers to a local package or a folder, or is a workspace with members other than projects); `xcodebuild -list` shows them. Which scheme? Give --scheme.", choices: nil))
                }
            }
            if projectOptions.destination.isEmpty {
                questions.append(.init(kind: "destination", question: kind == "package"
                    ? "Where do the tests run? Give --destination 'platform=macOS' for code that does not need iOS, or a simulator as 'id=<UDID>' (`xcrun simctl list devices` lists them)."
                    : "Where do the tests run? Tests hosted by an iOS app need a simulator: give --destination 'id=<UDID>' (`xcrun simctl list devices` lists them), or 'platform=macOS' for a macOS app.", choices: nil))
            }
        }
        if runner == .swiftpm, projectOptions.destination.isEmpty {
            settings.append(.init(option: "--destination", value: "platform=macOS", source: "default: swiftpm runs the tests on this machine"))
        }

        // 4. The base of the diff, and the files that the run would mutate
        var base: PlanDocument.Base?
        var files: PlanDocument.Files?
        var mutants: PlanDocument.Mutants?
        var selectionKnown = false
        /// The platform of the destination, as a report's `generator` names it (nil: no destination yet).
        var plannedPlatform: String?
        let since = target.since
        if since == nil, target.files.isEmpty {
            // Never the whole repository in place of a base that was not given
            let suggestion = (try? GitDiff.git(["-C", rootURL.path, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // With `since: null` in the file, the run stops without a base too: the question says how to keep the answer
            let question = target.only.isEmpty && target.retryUnresolved == nil
                ? RunProfile.requiredBaseMessage(plan.invocation.expansion, command: "plan") : nil
            questions.append(.init(kind: "base", question: question ?? "Which branch will the change be merged into? Give --since <ref> (for example origin/main), or name the files to mutate. Without either, a run mutates the whole repository, which plan does not propose.",
                                   choices: suggestion.flatMap { $0.isEmpty ? nil : [$0] }))
        } else if target.only.isEmpty, target.retryUnresolved == nil {
            do {
                var changed: [String: [ClosedRange<Int>]]?
                if let since {
                    let found = try RunSelection.changedLines(since: since, paths: rootPaths)
                    warnings += found.notes.map(\.message)
                    for note in found.notes where note.warning?.kind == "sinceUnknownPath" {
                        questions.append(.init(kind: "files", question: note.message, choices: nil))
                    }
                    changed = found.lines
                    let mergeBase = (try? GitDiff.git(["-C", rootURL.path, "merge-base", since, "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    base = .init(ref: since, source: settings.first { $0.option == "--since" }?.source ?? "command line", mergeBase: mergeBase.flatMap { $0.isEmpty ? nil : $0 })
                }
                var targetFiles = try target.files.map { try rootPaths.relative($0) }
                let packageDirectory = try path.flatMap { kind == "package" ? $0 : nil }.flatMap {
                    try rootPaths.packageDirectory(package: $0, rootGiven: target.root != nil, filesGiven: !target.files.isEmpty, onlyGiven: false)
                }
                var excluded = RunReport.Excluded()
                if targetFiles.isEmpty {
                    let selection = try RunSelection.defaultFiles(root: rootURL, patterns: (mutatorConfig.exclude ?? []) + target.exclude,
                                                                  packageDirectory: packageDirectory, changed: changed)
                    targetFiles = selection.files
                    excluded = selection.excluded
                    warnings += selection.notes.map(\.message)
                }
                if let changed, let since {
                    let narrowed = RunSelection.changedFiles(targetFiles, changed: changed, since: since, filesGiven: !target.files.isEmpty,
                                                             root: rootURL, packageDirectory: packageDirectory)
                    targetFiles = narrowed.files
                    warnings += narrowed.notes.map(\.message)
                }
                // The mutants, as the run makes them before its build
                var options = try Run.usage {
                    try mutatorConfig.generatorOptions(extraArid: plan.other.arid, extraDisabled: plan.other.disableOperator,
                                                       maxSwitches: plan.other.maxSwitchesPerExpression, extraEnabled: plan.other.enableOperator)
                }
                // The destination as the run reads it (a shorthand expanded, swiftpm's default), so that the run makes these mutants
                switch projectOptions.conditionalCompilationPlatform(runner: runner, simctlJSON: simctlJSON) {
                case .known(let platform):
                    options.targetPlatform = platform
                    plannedPlatform = RunTimeEstimate.platformDescription(platform)
                case .noDestination:
                    deferred.append(.init(setting: "#if os(…) branches", reason: "without a destination every branch is counted; the run leaves out the branches that are not compiled for its destination"))
                case .unknown(let destination, let simulatorsRead):
                    let why = simulatorsRead
                        ? "it names no platform, or its id is not a simulator that `xcrun simctl list devices` lists"
                        : "`xcrun simctl list devices` could not be read, which says the platform of an id"
                    plannedPlatform = RunTimeEstimate.platformDescription(nil)
                    deferred.append(.init(setting: "#if os(…) branches", reason: "the platform of --destination \(destination) is not known here (\(why)), so every branch is counted, as the run counts them before its build"))
                }
                OperatorDeclarationSources.apply(to: &options, root: rootURL, extraFiles: targetFiles.map { rootURL.appendingPathComponent($0).path })
                let generated = try MutantSelection.generate(files: targetFiles, root: rootURL, changedLines: changed, options: options)
                warnings += generated.warnings.map(\.message)
                // A changed file that cannot be mutated fails every gate of the run, and is never "nothing to run"
                for file in generated.skipped.keys.sorted() {
                    questions.append(.init(kind: "files", question: "\(file) cannot be mutated (\(generated.skipped[file] ?? "")): its changes would not be checked, and the run's gates do not pass. Fix the file, or leave it out with --exclude.", choices: nil))
                }
                var selected = generated.mutants
                if let limit = plan.limits.maxMutants, let sample = MutantSelection.sample(selected, limit: limit) { selected = sample.mutants }
                if let text = plan.limits.shard, let shard = ShardAssignment.parse(text) {
                    selected = MutantSelection.shard(selected, index: shard.index, count: shard.count).mutants
                }
                let acceptedURL = plan.verdicts.accepted.map { URL(fileURLWithPath: $0, relativeTo: cwd) } ?? rootURL.appendingPathComponent(AcceptedFile.defaultName)
                // As the run reads it: a file that cannot be read stops the run, so it is a question here
                let acceptedKeys: Set<String>
                do {
                    acceptedKeys = try AcceptedFile.load(acceptedURL).keys
                } catch {
                    throw ValidationError("the accepted file \(acceptedURL.path) cannot be read, and the run would stop: \(error.localizedDescription)")
                }
                files = .init(mutated: targetFiles, excluded: excluded.files.map { .init(file: $0.file, reason: $0.reason, detail: $0.detail) },
                              excludedCounts: excluded.counts, skipped: generated.skipped, packageDirectory: packageDirectory)
                mutants = .init(candidates: generated.mutants.count, selected: selected.count, ignored: generated.ignored.count,
                                accepted: selected.filter { acceptedKeys.contains($0.key) }.count, selectedKeys: selected.map(\.key),
                                maxMutants: plan.limits.maxMutants, shard: plan.limits.shard)
                selectionKnown = true
            } catch let error as ValidationError {
                questions.append(.init(kind: since != nil && base == nil ? "base" : "options", question: error.message, choices: nil))
            } catch let error as MutantSelection.Unreadable {
                questions.append(.init(kind: "options", question: error.description, choices: nil))
            } catch {
                // A failure of git or of the file system: said, with the plan around it
                questions.append(.init(kind: "options", question: "the files could not be chosen: \(error)", choices: nil))
            }
        }

        // 5. What only a build or the run without mutants can decide
        if plan.speed.sharedProcess || plan.speed.sharedProcessOff || (!plan.speed.sharedProcessAuto && plan.speed.launchDirectly) {
            // Given: nothing left to decide
        } else if runner == .xcodebuild || {
            #if os(macOS)
            true
            #else
            false
            #endif
        }() {
            deferred.append(.init(setting: "--shared-process auto", reason: "whether shared test processes save time is decided from the baseline's times, after the build"))
        }
        let configHasRunOptions = ((try? ConfigFile.object(at: configURL)) ?? nil).map { $0["run"] != nil || $0["profiles"] != nil } ?? false
        if plan.speed.selectTests == .none, kind == "project" || kind == "workspace" {
            // A profile of a file that init wrote, without selectTests: init left the selection out because its trials
            // showed other verdicts or no time saved with it. plan cannot see that, so it points to the file's reason
            // instead of offering the selection again
            let writtenByInit = plan.invocation.expansion.profile != nil
                && ((try? String(contentsOf: configURL, encoding: .utf8))?.contains("# Written by \(ToolInfo.name) init ") ?? false)
            if configHasRunOptions, writtenByInit, let profile = plan.invocation.expansion.profile {
                deferred.append(.init(setting: "--select-tests", reason: "the profile \(profile) of \(configURL.lastPathComponent), written by init, selects no tests by reach; init writes selectTests: reach only when its trials gave the same verdicts in less time, and the comment in the file says why it did not. Keep it out unless the comment says otherwise"))
            } else {
                recommendations.append(.init(option: "--select-tests reach", reason: "runs only the suites that execute a mutant; worth it when one run of all tests takes more than a few seconds, which the baseline measures"))
            }
        }
        if let prepare = plan.projectOptions.prepare {
            deferred.append(.init(setting: "--prepare", reason: "plan does not run \(GitOwnership.shellQuoted(prepare)); what it creates (a generated project, files that git ignores) is not looked at"))
        }
        if !configHasRunOptions {
            recommendations.append(.init(option: "\(ToolInfo.name) init", reason: "the repository has no run options in \(MutatorConfig.defaultName) yet; init tries the project (it builds and runs a sample of mutants, so plan does not call it) and writes the runner and the faster modes it found to be safe, for --profile pr"))
        }

        // 6. The command of the run: what was typed (with --profile, so that the run reads the config file as the plan
        // did), and what the plan found. Checked by the parser of run, with the config file's options, before it is offered
        let arguments = [ToolInfo.name, "run"] + added.flatMap(\.arguments) + typed
        // The other options are checked also while the container, the scheme or the destination is still asked for
        // (--max-mutants 0 is a mistake, not "nothing to run"): for this check only, and never in the command offered,
        // those three stand in for the answers
        let open = Set(questions.map(\.kind))
        var standIns: [String] = []
        if open.contains("container") { standIns += ["--package", "."] }
        if runner == .xcodebuild, open.contains("container") || open.contains("scheme") { standIns += ["--scheme", "Scheme"] }
        if runner == .xcodebuild, open.contains("destination") || open.contains("container") && projectOptions.destination.isEmpty { standIns += ["--destination", "platform=macOS"] }
        // The base is asked for once: the run's own refusal of `since: null` without a base is that question again
        if open.contains("base"), target.since == nil, target.retryUnresolved == nil, plan.invocation.expansion.requiredBase != nil { standIns += ["--since", "HEAD"] }
        do {
            let parsed = try XCMutate.parse(["run"] + standIns + Array(arguments.dropFirst(2)))
            if let run = parsed as? Run {
                // The files of its options with the config file and the accepted file at their default paths, which
                // `validate()` leaves out (#477); the reports at their default paths count only with --work-dir
                try run.checkFileUses(rootURL: rootURL)
                try run.checkProgressFileAgainstDefaultReports(cwd: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            } else {
                questions.append(.init(kind: "options", question: "the command is not a run", choices: nil))
            }
        } catch {
            questions.append(.init(kind: "options", question: XCMutate.message(for: error).trimmingCharacters(in: .whitespacesAndNewlines), choices: nil))
        }

        let status: String
        let summary: String
        // Options that the run refuses, and what plan does not cover, come first: they are no "nothing to run"
        let optionProblems = questions.contains { $0.kind == "options" || $0.kind == "unsupported" || $0.kind == "files" }
        // A share of --shard without mutants is still run: merge needs the report of every share
        if selectionKnown, !optionProblems, let mutants, mutants.candidates == 0 {
            status = PlanDocument.Status.noCandidates
            summary = files?.mutated.isEmpty ?? true ? "no production Swift file would be mutated" : "the files to mutate have no mutant on the selected lines"
        } else if !questions.isEmpty {
            status = PlanDocument.Status.needsInput
            summary = "\(questions.count) thing\(questions.count == 1 ? "" : "s") to answer before the run"
        } else {
            status = PlanDocument.Status.ready
            summary = "\(mutants?.selected ?? 0) mutant\(mutants?.selected == 1 ? "" : "s") in \(files?.mutated.count ?? 0) file\(files?.mutated.count == 1 ? "" : "s")"
        }
        let run = status == PlanDocument.Status.ready
            ? PlanDocument.RunCommand(arguments: arguments, commandLine: arguments.map(GitOwnership.shellQuoted).joined(separator: " "))
            : nil

        // 7. The estimate: read only, and never part of the command
        var estimate: RunTimeEstimate.Estimate?
        if let mutants, status != PlanDocument.Status.noCandidates {
            // As a report records it: the path as typed, relative to the directory the command runs in (an absolute
            // path, which a report does not compare, as the root sees it)
            let canonicalRoot = Paths.canonical(rootURL), here = Paths.canonical(cwd)
            let directory: String? = here == canonicalRoot ? "" : here.hasPrefix(canonicalRoot + "/") ? String(here.dropFirst(canonicalRoot.count + 1)) : nil
            let container = kind.flatMap { kind in
                path.flatMap { path in
                    path.hasPrefix("/") || directory == nil ? try? rootPaths.relative(path, mustExist: false) : RunTimeEstimate.relative(path, in: directory ?? "")
                }.map { RunTimeEstimate.Measured.Container(kind: kind, path: RunTimeEstimate.relative($0, in: "")) }
            }
            let speed = plan.speed
            // As the run decides it: off, then auto, then on; without any, off with --launch-directly or on Linux
            let sharing = speed.sharedProcessOff ? "off" : speed.sharedProcessAuto ? "auto" : speed.sharedProcess ? "on"
                : speed.launchDirectly || !Run.onMacOS ? "off" : "auto"
            // The options that decide which tests run and how they are built, as the run would take them; a scheme
            // that plan found counts, one that is still asked for is not known
            let scheme = projectOptions.scheme ?? added.first { $0.arguments.first == "--scheme" }.map { $0.arguments[1] }
            var projectValues: [String: [String]] = ["--test-plan": projectOptions.testPlan.map { [$0] } ?? [],
                                                     "--only-test-configuration": projectOptions.onlyTestConfiguration,
                                                     "--build-arg": projectOptions.buildArg, "--test-arg": projectOptions.testArg]
            if let scheme { projectValues["--scheme"] = [scheme] } else if runner == .swiftpm { projectValues["--scheme"] = [] }
            var planned = RunTimeEstimate.Planned(
                root: Paths.canonical(rootURL), container: container, runner: runner.rawValue, platform: plannedPlatform,
                // As the run records it: `manual` with --only-testing or --skip-testing; at least one worker per destination
                selectionMode: speed.selectTests == .none ? (projectOptions.onlyTesting.isEmpty && projectOptions.skipTesting.isEmpty ? "all" : "manual") : speed.selectTests.rawValue,
                onlyTesting: projectOptions.onlyTesting, skipTesting: projectOptions.skipTesting, projectValues: projectValues, sharedProcess: sharing,
                workers: max(speed.workers ?? 0, projectOptions.destination.count, 1), launchDirectly: speed.launchDirectly,
                selected: mutants.selected, maxMutantsGiven: plan.limits.maxMutants != nil, sharded: plan.limits.shard != nil,
                timeLimit: plan.limits.timeLimit.flatMap { text in TimeLimit.parse(text).map { (text, $0) } },
                hasGate: plan.reports.failUnder != nil || plan.reports.failOnSurvived || plan.reports.baselineReport != nil,
                stopsWhenGateDecided: plan.reports.stopWhenGateDecided, onLinux: {
                    #if os(macOS)
                    false
                    #else
                    true
                    #endif
                }())
            if projectOptions.scheme == nil, scheme != nil { planned.discovered.insert("--scheme") }
            var measured: RunTimeEstimate.Measured?
            var rejected: String?
            var notCompared: [String] = []
            var compared: [String] = []
            if let report = plan.timingReport {
                let url = URL(fileURLWithPath: report, relativeTo: cwd)
                do {
                    guard let data = FileManager.default.contents(atPath: url.path) else { throw RunTimeEstimate.Rejection("it cannot be read") }
                    var read = try RunTimeEstimate.read(report: data)
                    read.root = read.root.map { Paths.canonical(URL(fileURLWithPath: $0)) }
                    // Whether the report's commit is in this repository: git reads its objects, nothing is built
                    // (only an object name: a value of the file is never passed to git as an option)
                    let commitInRepository = read.commit.map { sha in
                        sha.count >= 7 && sha.allSatisfy(\.isHexDigit) && (try? GitDiff.git(["-C", rootURL.path, "cat-file", "-e", sha + "^{commit}"])) != nil
                    }
                    (notCompared, compared) = try RunTimeEstimate.compatibility(of: read, with: planned, commitInRepository: commitInRepository)
                    measured = read
                } catch let rejection as RunTimeEstimate.Rejection {
                    rejected = rejection.reason
                }
            }
            var made = RunTimeEstimate.estimate(planned: planned, measured: measured, report: plan.timingReport, rejected: rejected)
            made.assumptions = compared + made.assumptions + notCompared.map { "not compared with the report: \($0)" }
            if let run, var bounded = made.budget?.bounded {
                // Right after `run`, never after a `--` of the typed arguments; checked by the parser of run as the
                // command of the plan is
                let arguments = Array(run.arguments.prefix(2)) + ["--max-mutants", String(bounded.maxMutants)] + run.arguments.dropFirst(2)
                if let parsed = try? XCMutate.parse(Array(arguments.dropFirst())),
                   let parsedRun = parsed as? Run, parsedRun.limits.maxMutants == bounded.maxMutants {
                    bounded.arguments = arguments
                    bounded.commandLine = arguments.map(GitOwnership.shellQuoted).joined(separator: " ")
                    made.budget?.bounded = bounded
                } else {
                    made.budget?.bounded = nil
                }
            }
            if let budget = made.budget, budget.verdict == "fixedCostsExceed" {
                warnings.append("--time-limit \(budget.limit): what the run spends before its first mutant (estimated \(budget.beforeMutantsSeconds.map(RunTimeEstimate.duration) ?? "")) reaches the limit, so the run would stop before any mutant gets a verdict")
            }
            estimate = made
        }
        return PlanDocument(status: status, summary: summary, workingDirectory: cwd.path, root: rootURL.path,
                            project: .init(kind: kind, path: path, runner: runner.rawValue, runnerSource: runnerSource),
                            base: base, files: files, mutants: mutants, settings: settings, recommendations: recommendations,
                            deferred: deferred, questions: questions, warnings: warnings, estimate: estimate, run: run)
    }
}
