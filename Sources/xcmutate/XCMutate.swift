import ArgumentParser
import Foundation
import MutatorCore
import MutatorRunner

@main
struct XCMutate: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: ToolInfo.name,
        abstract: "Mutation testing for Swift and Xcode projects: find the changes to your code that your tests would not notice.",
        discussion: """
        Start with a run in the directory of a Swift package (`xcodebuild -list` shows the scheme):

          \(ToolInfo.name) run --package . --scheme <scheme> --destination 'platform=macOS'

        `\(ToolInfo.name) run --help` has the examples for an Xcode project and for the lines of a pull request.
        Documentation: \(Documentation.url)/getting-started.md
        """,
        version: ToolInfo.version,
        subcommands: [Run.self, Plan.self, Merge.self, List.self, Show.self, Apply.self, InitCommand.self, Accept.self, Clean.self, AgentGuideCommand.self, Instrument.self, TestScopeCommand.self, Compare.self]
    )

    /// As the default `main`, except for an error that a command raises while it runs (a file that does not exist,
    /// a name git does not know, a report that cannot be read): the message says what is wrong, and the usage of the
    /// command line, which ArgumentParser appends to every `ValidationError`, is not printed after it. A mistake in
    /// the options themselves (found while parsing and in `validate`) is still followed by the usage.
    static func main() {
        var command: ParsableCommand
        do {
            command = try parse(Array(CommandLine.arguments.dropFirst()))
        } catch {
            exit(withError: error)
        }
        do {
            try command.run()
        } catch let error as ValidationError {
            FileHandle.standardError.write(Data("Error: \(error.message)\n".utf8))
            Foundation.exit(64)
        } catch {
            exit(withError: error)
        }
    }
}

extension XCMutate {
    /// `--shared-process auto` and `--shared-process=auto` become `--shared-process-auto`, and `--shared-process off`
    /// and `--shared-process=off` become `--shared-process-off`: a flag cannot take a value, and `--shared-process`
    /// alone keeps its meaning.
    static func rewrittenArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                result += arguments[index...]
                break
            }
            if argument == "--shared-process=auto" {
                result.append("--shared-process-auto")
            } else if argument == "--shared-process=off" {
                result.append("--shared-process-off")
            } else if argument == "--shared-process", index + 1 < arguments.count, ["auto", "off"].contains(arguments[index + 1]) {
                result.append("--shared-process-\(arguments[index + 1])")
                index += 1
            } else {
                result.append(argument)
            }
            index += 1
        }
        return result
    }
}

enum Documentation {
    /// Where the documentation of the published repository is.
    static let url = "https://github.com/RyoHirota68/xcmutate/blob/main/docs"
}

func warn(_ message: String) {
    FileHandle.standardError.write(Data("\(ToolInfo.name): warning: \(message)\n".utf8))
}

/// The config file: the one given with --config (relative to `cwd` when given), else the one at the root
/// (`ConfigFile.locate`: `xcmutate.yml`, or `xcmutate.config.json` of earlier versions; two of them stop the command).
func configFile(given: String?, root: URL, cwd: URL?) throws -> URL {
    if let given { return cwd.map { URL(fileURLWithPath: given, relativeTo: $0).standardizedFileURL } ?? URL(fileURLWithPath: given) }
    do {
        return try ConfigFile.locate(root: root)
    } catch let ambiguous as ConfigFile.Ambiguous {
        throw ValidationError(ambiguous.description)
    }
}

/// Reads the config file and prints warnings such as unknown keys to standard error.
func loadConfig(_ url: URL) throws -> MutatorConfig {
    do {
        let config = try MutatorConfig.load(url)
        for message in config.loadWarnings { warn(message) }
        return config
    } catch let error as MutatorConfig.ConfigError {
        throw ValidationError("\(error)")
    }
}

/// The options that decide which mutants a file has: those of `show` and `apply`, which name one mutant by its key.
struct MutationOptions: ParsableArguments {
    @Option(help: "Directory that file paths and stable keys are relative to, and where the config file is looked up (default: the git top-level directory of the current directory, as for run; the current directory outside git).")
    var root: String?

    @Option(help: "Maximum number of switches in one expression (default: 12, or the config file).")
    var maxSwitchesPerExpression: Int?

    @Option(help: "Call to leave alone (arid), in addition to \(MutatorConfig.defaultName) (repeatable). Matches the callee text, its prefix before '.' or '(', or the last name.")
    var arid: [String] = []

    @Option(help: "Operator to disable (repeatable), in addition to \(MutatorConfig.defaultName).")
    var disableOperator: [String] = []

    @Option(help: "Operator that is off by default to enable (repeatable), in addition to \(MutatorConfig.defaultName).")
    var enableOperator: [String] = []

    @Option(help: "Config file (default: <root>/\(MutatorConfig.defaultName), or \(ConfigFile.jsonName) of versions up to 0.14). A path ending in .json is read as JSON, any other as YAML.")
    var config: String?

    func generatorOptions() throws -> GeneratorOptions {
        let url = try configFile(given: config, root: rootURL, cwd: nil)
        return try loadConfig(url).generatorOptions(extraArid: arid, extraDisabled: disableOperator, maxSwitches: maxSwitchesPerExpression, extraEnabled: enableOperator)
    }

    /// As for `run`: the directory given with --root, else the top level of the git repository that holds the current
    /// directory, else the current directory. (With another default than `run`, `list` in a subdirectory would not
    /// read the project's config file, and would print keys that `run` does not know.)
    var rootURL: URL {
        if let root { return URL(fileURLWithPath: root).standardizedFileURL }
        if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            return URL(fileURLWithPath: top).standardizedFileURL
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
    }
}

/// The options of the commands that look at files: which files, and the options that decide their mutants.
struct CommonOptions: ParsableArguments {
    @Option(help: "Only the mutants on lines changed since this git ref (for example origin/main). Uncommitted changes count.")
    var since: String?

    @OptionGroup var mutation: MutationOptions

    @Argument(help: "Swift files to look at. list: may be left out with --since (the changed files that run would mutate are taken).")
    var files: [String] = []

    var root: String? { mutation.root }
    var config: String? { mutation.config }
    var rootURL: URL { mutation.rootURL }
    func generatorOptions() throws -> GeneratorOptions { try mutation.generatorOptions() }

    func relativePath(_ file: String) -> String {
        let path = Paths.canonical(URL(fileURLWithPath: file))
        let rootPath = Paths.canonical(rootURL) + "/"
        return path.hasPrefix(rootPath) ? String(path.dropFirst(rootPath.count)) : URL(fileURLWithPath: file).standardizedFileURL.path
    }

    /// `--package <dir>` of `list`, as `run` takes it: a subdirectory of the root limits the files chosen by `--since`
    /// to that directory (without --root and without file arguments). Nil when there is nothing to narrow.
    func packageDirectory(_ package: String?) throws -> String? {
        guard let package, root == nil, files.isEmpty else { return nil }
        let url = URL(fileURLWithPath: package, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ValidationError("--package \(package) does not exist (looked for \(url.path); paths are relative to the current directory)")
        }
        let relative = relativePath(url.path)
        return relative.isEmpty || relative == "." || relative.hasPrefix("/") ? nil : relative
    }

    /// Processes all files. IDs are sequential from 0 across files.
    /// - Parameter packageDirectory: from `packageDirectory(_:)`: the files that --since chooses are those below it.
    /// - Parameter targetPlatform: the platform for which `#if` is evaluated, as in a run (`list --destination`);
    ///   nil: every branch of `#if` gets its mutants.
    func processAll(packageDirectory: String? = nil, observeInfection: Bool = false, targetPlatform: TargetPlatform? = nil) throws -> [FileResult] {
        let changed = try since.map { try GitDiff.changedLines(since: $0, root: rootURL) }
        var files = files
        if files.isEmpty {
            // Without files, --since chooses them as `run --since` does: the Swift files that git knows, minus tests,
            // generated code and the `exclude` patterns, of which those that changed
            guard let since, let changed else {
                throw ValidationError("Name the Swift files to look at, or give --since <ref> to take the files that changed since that commit.")
            }
            let configURL = try configFile(given: config, root: rootURL, cwd: nil)
            var selection: FileSelector.Selection
            do {
                selection = try WorkCopyFiles.select(root: rootURL, patterns: try loadConfig(configURL).exclude ?? [])
            } catch let error as ValidationError {
                // A failed git command, with git's own words: a refusal for the owner is said with its command
                if let refusal = GitOwnership.refusal(at: rootURL.path) { throw ValidationError(refusal) }
                throw error
            } catch {
                throw GitDiff.notInRepository(rootURL.path, "so there is no list of tracked files to choose from. Name the Swift files as arguments.")
            }
            if let packageDirectory { selection = selection.narrowed(to: packageDirectory) }
            files = selection.included.map { rootURL.appendingPathComponent($0).path }
                .filter { changed[URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path] != nil }
            if files.isEmpty { warn("--since \(since): no Swift file that would be mutated has changed under \(packageDirectory.map { rootURL.appendingPathComponent($0).path } ?? rootURL.path).") }
        }
        var options = try generatorOptions()
        options.targetPlatform = targetPlatform
        OperatorDeclarationSources.apply(to: &options, root: rootURL, extraFiles: files)
        let processor = FileProcessor(options: options, observeInfection: observeInfection)
        var results: [FileResult] = []
        var nextID = 0
        for file in files {
            let source: String
            do {
                source = try SourceText.read(URL(fileURLWithPath: file))
            } catch let error as SourceText.NotUTF8 {
                throw ValidationError(error.description)
            } catch {
                throw ValidationError("\(file) cannot be read: \(error.localizedDescription)")
            }
            var lines: [ClosedRange<Int>]?
            if let changed {
                let absolute = URL(fileURLWithPath: file).standardizedFileURL.resolvingSymlinksInPath().path
                lines = changed[absolute] ?? []
            }
            let result = processor.process(source: source, file: relativePath(file), firstID: nextID, changedLines: lines)
            for warning in result.warnings { warn("\(result.file):\(warning.line): \(warning.message)") }
            nextID += result.mutants.count
            results.append(result)
        }
        return results
    }
}

enum OutputFormat: String, ExpressibleByArgument {
    case text, json
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List the mutants of some files, without running.",
        discussion: """
        Nothing is built or run. Use it to see how many mutants a change has before a run, or to look up stable keys.

        Examples:
          \(ToolInfo.name) list --since origin/main
          \(ToolInfo.name) list --since origin/main --package Shop
          \(ToolInfo.name) list --keys Sources/App/Cart.swift
          \(ToolInfo.name) list --since origin/main --destination 'platform=iOS Simulator'
        """)

    @OptionGroup var common: CommonOptions

    @Option(help: "Leave out, as a run with this destination does, the mutants in branches of `#if` that its platform does not compile ('platform=macOS', 'platform=iOS Simulator', 'platform=Linux'; macOS, or a simulator's UDID). Without it, every branch of `#if` gets its mutants.")
    var destination: String?

    @Option(help: "The --package of the run: a subdirectory limits the files that --since chooses to that directory, as run does (without --root and without file arguments). Paths and keys stay relative to the root.")
    var package: String?

    @Option(help: "Output format.")
    var format: OutputFormat = .text

    @Flag(help: "Also list ignored candidates (text format).")
    var showIgnored = false

    @Flag(name: .customLong("keys"), help: "Text format: end every line with the stable key of the mutant (what run --only and accept take).")
    var showKeys = false

    func validate() throws {
        _ = try platform()
    }

    /// The platform of `--destination`, for which `#if` is evaluated; nil without it.
    func platform() throws -> TargetPlatform? {
        guard let destination else { return nil }
        guard let expanded = SimulatorCheck.expandingShorthand(destination) else {
            throw ValidationError(SimulatorCheck.unknownShorthand(destination))
        }
        guard let platform = SimulatorCheck.platform(forDestination: expanded, interruptedBy: nil) else {
            throw ValidationError("--destination \(destination): its platform is not known (a 'platform=' of macOS, iOS, tvOS, watchOS, visionOS, their simulators, or Linux; an 'id=' of a simulator that `xcrun simctl list devices` shows).")
        }
        return platform
    }

    func run() throws {
        let results = try common.processAll(packageDirectory: try common.packageDirectory(package), targetPlatform: try platform())
        switch format {
        case .json:
            try printJSON(Manifest(results: results))
        case .text:
            for r in results {
                if let reason = r.skippedReason {
                    print("\(r.file): skipped (\(reason))")
                    continue
                }
                for m in r.mutants {
                    print("\(m.file):\(m.start.line):\(m.start.column): [\(m.id)] \(m.operator.rawValue) `\(m.original)` -> `\(m.replacement)`  (\(m.enclosingDecl))" + (showKeys ? "  \(m.key)" : ""))
                }
                if showIgnored {
                    for i in r.ignored {
                        print("\(i.file):\(i.start.line):\(i.start.column): [ignored: \(i.reason.rawValue)] \(i.operator.rawValue) `\(i.original)` -> `\(i.replacement)`")
                    }
                }
            }
            let total = results.reduce(0) { $0 + $1.mutants.count }
            let ignored = results.reduce(0) { $0 + $1.ignored.count }
            print("\(total) mutants, \(ignored) ignored, \(results.count) files" + (ignored > 0 && !showIgnored ? " (--show-ignored lists the ignored candidates and why)" : ""))
        }
    }
}

/// The mutant that a stable key names in the current source of its file, made with the options of `list` and `run`.
struct MutantLookup {
    var mutant: Mutant
    var file: URL
    var source: String
    var mutated: String

    /// - Parameter command: `show` or `apply`, for the messages.
    static func find(_ key: String, command: String, common: MutationOptions) throws -> MutantLookup {
        guard let separator = key.range(of: "::"), !key[..<separator.lowerBound].isEmpty else {
            throw ValidationError("\(RetryUnresolved.shown(key: key)) is not a stable key (`<file>::<declaration>::<operator>::<hash>`). Take the key from a report or from `\(ToolInfo.name) list --keys <file>`.")
        }
        // The checks of the keys of --only and --retry-unresolved: a key built from a report or a comment must not make
        // the command read a file outside the root, or `apply` write into one
        if let problem = RetryUnresolved.keyProblem(key, command: command) { throw ValidationError(problem) }
        let relative = String(key[..<separator.lowerBound])
        let file = common.rootURL.appendingPathComponent(relative)
        if let problem = RetryUnresolved.linkProblem(relative, under: common.rootURL) {
            throw ValidationError("\(command): the key names the file \(relative), which is not read: \(problem)")
        }
        if let problem = RetryUnresolved.fileProblem(at: file) {
            throw ValidationError("\(command): the key names the file \(relative), which is not read: \(problem)")
        }
        let source: String
        do {
            source = try SourceText.read(file)
        } catch let error as SourceText.NotUTF8 {
            throw ValidationError(error.description)
        } catch {
            throw ValidationError("\(file.path) cannot be read (\(error.localizedDescription)). The file of a key is relative to the root (--root, default: the top level of the git repository).")
        }
        var options = try common.generatorOptions()
        OperatorDeclarationSources.apply(to: &options, root: common.rootURL, extraFiles: [file.path])
        let result = FileProcessor(options: options).process(source: source, file: relative, firstID: 0)
        guard let mutant = result.mutants.first(where: { $0.key == key }) else {
            throw ValidationError("No mutant of the current \(relative) has the key \(RetryUnresolved.shown(key: key)). Either the code that the key names changed since the report (a key changes with the code of its declaration), or the options differ from those of the run (operators turned on or off on the command line). Run again, or look the key up with `\(ToolInfo.name) list --keys \(relative)`.")
        }
        guard let mutated = SingleMutation.apply(mutant, to: source) else {
            throw ValidationError("The mutant \(key) cannot be written into \(relative): its range does not hold the code it was made from. Please report this as a bug.")
        }
        return MutantLookup(mutant: mutant, file: file, source: source, mutated: mutated)
    }

    var diff: String { SingleMutation.unifiedDiff(original: source, mutated: mutated, path: mutant.file) }
}

struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print a mutant as a diff of its file.",
        discussion: """
        The diff shows the mutant as plain code, as `apply` would write it, not the switch that a run embeds. \
        The key is looked up in the current source with the options of the config file, as `list` does; give the \
        same --enable-operator and --disable-operator as the run that reported it.

        Example:
          \(ToolInfo.name) show '<key from the report>'
        """)

    @Argument(help: "Stable key of the mutant (from a report or `list --keys`).")
    var key: String

    @OptionGroup var common: MutationOptions

    func run() throws {
        let found = try MutantLookup.find(key, command: "show", common: common)
        print(found.diff, terminator: "")
    }
}

struct Apply: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Write a mutant into its file, to try a test against it.",
        discussion: """
        Writes the mutant as plain code into the file of the working tree, so that a new test can be run against it \
        in Xcode: it should fail with the mutant and pass after `git restore`. The file must have no uncommitted \
        changes (staged or not), so that git can undo the mutant; the command prints how. The mutated code is on \
        one line, as in a run: a mutant whose code spans several lines makes the file shorter.

        Example:
          \(ToolInfo.name) apply '<key from the report>'
          # run the new test in Xcode: it fails
          git restore -- <file>
          # run it again: it passes
        """)

    @Argument(help: "Stable key of the mutant (from a report or `list --keys`).")
    var key: String

    @OptionGroup var common: MutationOptions

    func run() throws {
        let found = try MutantLookup.find(key, command: "apply", common: common)
        let directory = found.file.deletingLastPathComponent().path
        let status: String
        do {
            // A file that git does not track (also an ignored one) could not be restored
            _ = try GitDiff.git(["ls-files", "--error-unmatch", "--", found.file.path], cwd: directory)
            status = try GitDiff.git(["status", "--porcelain", "--", found.file.path], cwd: directory)
        } catch {
            throw ValidationError("git does not track \(found.mutant.file), so it could not undo the change; nothing was written. `\(ToolInfo.name) show` prints the change instead.")
        }
        if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("\(found.mutant.file) has uncommitted changes (staged or not); nothing was written. Commit or stash them first, so that `git restore` undoes only the mutant.")
        }
        // The file could have been saved while the mutants were made
        guard (try? SourceText.read(found.file)) == found.source else {
            throw ValidationError("\(found.mutant.file) changed while the mutant was looked up; nothing was written. Try again.")
        }
        try SourceText.write(found.mutated, to: found.file)
        print(found.diff, terminator: "")
        print("Wrote the mutant into \(found.mutant.file). To undo it: git restore -- \(found.mutant.file)")
    }
}

/// `xcmutate agent-guide`: the procedure for coding agents, as text on standard output. It reads nothing (no
/// project, no git, no file): the text is compiled in, so it is that of the installed version.
struct AgentGuideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent-guide",
        abstract: "Print the procedure for coding agents.",
        discussion: """
        The procedure: find the gaps, write tests, check again. Without options the command prints the guide for a \
        coding agent that is asked to close the gaps in a project's tests. The text is compiled into the tool, so it \
        matches the installed version, and no project is needed.

        --task <task> prints the procedure of one task instead, made from the rules that every task shares and the \
        sections of the guide that the task needs:
        \(AgentTaskIndex.list)

        With --install it writes the file through which an agent finds the guide by itself, at the root of the git \
        repository that holds the current directory (the current directory outside a repository). It looks at the \
        project to decide what to write:
          a .claude/ folder   the Claude Code skill (.claude/skills/mutation-test-loop/SKILL.md)
          an .agents/ folder  the Codex skill (.agents/skills/mutation-test-loop/SKILL.md)
          an AGENTS.md        a section in it, between two marker comments; the rest of the file is not touched
          several of these    each of them
          none of these       a new AGENTS.md
        Without a .claude/ folder it also prints how to add the Claude Code skill.
        A second run replaces only the tool's own parts and changes nothing when they are up to date.

        --install-for <target> writes one target instead:
        \(AgentInstall.targetList)

        Examples:
          \(ToolInfo.name) agent-guide
          \(ToolInfo.name) agent-guide --task review
          \(ToolInfo.name) agent-guide --install
          \(ToolInfo.name) agent-guide --install-for claude
          \(ToolInfo.name) agent-guide --install-for claude --user
        """)

    @Option(help: ArgumentHelp("Print the procedure of one task instead of the whole guide: \(AgentTasks.all.map(\.name).joined(separator: ", ")).", valueName: "task"))
    var task: String?

    @Flag(help: "Write the file through which an agent finds the guide, chosen from what the project has (.claude/, .agents/, AGENTS.md), instead of printing the guide.")
    var install = false

    @Option(name: .customLong("install-for"), help: ArgumentHelp("Write one target instead of the ones --install chooses: claude, codex or agents-md.", valueName: "target"))
    var installFor: String?

    @Flag(help: "With --install-for claude or codex: write the skill to your home directory (~/.claude/skills or ~/.agents/skills), for all your projects, instead of the repository.")
    var user = false

    @Flag(help: "With --install or --install-for: replace a skill file that differs from what the tool writes. Without it such a file is left alone.")
    var force = false

    func validate() throws {
        if user, installFor == nil {
            throw ValidationError("--user needs a target: \(ToolInfo.name) agent-guide --install-for claude --user (or codex). --install alone writes only into the project.")
        }
        if force, !install, installFor == nil { throw ValidationError("--force belongs to --install or --install-for <target>.") }
        if task != nil, install || installFor != nil { throw ValidationError("--task prints a procedure; it does not go with --install or --install-for.") }
        if let task, AgentTaskIndex.task(named: task) == nil {
            throw ValidationError("--task \(task): there is no such task. The tasks are:\n\(AgentTaskIndex.list)")
        }
    }

    func run() throws {
        if let task, let found = AgentTaskIndex.task(named: task) {
            FileHandle.standardOutput.write(Data(found.text.utf8))
            return
        }
        guard install || installFor != nil else {
            FileHandle.standardOutput.write(Data(AgentGuide.text.utf8))
            return
        }
        var root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
        if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            root = URL(fileURLWithPath: top).standardizedFileURL
        }
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory())
        let detection = installFor == nil ? AgentInstall.detect(root: root) : nil
        let names = installFor.map { [$0] } ?? detection?.targets ?? []
        var failed: AgentInstall.Failure?
        for name in names {
            do {
                let result = try AgentInstall.install(name, root: root, home: home, user: user, force: force)
                let line = AgentInstall.message(result.outcome, target: result.target, found: detection.map { AgentInstall.reason(name, $0) }, root: user ? nil : root)
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
            } catch let failure as AgentInstall.Failure {
                FileHandle.standardError.write(Data("Error: \(failure.description)\n".utf8))
                failed = failed ?? failure
            }
        }
        if let detection, !detection.claudeFolder, failed == nil {
            FileHandle.standardOutput.write(Data((AgentInstall.claudeHint + "\n").utf8))
        }
        if let failed {
            if case .unknownTarget = failed { throw ExitCode(64) }
            throw ExitCode(ExitCodes.infrastructure)
        }
    }
}

struct Instrument: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "For diagnosing the tool: write instrumented files.",
        discussion: """
        `run` does this itself in its work copy. Use this command to look at what the tool makes of a file: every \
        mutant embedded behind a switch that is off, and a static check of the result.

        Example:
          \(ToolInfo.name) instrument --output-dir /tmp/instrumented Sources/App/Cart.swift
        """)

    @OptionGroup var common: CommonOptions

    @Flag(help: "Overwrite the input files.")
    var inPlace = false

    @Option(help: "Write instrumented files under this directory, keeping paths relative to --root.")
    var outputDir: String?

    @Option(help: "Write the mutant manifest (JSON) to this path.")
    var manifest: String?

    @Flag(help: "Also write the comparison of mutated and original values that `run` builds for its run after the verdicts. `run` falls back to the file without it when it does not compile; this command does not.")
    var recordInfection = false

    func validate() throws {
        if inPlace == (outputDir != nil) {
            throw ValidationError("Specify exactly one of --in-place or --output-dir.")
        }
        if common.files.isEmpty { throw ValidationError("Missing expected argument '<files> ...'") }
    }

    func run() throws {
        let results = try common.processAll(observeInfection: recordInfection)
        var failed = false
        for r in results {
            if !r.verification.isValid {
                failed = true
                FileHandle.standardError.write(Data("verification failed: \(r.file): \(r.verification.problems.joined(separator: "; "))\n".utf8))
                continue
            }
            let destination: URL
            if inPlace {
                destination = common.rootURL.appendingPathComponent(r.file)
            } else {
                destination = URL(fileURLWithPath: outputDir!).appendingPathComponent(r.file)
                try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try SourceText.write(r.instrumented, to: destination)
        }
        if let manifest {
            let data = try JSONEncoder.pretty.encode(Manifest(results: results))
            try data.write(to: URL(fileURLWithPath: manifest))
        }
        let total = results.reduce(0) { $0 + $1.mutants.count }
        print("instrumented \(total) mutants in \(results.count) files")
        if failed { throw ExitCode(2) }
    }
}

struct Manifest: Encodable {
    struct FileEntry: Encodable {
        var file: String
        var skippedReason: String?
        var outOfDiffCount: Int
        var verification: VerificationResult
        var mutants: [Mutant]
        var ignored: [IgnoredMutant]
    }

    var environmentVariable = Instrumenter.environmentVariable
    var files: [FileEntry]

    init(results: [FileResult]) {
        files = results.map {
            FileEntry(file: $0.file, skippedReason: $0.skippedReason, outOfDiffCount: $0.outOfDiffCount,
                      verification: $0.verification, mutants: $0.mutants, ignored: $0.ignored)
        }
    }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

extension JSONEncoder {
    static var compact: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

func printJSON(_ value: some Encodable) throws {
    let data = try JSONEncoder.pretty.encode(value)
    print(String(decoding: data, as: UTF8.self))
}

enum GitDiff {
    /// What `--since` found: the changed lines per absolute path, and the files whose changes git does not show in a diff.
    struct Changes {
        var lines: [String: [ClosedRange<Int>]] = [:]
        /// Files that count as changed in every line for a reason other than being new, with the reason.
        var wholeFiles: [String: String] = [:]
        /// `<ref>` and HEAD have no common commit in the clone (a shallow clone, or unrelated histories): the diff is
        /// against `<ref>` itself, so it also holds what changed on `<ref>` after the branch left it.
        var noMergeBase = false
    }

    /// Options that make the output of git the same whatever the user's configuration: `diff.mnemonicPrefix`,
    /// `diff.noprefix`, `diff.relative`, `core.quotePath`, external diff drivers and text conversion, colour.
    static let stableOutput = ["-c", "core.quotePath=false", "-c", "diff.mnemonicPrefix=false", "-c", "diff.noprefix=false", "-c", "color.ui=false"]

    /// Turns the diff from the fork point (merge-base) of `<ref>` and HEAD to the working tree into changed line ranges per absolute path
    /// (including uncommitted changes and untracked files). git is run against the repository at `root`.
    static func changedLines(since ref: String, root: URL) throws -> [String: [ClosedRange<Int>]] {
        try changes(since: ref, root: root).lines
    }

    static func changes(since ref: String, root: URL) throws -> Changes {
        // --since compares with a commit: outside a repository there is nothing to compare with. Said in those
        // words, not as the git command that failed
        guard let top = (try? git(["-C", root.path, "rev-parse", "--show-toplevel"]))?.trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty else {
            if let refusal = GitOwnership.refusal(at: root.path) { throw ValidationError("--since \(ref): \(refusal)") }
            throw ValidationError("--since \(ref): \(root.path) is not inside a git repository, so there is no commit to compare with. Leave --since out to mutate whole files (and name the files, since there is no list of tracked files either), or run `git init` and commit first.")
        }
        // Diff against the fork point (even if `origin/main` has moved ahead, lines you did not touch are not included)
        // A name that git does not know is a mistake of the caller; say that, not which git command failed
        guard (try? git(["rev-parse", "--verify", "--quiet", ref + "^{commit}"], cwd: top)) != nil else {
            throw ValidationError("--since \(ref): git knows no commit of that name in \(top) (a branch that was not fetched, or a typing error; `git branch -a` lists the branches).")
        }
        let mergeBase = (try? git(["merge-base", ref, "HEAD"], cwd: top).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let base = mergeBase ?? ref
        // --text: a file that `.gitattributes` marks `-diff` (binary) is compared as text all the same.
        // --inter-hunk-context=0: `diff.interHunkContext` would otherwise join nearby hunks into one that holds the
        // unchanged lines between them, and those lines would count as changed
        let diff = try git(stableOutput + ["diff", "--unified=0", "--inter-hunk-context=0", "--no-color", "--no-ext-diff", "--no-textconv", "--text", "--no-relative",
                                           "--src-prefix=a/", "--dst-prefix=b/", base, "--", "*.swift"], cwd: top)
        var result = Changes()
        result.noMergeBase = mergeBase == nil
        func absolute(_ path: String) -> String {
            URL(fileURLWithPath: top).appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        for (path, ranges) in DiffFilter.parseUnifiedDiff(diff) { result.lines[absolute(path)] = ranges }
        // All lines of untracked files are treated as changed.
        let untracked = try git(stableOutput + ["ls-files", "-z", "--others", "--exclude-standard", "--", "*.swift"], cwd: top)
        // Not those inside a work directory of the tool (its copy of the sources), which no run selects (#651)
        for path in GitPathList.outsideWorkDirectories(GitPathList.parse(untracked), root: URL(fileURLWithPath: top)) { result.lines[absolute(path)] = [1...Int.max] }
        // `git diff` leaves out the changes of files marked assume-unchanged or skip-worktree (`git update-index`).
        // The work copy holds their changed text all the same, so they are compared here: changed means every line.
        let flagged = (try? git(stableOutput + ["ls-files", "-z", "-v", "--", "*.swift"], cwd: top)) ?? ""
        for entry in flagged.split(separator: "\0") {
            guard let tag = entry.first, entry.count > 2, tag.isLowercase || tag == "S" else { continue }
            let path = String(entry.dropFirst(2))
            let current = FileManager.default.contents(atPath: absolute(path))
            let earlier = try? gitData(["show", "\(base):\(path)"], cwd: top)
            if current != earlier, current != nil {
                result.lines[absolute(path)] = [1...Int.max]
                result.wholeFiles[absolute(path)] = "git hides its changes (assume-unchanged or skip-worktree), so every line counts as changed"
            }
        }
        return result
    }

    static func gitData(_ arguments: [String], cwd: String? = nil) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ValidationError("git \(arguments.joined(separator: " ")) failed with status \(process.terminationStatus)") }
        return data
    }

    /// "<path> is not inside a git repository, <rest>", unless git refuses the repository there for its owner: then
    /// that cause and the command that marks the repository as safe, since naming files would not help.
    static func notInRepository(_ path: String, _ rest: String) -> ValidationError {
        if let refusal = GitOwnership.refusal(at: path) { return ValidationError(refusal) }
        return ValidationError("\(path) is not inside a git repository, \(rest)")
    }

    static func git(_ arguments: [String], cwd: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errorPipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ValidationError("git \(arguments.joined(separator: " ")) failed with status \(process.terminationStatus)" + (message.isEmpty ? "" : ": \(message)"))
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// `run`: the options under the heading "What to mutate" of its help.
struct TargetOptions: ParsableArguments {
    @Argument(help: "Swift files to mutate (relative to the current directory). Default: every Swift file that git knows, minus tests, generated code and the `exclude` patterns.")
    var files: [String] = []

    @Option(help: "Mutate only the lines changed since this git ref (for example origin/main). Uncommitted changes and untracked files count.")
    var since: String?

    @Option(help: "Run only the mutants with these stable keys (repeatable). The keys are in every report.")
    var only: [String] = []

    @Option(help: "Run again the Survived and NotReached mutants of an earlier JSON report (of any scope, --since too), found by their stable keys in the current sources, and report what became of each: detected now, still undetected, accepted since, inconclusive, or no current match with the reason. Accepted mutants of that report are not run. Not with file arguments, --since, --only, --max-mutants or --shard. Never writes the accepted file.")
    var retryUnresolved: String?

    @Option(help: "Leave these files out (repeatable, gitignore-style glob; a leading ! includes again). Adds to `exclude` in \(MutatorConfig.defaultName).")
    var exclude: [String] = []

    @Option(help: "Directory that is copied and mutated. Default: the top level of the git repository that holds the current directory.")
    var root: String?
}

/// `run`: the options under the heading "How to build and test" of its help.
struct ProjectOptions: ParsableArguments {
    @Option(help: "Swift package directory (for example `.`). Give exactly one of --package, --project, --workspace. A subdirectory of the repository limits the default files to mutate to that directory (without --root and without file arguments); paths and keys stay relative to the root. xcodebuild would build an .xcworkspace or .xcodeproj at the top of that directory instead of Package.swift, so under xcodebuild the tool removes those from its copy (after --prepare) and says so; the checkout is not changed.")
    var package: String?

    @Option(help: "Xcode project (relative to the current directory).")
    var project: String?

    @Option(help: "Xcode workspace (relative to the current directory).")
    var workspace: String?

    @Option(help: "Scheme to build and test. `xcodebuild -list` shows the schemes. For a Swift package it is the name of its one product, or <name>-Package when the package declares no product or several.")
    var scheme: String?

    @Option(help: "Where the tests run, as for xcodebuild -destination: 'platform=macOS', or a simulator as 'id=<UDID>'. Without `=`, which some agents' permission checks hold for approval: macOS, or the simulator's UDID alone. Repeat it to run mutants on several destinations at the same time; the build and the baseline use the first.")
    var destination: [String] = []

    @Option(help: "Run only these tests (repeatable; passed as -only-testing:). Use it to leave out UI test targets.")
    var onlyTesting: [String] = []

    @Option(help: "Do not run these tests (repeatable; passed as -skip-testing:).")
    var skipTesting: [String] = []

    @Option(help: "Test plan to use.")
    var testPlan: String?

    @Option(help: "Run only this configuration of the test plan (repeatable). A plan with several configurations runs the tests once per configuration for every mutant.")
    var onlyTestConfiguration: [String] = []

    @Option(help: "Shell command to run in the work copy before the build (for example 'xcodegen generate'). Files that git ignores are not in the copy; create them here.")
    var prepare: String?

    @Option(parsing: .singleValue, help: "Extra argument for the build (repeatable; write it as --build-arg=-quiet).")
    var buildArg: [String] = []

    @Option(parsing: .singleValue, help: "Extra argument for every test run (repeatable; write it as --test-arg=<argument>).")
    var testArg: [String] = []

    @Flag(help: "Keep the project's \"warnings as errors\" setting. By default the build turns it off, because embedded mutants can produce warnings.")
    var keepWarningsAsErrors = false

    @Option(help: "A SourcePackages directory to copy into the work directory before the first build, so that packages are not fetched again.")
    var packageCache: String?

    @Option(help: "What builds and runs the tests: xcodebuild (the default), or swiftpm for a Swift package: `swift build --build-tests` once, then `swift test --skip-build` per mutant, on this machine (no --scheme, no --destination). On macOS XCTest runs in one process and the tool reads its lines in the log; --parallel (one process per XCTest test) is used on Linux, with --test-arg --parallel or --select-tests reach, and after a run without mutants that did not pass in one process or whose lines could not be read. With swiftpm, --build-arg and --test-arg go to swift build and swift test. --only-testing and --skip-testing become swift test --filter and --skip. --workers runs that many swift test side by side, each from a clone of the build. --select-tests reach records the tests one at a time in the run without mutants. --shared-process runs the shared processes in the xctest agent as for a package under xcodebuild (macOS only). Not yet with --select-tests auto or impact, test plans, --confirm-kills restore or --package-cache.")
    var runner: TestRunner = .xcodebuild
}

/// `run`: the options under the heading "Making it faster" of its help.
struct SpeedOptions: ParsableArguments {
    @Flag(help: "Run many mutants in one test process instead of starting the tests once per mutant. Usually several times faster with the same verdicts: a mutant is judged there only when its tests fail and then pass again without it, and the others are run again in a process of their own. Not used for UI test targets (a warning says so). By default (`--shared-process auto`) shared processes are used when the baseline's times say that they save time for the number of mutants (the run says which it chose, and why); `--shared-process` uses them always, `--shared-process off` never (one test process per mutant).")
    var sharedProcess = false

    /// `--shared-process auto`, rewritten to this by `XCMutate.rewrittenArguments` (ArgumentParser has no flag with an optional value).
    @Flag(name: .customLong("shared-process-auto"), help: .hidden)
    var sharedProcessAuto = false

    /// `--shared-process off`, rewritten to this by `XCMutate.rewrittenArguments`.
    @Flag(name: .customLong("shared-process-off"), help: .hidden)
    var sharedProcessOff = false

    @Option(help: "Which tests each mutant runs: none (all of them, the default), reach (only the suites that execute the mutated code, found in the baseline) auto (tests named after the mutated file, Foo.swift -> FooTests) or impact (the suites that an impact map of an earlier run says ran the files changed since, then as reach; needs --impact-map). Use reach when one run of all tests takes more than a few seconds.")
    var selectTests: TestSelectionMode = .none

    @Option(help: "Number of destinations that run mutants at the same time. Default: the number of --destination options. If it is larger and the first destination is a simulator, the tool creates the missing simulators (\(SimulatorWorkers.namePrefix)<pid>-w<n>) and deletes them at the end.")
    var workers: Int?

    @Flag(help: "Skip mutants that an earlier run with --reuse in the same work directory found Killed, as long as nothing their result rests on has changed. Reused results are marked in the report; a run without the option remains the reference.")
    var reuse = false

    @Flag(name: .customLong("no-stop-at-first-failure"), help: "With --shared-process: run a mutant that runs by itself against all selected tests to the end under xcodebuild. By default such a run goes to the tool's driver and stops at its first failing test, which is enough for Killed.")
    var noStopAtFirstFailure = false

    @Flag(name: .customLong("no-killer-suites-first"), help: "With --select-tests reach: run a mutant that runs by itself against all selected tests against them at once. By default, when tests detected other mutants of its declaration (or it, in the run that --reuse keeps), their suites run first, by themselves, where the baseline's times say that this is likely to save time; a detection there is the result, as for narrowed tests, otherwise the mutant runs against all selected tests.")
    var noKillerSuitesFirst = false

    @Flag(name: .customLong("no-narrow-gate"), help: "With --shared-process and --select-tests reach: make both runs without mutants at the start of a shared process of all selected tests. By default the second runs only the suites that the process's mutants reach.")
    var noNarrowGate = false

    @Flag(name: .customLong("no-direct-launch"), help: "With --shared-process: let xcodebuild start every test process. By default the tool starts the test host itself where that is safe (faster), and falls back to xcodebuild with a warning when the tests do not pass in a host it started.")
    var noDirectLaunch = false

    @Flag(help: "Experimental, without --shared-process: run each mutant that runs all selected tests in a new test process that the tool starts itself, with the mutant on from the start, and stop the run at its first failing test. Before the first such run, the tests must pass without mutants in a process started by the tool, as many as in the baseline. A run that does not end with every test passed or a failing test, with the mutant recorded as active, is made again under xcodebuild. For one simulator destination (optionally with --workers) and one app-hosted unit-test target on an iOS simulator; otherwise a warning says why it was not used.")
    var launchDirectly = false
}

/// `run`: the options under the heading "How verdicts are checked" of its help.
struct VerdictOptions: ParsableArguments {
    @Option(help: "How a failing run is confirmed as the mutant's effect and not that of state an earlier run left behind: auto (the default), all (repeat more failing runs), full (with --select-tests reach, also run every detected mutant against all tests: one more run per detected mutant), restore (as auto, but on an iOS simulator the run without mutants after a failing run is replaced by putting back a copy of the app's containers and the keychain taken before the baseline; it assumes tests that depend on nothing outside the simulator) or none (no confirmation: a failing run counts as it is, which can report mutants as Killed that are not).")
    var confirmKills: KillConfirmation = .auto

    @Flag(inversion: .prefixedNo, help: "With --select-tests reach: run a mutant that passes the tests that reach it once more against all tests before it is reported as Survived (on by default). --no-recheck-survivors skips that run: faster, but a mutant that only a test of another suite would catch is then reported as Survived (marked `narrowedOnly`).")
    var recheckSurvivors: Bool?

    @Flag(help: "With --shared-process: skip the second run of a mutant whose tests passed in a shared process and report it as Survived. Faster, but state left in the process by earlier runs can hide a failure, so some of those Survived are wrong.")
    var trustSharedSurvivors = false

    @Option(help: "A mutant's run may take the baseline's time x this factor + --timeout-constant before it is a Timeout.")
    var timeoutFactor: Double = 3

    @Option(help: "Seconds added to every timeout.")
    var timeoutConstant: Double = 30

    @Option(help: "File of mutants accepted as equivalent (default: <root>/\(AcceptedFile.defaultName)). `\(ToolInfo.name) accept` writes it.")
    var accepted: String?
}

/// `run`: the options under the heading "Reports and CI gates" of its help.
struct ReportOptions: ParsableArguments {
    @Option(help: "Report format (repeatable): text (the default), json, agent, markdown, html, stryker, sarif, codequality, xcode, github, comment. agent, xcode and github print to standard output (text then goes to standard error); the others write a file under <work-dir>/report/ unless --report gives a path.")
    var reporter: [String] = ["text"]

    @Option(help: "Write a report to a path, as <format>:<path> (repeatable; '-' is standard output). Example: --report html:out/mutation.html")
    var report: [String] = []

    @Option(help: "Path of the JSON report. Same as --report json:<path>.")
    var jsonOutput: String?

    @Option(help: "With --select-tests reach: write which suites ran the code of which file (an impact map, JSON) for later runs with --select-tests impact. Meant for a nightly run of whole files on the main branch.")
    var writeImpactMap: String?

    @Option(help: "With --select-tests impact: the impact map of an earlier run (--write-impact-map). The run selects the suites that ran the files changed since the map's commit, and the suites of changed test files; the results hold among those suites.")
    var impactMap: String?

    @Option(help: "Write the progress of the run to this file while it runs, one JSON object per line: phases, a heartbeat when nothing else happens for a minute, each mutant's result with the time left, and the exit code at the end. A program or a coding agent can follow it (docs/reports.md). With --resume the lines are appended.")
    var progressFile: String?

    @Flag(help: "Exit with status 3 if any mutant was not detected (Survived or NotReached; accepted mutants do not count).")
    var failOnSurvived = false

    @Option(help: "Exit with status 4 if the mutation score in percent is below this value.")
    var failUnder: Double?

    @Flag(help: "Stop as soon as the result of the gates (--fail-on-survived, --fail-under, --baseline-report) can no longer change, whatever the mutants still to come give. The report covers what was run and says so; the exit code is the gate's. --resume can go on.")
    var stopWhenGateDecided = false

    @Option(name: [.customLong("baseline-report"), .customLong("baseline")],
help: "JSON report of an earlier run (for example of the main branch). Exit with status 5 if a mutant is undetected now and was not undetected then: \"no new gaps\".")
    var baselineReport: String?

    @Option(help: "Append one line for this run (commit, date, counts, scores; JSON Lines) to this file, and say in the text, Markdown, comment and JSON reports how the score changed since the last comparable run in it (the same paths, operators and --max-mutants; not --since or --only; not cut short). Keep the file between CI runs (a cache or a branch). Gates do not read it.")
    var history: String?
}

/// `run`: the options under the heading "Limits and resuming" of its help.
struct LimitOptions: ParsableArguments {
    @Option(help: "Examine at most this many mutants. With more, a sample is chosen by the stable keys (the same sources give the same sample), and the report says how many were left out.")
    var maxMutants: Int?

    @Option(help: "Stop after this time (90s, 45m, 2h, 1h30m; a bare number is seconds) and report the mutants that have a verdict; the others are listed as not run. --resume continues such a run.")
    var timeLimit: String?

    @Flag(help: "Continue the earlier run in the same work directory: only the mutants without a result are run. Refused if the sources, the options or the tool version changed.")
    var resume = false

    @Option(help: "Run only share k of n of the mutants, as k/n (1/4 … 4/4), for one job of a CI matrix. The share of a mutant depends on its stable key alone, so every machine splits the same sources the same way; the split comes after --only and --max-mutants. `\(ToolInfo.name) merge` combines the JSON reports of the shards and checks the gates; a run with --shard takes no gate.")
    var shard: String?
}

/// `run`: the options under the heading "Work directory and other" of its help.
struct OtherOptions: ParsableArguments {
    @Flag(help: "At the end of the run, move the crash reports that its own test hosts wrote from ~/Library/Logs/DiagnosticReports to the run's logs (deleted with them two runs later). Only hosts that the tool started on a simulator (--shared-process, --launch-directly) can be matched; every other report stays.")
    var removeCrashReports = false

    @Flag(inversion: .prefixedNo, help: "After every verdict, run the tests that reach the Survived once more without mutants, record for each expression mutant that can be evaluated without effects whether its value ever differed from the original one, and tell in the reports whether a Survived needs a new input or a new assertion (on by default; not with --time-limit). Nothing that decides a verdict depends on it. --no-record-infection leaves the comparison out of the build and the run.")
    var recordInfection = true

    @Option(help: "Work directory: the copy of the sources, the build, logs and reports (default: ~/Library/Caches/\(ToolNaming.cacheDirectoryName)/<hash>.noindex, one per repository, shared by its worktrees). `\(ToolInfo.name) clean` removes it.")
    var workDir: String?

    @Option(help: "At the start of the run, remove the default work directories under ~/Library/Caches/\(ToolNaming.cacheDirectoryName) that no run has used for more than this many days (default: \(Run.defaultCleanUnusedAfter); 0: never). Directories in use are kept.")
    var cleanUnusedAfter: Int?

    @Option(help: "What is copied into the work directory: git-root (the whole repository, so that references to files outside --root still resolve) or root (only --root).")
    var copyScope: CopyScope = .gitRoot

    @Option(help: "Config file (default: <root>/\(MutatorConfig.defaultName), or \(ConfigFile.jsonName) of versions up to 0.14). A path ending in .json is read as JSON, any other as YAML.")
    var config: String?

    @Option(help: "Use the run options of this profile of the config file (`profiles.<name>`), on top of its `run` options. Options on the command line win. The keys: \(ConfigFile.runOptionsDocumentation)")
    var profile: String?

    @Option(help: "Turn a mutation operator off (repeatable). Adds to \(MutatorConfig.defaultName).")
    var disableOperator: [String] = []

    @Option(help: "Turn on an operator that is off by default (repeatable). Adds to \(MutatorConfig.defaultName).")
    var enableOperator: [String] = []

    @Option(help: "Never remove or change calls to this function (repeatable; for logging and the like). Adds to \(MutatorConfig.defaultName).")
    var arid: [String] = []

    @Option(help: "Maximum number of mutants embedded in one expression (default: 12, or the config file).")
    var maxSwitchesPerExpression: Int?

    @Option(help: "Maximum number of rebuilds after leaving out mutants that do not compile (a rebuild after a bisection among the mutants of a line is counted by --max-bisect-builds instead).")
    var maxRebuilds: Int = 5

    @Option(help: "Maximum number of builds used to find mutants that do not compile when the compiler does not point at them (counted apart for the bisection among the mutants of a line and for the rest).")
    var maxBisectBuilds: Int = 16

    @Flag(help: "Keep the .xcresult bundle of every mutant's run.")
    var keepResults = false

    @Flag(help: "Do not keep the Mac awake during the run (by default `caffeinate -i` runs for as long as the run).")
    var noCaffeinate = false
}

struct Run: ParsableCommand {
    /// What this invocation was given, with the config file's run options (`XCMutate.parse`).
    @InvocationContext var invocation: Invocation

    /// Days without use after which `run` removes a default work directory.
    static let defaultCleanUnusedAfter = 14

    static let configuration = CommandConfiguration(
        abstract: "Mutate the sources, build once, test each mutant.",
        discussion: """
        Runs mutation testing. The work happens in a copy of the repository (sources, build, logs, reports), \
        so your working tree is never modified. The report lists \
        the mutants that no test detected, each with a stable key for --only and for `\(ToolInfo.name) accept`.

        A Swift package on macOS:
          \(ToolInfo.name) run --package . --scheme <scheme> --destination 'platform=macOS'

        Only the lines changed since a branch (what you want for a pull request):
          \(ToolInfo.name) run --since origin/main --package . --scheme <scheme> \\
            --destination 'platform=macOS'

        An app whose unit tests run on an iOS simulator (boot it first: xcrun simctl boot <UDID>):
          \(ToolInfo.name) run --since origin/main --project App.xcodeproj --scheme App \\
            --destination 'id=<UDID>' --only-testing AppTests --shared-process

        Every option is described in \(Documentation.url)/usage.md

        Which options to use for which task: \(Documentation.url)/recipes.md
        """)

    @OptionGroup(title: "What to mutate") var target: TargetOptions
    var files: [String] { target.files }
    var since: String? { target.since }
    var only: [String] { target.only }
    var retryUnresolved: String? { target.retryUnresolved }
    var exclude: [String] { target.exclude }
    var root: String? { target.root }

    @OptionGroup(title: "How to build and test") var projectOptions: ProjectOptions
    var package: String? { projectOptions.package }
    var project: String? { projectOptions.project }
    var workspace: String? { projectOptions.workspace }
    var scheme: String? { projectOptions.scheme }
    /// The destinations as the run uses them (`ProjectOptions.effectiveDestinations`).
    var destination: [String] { projectOptions.effectiveDestinations }
    var runner: TestRunner { projectOptions.runner }
    var onlyTesting: [String] { projectOptions.onlyTesting }
    var skipTesting: [String] { projectOptions.skipTesting }
    var testPlan: String? { projectOptions.testPlan }
    var onlyTestConfiguration: [String] { projectOptions.onlyTestConfiguration }
    var prepare: String? { projectOptions.prepare }
    var buildArg: [String] { projectOptions.buildArg }
    var testArg: [String] { projectOptions.testArg }
    var keepWarningsAsErrors: Bool { projectOptions.keepWarningsAsErrors }
    var packageCache: String? { projectOptions.packageCache }

    @OptionGroup(title: "Making it faster") var speed: SpeedOptions
    /// Whether `--shared-process`, `--shared-process auto` or `--shared-process off` was given (on the command line or
    /// by the config file).
    var sharedProcessGiven: Bool { speed.sharedProcess || speed.sharedProcessAuto || speed.sharedProcessOff }
    /// The mode of the run. Without one of the options it is `auto`, except where shared processes cannot run at all:
    /// with `--launch-directly` (one process per mutant, started by the tool), and on Linux (they need Xcode's
    /// `xctest` agent).
    var sharedProcessMode: ExecutionPolicy.ProcessSharing { executionPolicy(cwd: URL(fileURLWithPath: "/")).processSharing }
    static var onMacOS: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
    /// What `--history` adds for the platform of `#if`: a run for Linux makes other mutants than one for macOS (the code
    /// that only one of them compiles), so its scores are a series of their own. The series of the other platforms keep
    /// the targets they had.
    static func historyPlatform(_ platform: TargetPlatform?) -> [String] {
        platform?.os == "Linux" ? ["platform Linux"] : []
    }

    /// The platforms for which `--runner swiftpm` evaluates `#if`, given as its `--destination`. The tests run on this
    /// machine: on a Mac only macOS, whose branches are the ones compiled. On Linux macOS too, the default, so that a
    /// run there makes the mutants of a run on macOS, key for key, or Linux, whose branches are the ones compiled there.
    static func swiftPMPlatforms(onMacOS: Bool) -> [TargetPlatform] {
        onMacOS ? [TargetPlatform(os: "macOS")] : [TargetPlatform(os: "macOS"), TargetPlatform(os: "Linux")]
    }
    /// The process sharing given on the command line or by the config file; nil when none was.
    var requestedSharing: ExecutionPolicy.ProcessSharing? {
        if speed.sharedProcessOff { return .off }
        if speed.sharedProcessAuto { return .auto }
        if speed.sharedProcess { return .on }
        return nil
    }
    /// The options of process sharing and test selection, after the config file, the profile and the command line,
    /// as the run reads them (`ExecutionPolicy`; `validate()` has checked them).
    func executionPolicy(cwd: URL) -> ExecutionPolicy {
        let selection: ExecutionPolicy.TestSelection = switch selectTests {
        case .none: .none
        case .auto: .auto
        case .reach: .reach
        // `validate()` requires --impact-map with impact
        case .impact: .impact(map: URL(fileURLWithPath: reports.impactMap ?? "", relativeTo: cwd).standardizedFileURL)
        }
        return ExecutionPolicy.commandLine(processSharing: requestedSharing, testSelection: selection, launchDirectly: speed.launchDirectly,
                                           noDirectLaunch: noDirectLaunch, trustSharedSurvivors: trustSharedSurvivors,
                                           recheckSurvivors: recheckSurvivors, onMacOS: Self.onMacOS)
    }
    /// Shared processes may be used: `--shared-process`, or `auto` (which decides later whether they are used).
    var sharedProcess: Bool { sharedProcessMode != .off }
    var selectTests: TestSelectionMode { speed.selectTests }
    var workers: Int? { speed.workers }
    var reuse: Bool { speed.reuse }
    var noDirectLaunch: Bool { speed.noDirectLaunch }

    @OptionGroup(title: "How verdicts are checked") var verdicts: VerdictOptions
    var confirmKills: KillConfirmation { verdicts.confirmKills }
    var recheckSurvivors: Bool? { verdicts.recheckSurvivors }
    var trustSharedSurvivors: Bool { verdicts.trustSharedSurvivors }
    var timeoutFactor: Double { verdicts.timeoutFactor }
    var timeoutConstant: Double { verdicts.timeoutConstant }
    var accepted: String? { verdicts.accepted }

    @OptionGroup(title: "Reports and CI gates") var reports: ReportOptions
    var reporter: [String] { reports.reporter }
    var report: [String] { reports.report }
    var jsonOutput: String? { reports.jsonOutput }
    var failOnSurvived: Bool { reports.failOnSurvived }
    var failUnder: Double? { reports.failUnder }
    var baselineReport: String? { reports.baselineReport }

    @OptionGroup(title: "Limits and resuming") var limits: LimitOptions
    var maxMutants: Int? { limits.maxMutants }
    var timeLimit: String? { limits.timeLimit }
    var resume: Bool { limits.resume }
    var shard: (index: Int, count: Int)? { limits.shard.flatMap(ShardAssignment.parse) }

    @OptionGroup(title: "Work directory and other") var other: OtherOptions
    var workDir: String? { other.workDir }
    var cleanUnusedAfter: Int? { other.cleanUnusedAfter }
    var copyScope: CopyScope { other.copyScope }
    var config: String? { other.config }
    var disableOperator: [String] { other.disableOperator }
    var enableOperator: [String] { other.enableOperator }
    var arid: [String] { other.arid }
    var maxSwitchesPerExpression: Int? { other.maxSwitchesPerExpression }
    var maxRebuilds: Int { other.maxRebuilds }
    var maxBisectBuilds: Int { other.maxBisectBuilds }
    var keepResults: Bool { other.keepResults }
    var noCaffeinate: Bool { other.noCaffeinate }

    /// Why a run stops when its config file asks for a base (`since: null`) and the command line names neither
    /// `--since` nor what else chooses the mutants (files, `--only`, `--retry-unresolved`); nil when it may go on.
    static func missingBase(since: String?, files: [String], only: [String], retryUnresolved: String?, expansion: RunProfile.Expansion) -> String? {
        guard since == nil, files.isEmpty, only.isEmpty, retryUnresolved == nil else { return nil }
        return RunProfile.requiredBaseMessage(expansion, command: "run")
    }

    func validate() throws {
        if [project, workspace, package].compactMap({ $0 }).count != 1 {
            throw ValidationError("Say what to build with exactly one of --package, --project or --workspace. For a Swift package in the current directory: \(ToolInfo.name) run --package . --scheme <scheme> --destination 'platform=macOS'")
        }
        if let unknown = projectOptions.destination.first(where: { SimulatorCheck.expandingShorthand($0) == nil }) {
            throw ValidationError(SimulatorCheck.unknownShorthand(unknown))
        }
        if runner == .swiftpm {
            guard package != nil else { throw ValidationError("--runner swiftpm needs --package <directory of the Swift package>.") }
            guard destination.count == 1, let platform = SimulatorCheck.platform(forDestination: destination[0], interruptedBy: nil),
                  Self.swiftPMPlatforms(onMacOS: Self.onMacOS).contains(platform) else {
                throw ValidationError(Self.onMacOS
                    ? "--runner swiftpm runs the tests on this Mac: leave out --destination, or give 'platform=macOS'."
                    : "--runner swiftpm runs the tests on this machine: leave out --destination, or give 'platform=macOS' (the same, the default: `#if` is evaluated for macOS, so that the mutants are those of a run on macOS) or 'platform=Linux' (`#if` is evaluated for Linux: the branches that Linux compiles get the mutants).")
            }
            var unsupported: [String] = []
            #if !os(macOS)
            // The shared processes run in the xctest agent of Xcode
            if sharedProcessGiven, sharedProcess { unsupported.append("--shared-process (macOS only)") }
            // XCTest on Linux writes the lines that start and end a test to standard output, which the record of the
            // tests that reach a switch does not hold: the switches would be attributed to the wrong tests
            if selectTests == .reach { unsupported.append("--select-tests reach (macOS only)") }
            #endif
            if selectTests != .none, selectTests != .reach { unsupported.append("--select-tests \(selectTests.rawValue)") }
            if testPlan != nil || !onlyTestConfiguration.isEmpty { unsupported.append("--test-plan / --only-test-configuration") }
            if confirmKills == .restore { unsupported.append("--confirm-kills restore") }
            if packageCache != nil { unsupported.append("--package-cache") }
            if !unsupported.isEmpty { throw ValidationError("--runner swiftpm does not support \(unsupported.joined(separator: ", ")) yet.") }
        }
        if package != nil, scheme == nil, runner == .xcodebuild { throw ValidationError("--package needs --scheme (the name of the package's one product, or <name>-Package when the package declares no product or several; `xcodebuild -list` in the package directory shows the schemes).") }
        if package == nil, scheme == nil { throw ValidationError("--project and --workspace need --scheme (`xcodebuild -list -project <project>` shows the schemes).") }
        if destination.isEmpty { throw ValidationError("Say where the tests run with --destination: 'platform=macOS', or a booted simulator as 'id=<UDID>' (xcrun simctl list devices shows them).") }
        if let workers, workers < 1 { throw ValidationError("--workers takes a number of 1 or more.") }
        if let workers, workers < destination.count { throw ValidationError("--workers (\(workers)) is smaller than the number of --destination options (\(destination.count)).") }
        if speed.sharedProcessOff, speed.sharedProcess || speed.sharedProcessAuto {
            throw ValidationError("Give one of --shared-process, --shared-process auto and --shared-process off.")
        }
        let notOff = speed.launchDirectly && !sharedProcessGiven ? "shared processes, which --launch-directly leaves out" : "shared processes (not --shared-process off)"
        if trustSharedSurvivors, !sharedProcess { throw ValidationError("--trust-shared-survivors needs \(notOff).") }
        if noDirectLaunch, !sharedProcess { throw ValidationError("--no-direct-launch needs \(notOff).") }
        if speed.launchDirectly, sharedProcess { throw ValidationError("--launch-directly is for runs without shared processes (shared processes start the test host themselves already): leave out --shared-process, or give --shared-process off.") }
        if speed.launchDirectly, runner != .xcodebuild { throw ValidationError("--launch-directly needs xcodebuild as the runner.") }
        if speed.noStopAtFirstFailure, !sharedProcess { throw ValidationError("--no-stop-at-first-failure needs \(notOff).") }
        if speed.noKillerSuitesFirst, !selectTests.narrowsByReach { throw ValidationError("--no-killer-suites-first needs --select-tests reach.") }
        if speed.noNarrowGate, !sharedProcess || !selectTests.narrowsByReach { throw ValidationError("--no-narrow-gate needs \(notOff) and --select-tests reach.") }
        if let recheckSurvivors, !selectTests.narrowsByReach { throw ValidationError("--\(recheckSurvivors ? "" : "no-")recheck-survivors needs --select-tests reach.") }
        _ = try reportOutputs(workURL: URL(fileURLWithPath: "/"), cwd: URL(fileURLWithPath: "/"))
        if selectTests == .impact, reports.impactMap == nil { throw ValidationError("--select-tests impact needs --impact-map <file> (written by an earlier run with --write-impact-map).") }
        if reports.impactMap != nil, selectTests != .impact { throw ValidationError("--impact-map needs --select-tests impact.") }
        if selectTests == .impact, !onlyTesting.isEmpty { throw ValidationError("--select-tests impact chooses the tests itself; leave out --only-testing (use --skip-testing to leave tests out).") }
        if reports.writeImpactMap != nil, selectTests != .reach { throw ValidationError("--write-impact-map needs --select-tests reach (the per-test record of the baseline).") }
        if reports.stopWhenGateDecided, !failOnSurvived, failUnder == nil, reports.baselineReport == nil {
            throw ValidationError("--stop-when-gate-decided needs a gate: --fail-on-survived, --fail-under or --baseline-report.")
        }
        if let failUnder, !(0...100).contains(failUnder) { throw ValidationError("--fail-under takes a percentage between 0 and 100.") }
        if let maxMutants, maxMutants < 1 { throw ValidationError("--max-mutants takes a number of 1 or more.") }
        if let text = limits.shard {
            guard ShardAssignment.parse(text) != nil else { throw ValidationError("--shard takes k/n with 1 <= k <= n (for example 2/4), got \(text).") }
            // The gate of one shard says nothing about the run: it is checked over all shards by merge
            if failOnSurvived || failUnder != nil || baselineReport != nil || reports.stopWhenGateDecided {
                throw ValidationError("--shard takes no gate (--fail-on-survived, --fail-under, --baseline-report, --stop-when-gate-decided; also from a profile of the config file): one shard's score says nothing about the run. Give the gates to `\(ToolInfo.name) merge`, which combines the reports of all shards.")
            }
        }
        if retryUnresolved != nil {
            // The gaps of the earlier report are the selection: another selection would mix them with mutants that
            // were never gaps, or leave some of them out without saying so
            let conflicting = [files.isEmpty ? nil : "file arguments", since.map { _ in "--since" }, only.isEmpty ? nil : "--only",
                               maxMutants.map { _ in "--max-mutants" }, limits.shard.map { _ in "--shard" }].compactMap { $0 }
            if !conflicting.isEmpty {
                throw ValidationError("--retry-unresolved chooses the mutants itself (the gaps of the earlier report); leave out \(conflicting.joined(separator: ", ")) (on the command line or in the profile; `since`, `maxMutants` and `failUnder` of the config file's common `run` options, and `stopWhenGateDecided` also of a profile, are left out by themselves).")
            }
        }
        if let days = cleanUnusedAfter, days < 0 { throw ValidationError("--clean-unused-after takes a number of days, 0 or more (0: never remove).") }
        if let timeLimit, TimeLimit.parse(timeLimit) == nil { throw ValidationError("--time-limit takes a duration such as 90s, 45m, 2h or 1h30m (a bare number is seconds), got \(timeLimit).") }
    }

    /// Mistakes in what the user wrote (an operator name that does not exist) are usage errors: exit status 64, not 1.
    static func usage<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as MutatorConfig.ConfigError {
            throw ValidationError(error.description)
        }
    }

    static let formats = ["text", "json", "agent", "xcode", "github", "markdown", "html", "stryker", "comment", "sarif", "codequality"]
    static let defaultFileNames = ["json": "mutation.json", "markdown": "mutation.md", "html": "mutation.html", "stryker": "mutation-stryker.json", "comment": "mutation-comment.md", "sarif": "mutation.sarif", "codequality": "mutation-codequality.json"]

    /// Which format goes where. A nil path means standard output (text goes to standard error when another format uses standard output).
    func reportOutputs(workURL: URL, cwd: URL) throws -> [(format: String, path: URL?)] {
        try Self.reportOutputs(reporter: reporter, report: report, jsonOutput: jsonOutput, workURL: workURL, cwd: cwd)
    }

    static func reportOutputs(reporter: [String], report: [String], jsonOutput: String?, workURL: URL, cwd: URL) throws -> [(format: String, path: URL?)] {
        try reportDestinations(reporter: reporter, report: report, jsonOutput: jsonOutput, workURL: workURL, cwd: cwd).map { ($0.format, $0.path) }
    }

    /// A report and where it goes, with the option that sent it there (`--report json`, `--json-output`, or
    /// `--reporter json` for the default path under the work directory).
    struct ReportDestination {
        var format: String
        var path: URL?
        var option: String
        /// At its default path under the work directory (`report/<name>`): only `--reporter` puts a file there (a
        /// format of `--reporter` without a file has no path).
        var byDefault: Bool { option.hasPrefix("--reporter ") }
    }

    static func reportDestinations(reporter: [String], report: [String], jsonOutput: String?, workURL: URL, cwd: URL) throws -> [ReportDestination] {
        var outputs: [ReportDestination] = []
        for name in reporter {
            guard Self.formats.contains(name) else { throw ValidationError("Unknown reporter: \(name) (known: \(Self.formats.joined(separator: ", ")))") }
            if name == "json", let jsonOutput {
                outputs.append(.init(format: name, path: URL(fileURLWithPath: jsonOutput, relativeTo: cwd), option: "--json-output"))
            } else if let file = Self.defaultFileNames[name] {
                outputs.append(.init(format: name, path: workURL.appendingPathComponent("report").appendingPathComponent(file), option: "--reporter \(name)"))
            } else {
                outputs.append(.init(format: name, path: nil, option: "--reporter \(name)"))
            }
        }
        for spec in report {
            guard let colon = spec.firstIndex(of: ":") else { throw ValidationError("--report takes <format>:<path>, got \(spec)") }
            let name = String(spec[..<colon])
            let path = String(spec[spec.index(after: colon)...])
            guard Self.formats.contains(name) else { throw ValidationError("Unknown report format: \(name) (known: \(Self.formats.joined(separator: ", ")))") }
            guard !path.isEmpty else { throw ValidationError("--report \(spec): the path is empty") }
            outputs.append(.init(format: name, path: path == "-" ? nil : URL(fileURLWithPath: path, relativeTo: cwd), option: "--report \(name)"))
        }
        if let jsonOutput, !outputs.contains(where: { $0.format == "json" }) {
            outputs.append(.init(format: "json", path: URL(fileURLWithPath: jsonOutput, relativeTo: cwd), option: "--json-output"))
        }
        let onStdout = outputs.filter { $0.path == nil && $0.format != "text" }.map(\.format)
        if onStdout.count > 1 {
            throw ValidationError("Only one of \(onStdout.joined(separator: ", ")) can go to stdout; give the others a path with --report <format>:<path>.")
        }
        return outputs
    }

    /// Refuses two uses of one file (`FileUses`): with `rootURL`, also the config file and the accepted file at their
    /// default paths; with `workURL`, also the reports at theirs. A given `--work-dir` counts without `workURL`.
    /// With `involving`, only the conflicts of the use with that role.
    func checkFileUses(rootURL: URL?, workURL: URL? = nil, involving role: String? = nil) throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let work = workURL ?? workDir.map { URL(fileURLWithPath: Paths.canonical(URL(fileURLWithPath: $0, relativeTo: cwd))) }
        if let problem = FileUses.conflict(among: try fileUses(cwd: cwd, rootURL: rootURL, workURL: work), involving: role) {
            throw ValidationError(problem)
        }
    }

    /// The work directory that the run will use is chosen only after the progress file is opened (choosing it takes
    /// its lock). A progress file at a report's default path in any of the tool's work directories would empty the
    /// report of an earlier run there, which may be this run's: refused before it is opened.
    func checkProgressFileAgainstDefaultReports(cwd: URL, cacheRoot: URL = WorkDirectoryInfo.cacheRoot) throws {
        guard let progressFile = reports.progressFile, workDir == nil,
              let progress = FileUses.identity(of: URL(fileURLWithPath: progressFile, relativeTo: cwd)) else { return }
        // The work directory that would hold it as `report/<name>`, and for an existing file (which a hard link may
        // join to a report anywhere) every default work directory too; compared as the files are (case, hard links)
        var candidates = [URL(fileURLWithPath: progress.canonical).deletingLastPathComponent().deletingLastPathComponent()]
        if progress.inode != nil {
            candidates += ((try? FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        }
        for work in candidates where WorkDirectoryInfo.read(work)?.tool == ToolInfo.name {
            let destinations = try Self.reportDestinations(reporter: reporter, report: report, jsonOutput: jsonOutput, workURL: work, cwd: cwd)
            if let same = destinations.first(where: { destination in
                guard destination.byDefault, let path = destination.path, let report = FileUses.identity(of: path) else { return false }
                return report.isSame(as: progress)
            }) {
                throw ValidationError("--progress-file and the \(same.format) report of \(same.option) (from default) may name the same file (\(progress.canonical)), the default path of that report in a work directory of \(ToolInfo.name): only one of them would be left; give one of them another path")
            }
        }
    }

    func run() throws {
        // Before the progress file is opened (and emptied): it must not be a file that the run reads, nor share one
        // with another output (#477). The reports at their default paths are checked once the work directory is chosen
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let rootURL = RunSelection.root(given: root, cwd: cwd)
        try checkFileUses(rootURL: rootURL, involving: "--progress-file")
        try checkProgressFileAgainstDefaultReports(cwd: cwd)
        // The progress of this command alone (#479). Its file is written from the start: a run that stops early, or
        // while the reports are written, ends it with its exit code too
        let recorder = ProgressRecorder()
        if let progressFile = reports.progressFile {
            let url = URL(fileURLWithPath: progressFile, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            do {
                try recorder.open(url, append: resume)
            } catch {
                throw ValidationError("--progress-file: cannot write \(url.path): \(error.localizedDescription)")
            }
        }
        try recorder.recording(exit: Self.progressExit) {
            // The other conflicts once the progress file is open, which then ends with their exit code (64)
            try checkFileUses(rootURL: rootURL)
            try runAndReport(progress: recorder)
        }
    }

    /// The exit code and message of `runEnd` for what the command threw.
    static func progressExit(_ error: Error) -> (code: Int32, message: String?) {
        switch error {
        case let exit as ExitCode: (exit.rawValue, nil)
        case let error as ValidationError: (64, error.message)
        default: (1, "\(error)")
        }
    }

    func runAndReport(progress recorder: ProgressRecorder) throws {
        // The stop of the one run that this command starts: the signal handler, the session and what follows the run
        // read it (#383)
        let stop = RunStop()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let rootURL = RunSelection.root(given: root, cwd: cwd)
        guard FileManager.default.fileExists(atPath: rootURL.path) else { throw ValidationError("--root \(rootURL.path) does not exist") }
        let rootPaths = RunSelection.RootPaths(root: rootURL, cwd: cwd)
        /// - Parameter mustExist: false for what `--prepare` may create in the work copy (a generated `.xcodeproj`).
        func relativeToRoot(_ path: String, mustExist: Bool = true) throws -> String {
            try rootPaths.relative(path, mustExist: mustExist)
        }
        /// Prints the notes of the selection and records their warnings in the report.
        func note(_ notes: [RunSelection.Note], into warnings: inout [RunWarning]) {
            for note in notes {
                warn(note.message)
                if let warning = note.warning { warnings.append(warning) }
            }
        }

        let configURL = try configFile(given: config, root: rootURL, cwd: cwd)
        let mutatorConfig = try loadConfig(configURL)
        var initialWarnings = (mutatorConfig.loadWarnings + invocation.expansion.warnings).map { RunWarning(kind: "config", message: $0) }
        if let summary = RunProfile.summary(of: invocation.expansion) {
            FileHandle.standardError.write(Data("\(ToolInfo.name): \(summary)\n".utf8))
        }
        var excluded = RunReport.Excluded()

        // --retry-unresolved: the gaps of the earlier report, read before anything else is done
        var retrySource: RetryUnresolved.Source?
        if let retryUnresolved {
            let url = URL(fileURLWithPath: retryUnresolved, relativeTo: cwd)
            guard let data = FileManager.default.contents(atPath: url.path) else { throw ValidationError("--retry-unresolved: cannot read \(url.path)") }
            do {
                retrySource = try RetryUnresolved.read(data)
            } catch {
                throw ValidationError("--retry-unresolved \(url.path): \(error)")
            }
        }

        // --only: the file of every key is checked as the files of a report's keys are, before anything is read or
        // written (the keys are typed, or built by a script or an agent from a report or a comment)
        for key in only {
            if let problem = RetryUnresolved.keyProblem(key, command: "--only") { throw ValidationError(problem) }
        }
        // The file of a key as the tool writes it: the mutants are made under that path, and their keys must match
        let onlyKeys = only.map(RetryUnresolved.normalizedKey)

        var changed: [String: [ClosedRange<Int>]]?
        if let since {
            let found = try RunSelection.changedLines(since: since, paths: rootPaths)
            note(found.notes, into: &initialWarnings)
            changed = found.lines
        }

        var targetFiles = try files.map { try relativeToRoot($0) }
        let namedPaths = targetFiles.sorted()
        /// --retry-unresolved: why a gap's file is not mutated now
        var retryExcluded: [String: String] = [:]
        if targetFiles.isEmpty, !only.isEmpty {
            // The keys passed to --only start with the file path, so only those files are targeted (skipping analysis
            // of all files), as the files of a report's gaps are: one spelling each, and not through a symbolic link
            let fromKeys = RetryUnresolved.keyFiles(Set(onlyKeys.map(RetryUnresolved.file(ofKey:))), under: rootURL)
            if let both = fromKeys.oneFile {
                throw ValidationError("--only: the keys name one file as \(both.joined(separator: " and ")); give each file's keys with one spelling of its path")
            }
            for (file, why) in fromKeys.notMutated.sorted(by: { $0.key < $1.key }) {
                let message = "--only: \(file) is not mutated (\(why)); its keys name no mutant in this run"
                warn(message)
                initialWarnings.append(RunWarning(kind: "onlyFileNotMutated", message: message, file: file))
            }
            targetFiles = fromKeys.mutated.sorted()
        }
        // --package with a subdirectory and no --root: the default targets are the files of that package only. The root
        // (and with it the keys, the accepted file, the config file and the work directory) stays the git top level
        let packageDirectory = try rootPaths.packageDirectory(package: package, rootGiven: root != nil, filesGiven: !files.isEmpty, onlyGiven: !only.isEmpty)
        if let retrySource {
            // The files of the gaps, mutated as named files (as with --only): the earlier run mutated them, by its
            // own selection or because it was given them. Two things of this run's configuration leave a file out, and
            // its gaps then have no current match with that reason: an `exclude` pattern that matches it now (after
            // an earlier run of the whole project or of changed lines, which go by the patterns), and a --package
            // directory that it is outside of (it would not be built)
            // (A path that is not a file, a directory say, has no current match: it does not exist as a file)
            // Through a symbolic link, not a regular file (a pipe would block the run) or not UTF-8 text: not
            // mutated, no current match (`RetryUnresolved.keyFiles`, as for --only)
            let fromGaps = RetryUnresolved.keyFiles(Set(retrySource.gaps.map(\.file)), under: rootURL)
            retryExcluded = fromGaps.notMutated
            var gapFiles = fromGaps.mutated
            if let both = fromGaps.oneFile {
                throw ValidationError("--retry-unresolved \(retryUnresolved): the report names one file as \(both.joined(separator: " and ")); a report of one run names each file one way")
            }
            if let packageDirectory {
                for file in gapFiles where !file.hasPrefix(packageDirectory + "/") {
                    retryExcluded[file] = "outside --package \(packageDirectory), which this run builds"
                }
                gapFiles = gapFiles.filter { retryExcluded[$0] == nil }
            }
            if !retrySource.namedFiles, !gapFiles.isEmpty {
                // Outside a git repository there is no list of files to match the patterns against: the files are
                // mutated, as with --only. Any other failure of git stops the run, as it does for the default selection
                var selection = FileSelector.Selection(included: gapFiles.sorted(), excluded: [])
                do {
                    selection = try WorkCopyFiles.select(root: rootURL, patterns: (mutatorConfig.exclude ?? []) + exclude)
                } catch {
                    guard (try? GitDiff.git(["-C", rootURL.path, "rev-parse", "--is-inside-work-tree"])) == nil else { throw error }
                }
                for file in selection.excluded where file.reason == "config-exclude" && gapFiles.contains(file.file) {
                    retryExcluded[file.file] = "the pattern \(file.detail ?? "") of `exclude`"
                }
                gapFiles = gapFiles.filter { retryExcluded[$0] == nil }
            }
            targetFiles = gapFiles.sorted()
        }
        // With --only the keys choose the files: none of them a file that is mutated leaves no file (and the run
        // stops, as no key names a mutant), not the default selection, which would take a file left out above
        if targetFiles.isEmpty, retrySource == nil, only.isEmpty {
            // Default targets: the Swift files tracked by git (plus untracked ones that are not ignored), minus tests, generated code and the like.
            // Excluded files are not silently dropped but listed in the report. Those excluded although they are in the diff produce a warning
            let selection = try RunSelection.defaultFiles(root: rootURL, patterns: (mutatorConfig.exclude ?? []) + exclude,
                                                          packageDirectory: packageDirectory, changed: changed)
            targetFiles = selection.files
            excluded = selection.excluded
            note(selection.notes, into: &initialWarnings)
        }
        if let changed, let since {
            let narrowed = RunSelection.changedFiles(targetFiles, changed: changed, since: since, filesGiven: !files.isEmpty,
                                                     root: rootURL, packageDirectory: packageDirectory)
            targetFiles = narrowed.files
            note(narrowed.notes, into: &initialWarnings)
        }

        // One spelling of the path whether or not the directory exists yet: `standardizedFileURL` turns
        // `/private/tmp/x` into `/tmp/x` only when `x` exists, so the first run and a `--resume` after it would see
        // two paths, and the paths are part of what `--resume` compares
        // The default directory is chosen by taking its lock: the first of the repository's directories that no
        // other run holds. The lock is handed to the session, so no run can take it in between
        var workChoice: WorkDirectoryInfo.Choice?
        // The lock of the work directory is held until the reports under it are written, and released once however the
        // command ends: no `clean` and no other run can take the directory while a report is still going into it (#650)
        var workLock: WorkDirectoryLock?
        defer { workLock?.release() }
        let workURL: URL
        if let workDir {
            workURL = URL(fileURLWithPath: Paths.canonical(URL(fileURLWithPath: workDir, relativeTo: cwd)))
        } else {
            do {
                let choice = try WorkDirectoryInfo.choose(forRoot: rootURL, resume: resume)
                workChoice = choice
                workLock = choice.lock
                workURL = choice.directory
                // Written now, so that a run that stops before the session starts leaves a directory that is known as
                // the tool's (with its time of use) and is removed when unused like any other
                WorkDirectoryInfo.write(to: workURL, root: rootURL, repository: choice.identity.repository, interruptedBy: nil)
                for note in choice.notes { FileHandle.standardError.write(Data("\(ToolInfo.name): note: \(note)\n".utf8)) }
            } catch let error as WorkDirectoryInfo.AllInUse {
                FileHandle.standardError.write(Data("\(ToolInfo.name): stopped: [work-dir] \(error)\n".utf8))
                recorder.exitReason = "stopped: [work-dir] \(error)"
                throw ExitCode(ExitCodes.infrastructure)
            } catch let error as WorkDirectoryInfo.NothingToResume {
                FileHandle.standardError.write(Data("\(ToolInfo.name): stopped: [resume] \(error)\n".utf8))
                recorder.exitReason = "stopped: [resume] \(error)"
                throw ExitCode(ExitCodes.infrastructure)
            } catch let error as WorkDirectoryInfo.ResumeTargetInUse {
                FileHandle.standardError.write(Data("\(ToolInfo.name): stopped: [resume] \(error)\n".utf8))
                recorder.exitReason = "stopped: [resume] \(error)"
                throw ExitCode(ExitCodes.infrastructure)
            }
        }
        // The reports at their default paths, as soon as the work directory is known, before old work directories are
        // removed or anything is built: the report of a recheck must not replace the report it rechecks (its gaps
        // without a result would be lost), nor any other input or output
        try checkFileUses(rootURL: rootURL, workURL: workURL)
        let removeAfter = cleanUnusedAfter ?? Self.defaultCleanUnusedAfter
        for removed in WorkDirectoryInfo.removeUnused(olderThanDays: removeAfter, keeping: [workURL]) {
            let root = removed.entry.info.map { "root \($0.root)" } ?? "root unknown"
            FileHandle.standardError.write(Data("\(ToolInfo.name): removed the work directory \(removed.entry.url.path) (\(root), \(WorkDirectoryInfo.formatSize(removed.entry.sizeBytes))): not used for \(removed.unusedDays) days (--clean-unused-after \(removeAfter); 0 turns this off)\n".utf8))
        }
        // One line at the end, also after a failure: where the gigabytes are and how to remove them
        defer {
            // Only a directory that is the tool's (a --work-dir that was refused is someone else's)
            if WorkDirectoryInfo.read(workURL)?.tool == ToolInfo.name {
                let command = workDir != nil ? "\(ToolInfo.name) clean --work-dir \(workURL.path)"
                    : root != nil ? "\(ToolInfo.name) clean --root \(rootURL.path)" : "\(ToolInfo.name) clean"
                let automatic = workDir == nil && removeAfter > 0 ? ", or a run after \(removeAfter) days without use" : ""
                // A few seconds at most. After Ctrl-C it is not measured (the user wants the run to end); after
                // --time-limit or a decided gate it is, and a second Ctrl-C still ends the process
                let byUser = stop.reason == .interrupted
                let size = byUser ? nil : WorkDirectoryInfo.size(of: workURL, timeout: 5, interruptedBy: nil)
                FileHandle.standardError.write(Data("\(ToolInfo.name): work directory \(workURL.path): \(WorkDirectoryInfo.formatSize(size)), kept for the next run (`\(command)` removes it\(automatic))\n".utf8))
            }
        }
        let outputs = try reportOutputs(workURL: workURL, cwd: cwd)
        var copyRoot: URL?
        if copyScope == .gitRoot,
           let top = try? GitDiff.git(["-C", rootURL.path, "rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            copyRoot = URL(fileURLWithPath: top).standardizedFileURL
        }
        let layout = RunLayout(root: rootURL, copyRoot: copyRoot, workDirectory: workURL)
        var container: [String] = []
        var workingDirectory: String?
        if let project {
            container = ["-project", layout.rootInCopy.appendingPathComponent(try relativeToRoot(project, mustExist: false)).path]
        } else if let workspace {
            container = ["-workspace", layout.rootInCopy.appendingPathComponent(try relativeToRoot(workspace, mustExist: false)).path]
        } else if let package {
            let relative = try relativeToRoot(package)
            workingDirectory = relative.isEmpty ? layout.rootInCopy.path : layout.rootInCopy.appendingPathComponent(relative).path
        }

        var xcode = XcodeOptions(
            container: container, scheme: scheme, destination: destination[0], testPlan: testPlan,
            extraBuildArguments: buildArg,
            extraTestArguments: testArg + onlyTestConfiguration.flatMap { ["-only-test-configuration", $0] },
            onlyTesting: onlyTesting, skipTesting: skipTesting,
            buildSettings: keepWarningsAsErrors ? [] : ["SWIFT_TREAT_WARNINGS_AS_ERRORS=NO", "GCC_TREAT_WARNINGS_AS_ERRORS=NO"],
            workingDirectory: workingDirectory)
        xcode.runner = runner
        var config = RunConfiguration(
            root: rootURL, files: targetFiles, changedLines: changed, onlyKeys: retrySource.map { $0.gaps.map(\.key) } ?? onlyKeys, xcode: xcode,
            prepareCommand: prepare, workDirectory: workURL,
            timeoutFactor: timeoutFactor, timeoutConstant: timeoutConstant, maxRebuilds: maxRebuilds,
            keepResultBundles: keepResults,
            generatorOptions: try Self.usage { try mutatorConfig.generatorOptions(extraArid: arid, extraDisabled: disableOperator, maxSwitches: maxSwitchesPerExpression, extraEnabled: enableOperator) })

        // Branches of `#if os(…)` that are not compiled for the destination hold no code that a test of this run can reach
        config.generatorOptions.targetPlatform = projectOptions.conditionalCompilationPlatform().platform
        OperatorDeclarationSources.apply(to: &config.generatorOptions, root: rootURL,
                                         extraFiles: targetFiles.map { rootURL.appendingPathComponent($0).path })
        config.apply(executionPolicy(cwd: cwd))
        config.writeImpactMap = reports.writeImpactMap.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }
        config.maxBisectBuilds = maxBisectBuilds
        config.packageCache = packageCache.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }
        let acceptedURL = accepted.map { URL(fileURLWithPath: $0, relativeTo: cwd) } ?? rootURL.appendingPathComponent(AcceptedFile.defaultName)
        config.accepted = try AcceptedFile.load(acceptedURL)
        config.copyRoot = layout.copyRoot
        config.configFile = configURL
        config.progressFile = reports.progressFile.map { FileUses.written(URL(fileURLWithPath: $0, relativeTo: cwd)) }
        config.resume = resume
        config.giveUpUnfinished = workChoice?.ownUnfinishedElsewhere ?? []
        config.settings = RunProfile.settings(of: invocation.expansion)
        config.selectTestsGiven = invocation.typed.prefix { $0 != "--" }.contains { $0 == "--select-tests" || $0.hasPrefix("--select-tests=") }
        config.reproduction = reproduction(cwd: cwd, rootURL: rootURL)
        config.narrowGate = !speed.noNarrowGate
        config.stopAtFirstFailure = !speed.noStopAtFirstFailure
        config.killerSuitesFirst = !speed.noKillerSuitesFirst
        config.removeCrashReports = other.removeCrashReports
        config.recordInfection = other.recordInfection
        config.reuse = reuse
        config.confirmKills = confirmKills
        config.filesWereGiven = !files.isEmpty
        config.maxMutants = maxMutants
        config.shard = shard
        config.timeLimit = timeLimit.flatMap(TimeLimit.parse)
        config.timeLimitText = timeLimit
        config.additionalDestinations = Array(destination.dropFirst())
        config.workers = workers ?? destination.count
        config.initialWarnings = initialWarnings
        config.excluded = excluded
        config.retryingGaps = retrySource != nil
        let historyURL = reports.history.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }
        config.historyPaths = Set(historyURL.map { [$0.path, Paths.canonical($0)] } ?? [])
        config.reportPaths = Set(outputs.compactMap { $0.path }.flatMap { [$0.standardizedFileURL.path, Paths.canonical($0)] })
        config.fingerprintParts = ["since=\(since ?? "")", "files=\(targetFiles.joined(separator: ","))", "maxRebuilds=\(maxRebuilds)", "maxBisectBuilds=\(maxBisectBuilds)", "shard=\(limits.shard ?? "")"]

        let (gate, earlierCommit) = try Self.gate(failUnder: failUnder, failOnSurvived: failOnSurvived, baselineReport: baselineReport, cwd: cwd)

        if reports.stopWhenGateDecided { config.stopWhenGateDecided = gate }
        // --shared-process auto counts the detections that the earlier report expects (#539)
        if let baselineReport, let data = FileManager.default.contents(atPath: URL(fileURLWithPath: baselineReport, relativeTo: cwd).path) {
            config.earlierVerdicts = SharedProcessChoice.EarlierVerdicts.read(data, source: baselineReport)
        }
        InterruptHandler.install(routingTo: stop)
        if !noCaffeinate { SleepPrevention.start() }
        let runReport: RunReport
        do {
            // A given --work-dir is checked before anything is made in it, then locked (the default one was locked
            // when it was chosen); the session runs under that lock and leaves it to this command
            if workLock == nil { workLock = try RunSession.lockWorkDirectory(config, stop: stop) }
            let session = RunSession(config: config, stop: stop, progress: recorder)
            session.heldLock = workLock
            session.releasesHeldLock = false
            runReport = try session.run()
        } catch RunError.interrupted {
            if stop.timeLimitReached {
                // Nothing to report: the time was up during the build or the baseline
                let message = "the time limit (--time-limit \(timeLimit ?? "")) was reached before the first mutant was run; there is no report. The limit has to leave room for the build and the two runs of the tests without mutants."
                FileHandle.standardError.write(Data("\(ToolInfo.name): \(message)\n".utf8))
                recorder.exitReason = message
                throw ExitCode(ExitCodes.infrastructure)
            }
            FileHandle.standardError.write(Data("\(ToolInfo.name): \(RunError.interrupted)\n".utf8))
            recorder.exitReason = "\(RunError.interrupted)"
            throw ExitCode(ExitCodes.interrupted)
        } catch let error as RunError {
            FileHandle.standardError.write(Data("\(ToolInfo.name): stopped: \(error)\n".utf8))
            recorder.exitReason = "stopped: \(error)"
            throw ExitCode(error.isBaselineFailure ? ExitCodes.baselineFailed : ExitCodes.infrastructure)
        }

        var finalReport = runReport
        if let retrySource, let retryUnresolved {
            // A recheck of this report goes by the same rule for `exclude` as this one did
            finalReport.filesGiven = retrySource.namedFiles
            let operators = Set(config.generatorOptions.operators.map(\.rawValue))
            finalReport.retry = RetryUnresolved.summarize(source: retrySource, reportPath: retryUnresolved, report: runReport) { gap in
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(gap.file).path, isDirectory: &isDirectory) && !isDirectory.boolValue
                return RetryUnresolved.noMatchReason(gap: gap, exists: exists,
                                              excluded: retryExcluded[gap.file], skipped: runReport.skippedFiles[gap.file], operators: operators)
            }
        }
        #if DEBUG
        Self.pauseBeforeReportsForTests()
        #endif
        try Self.finish(finalReport, outputs: outputs, gate: gate, earlierCommit: earlierCommit, rootURL: rootURL, progress: recorder,
                        history: historyURL,
                        historyTargets: Self.rootWithinRepository(rootURL) + namedPaths + (packageDirectory.map { ["--package " + $0] } ?? [])
                            + ((mutatorConfig.exclude ?? []) + exclude).map { "--exclude " + $0 }
                            + (maxMutants.map { ["--max-mutants \($0)"] } ?? [])
                            + ScoreHistory.generatorDescription(operators: config.generatorOptions.operators.map(\.rawValue),
                                                                aridCalls: config.generatorOptions.aridCallPatterns,
                                                                excludedDeclarations: config.generatorOptions.excludedDeclarationPatterns,
                                                                maxSwitches: config.generatorOptions.maxSwitchesPerExpression)
                            + Self.historyPlatform(config.generatorOptions.targetPlatform))
    }
}

extension Run {
    #if DEBUG
    /// For the tests (#650): with `XCMUTATE_TEST_PAUSE_BEFORE_REPORTS=<directory>`, the run has returned and the reports
    /// are not written yet when the file `paused` appears in that directory; they are written once the test makes the
    /// file `resume` there.
    static func pauseBeforeReportsForTests() {
        guard let path = ProcessInfo.processInfo.environment["XCMUTATE_TEST_PAUSE_BEFORE_REPORTS"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        FileManager.default.createFile(atPath: directory.appendingPathComponent("paused").path, contents: nil)
        while !FileManager.default.fileExists(atPath: directory.appendingPathComponent("resume").path) {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    #endif

    /// The arguments of this run that `show` and `run --only` need to find its mutants again and to build and test as
    /// it did, for the reports. Values from the `run` object of the config file are left out (the file gives them
    /// again); those from a profile are written out, so that the command does not take the profile's gates and limits.
    func reproduction(cwd: URL, rootURL: URL) -> RunReport.Reproduction {
        typealias Option = RunReport.Reproduction.Option
        func option(_ key: String?, _ name: String, _ value: String?) -> Option? { value.map { Option(key: key, option: name, values: [$0]) } }
        func options(_ key: String?, _ name: String, _ values: [String]) -> Option? { values.isEmpty ? nil : Option(key: key, option: name, values: values) }
        let project: [Option?] = [
            option("workspace", "--workspace", workspace), option("project", "--project", project), option("package", "--package", package),
            runner == .xcodebuild ? nil : option(nil, "--runner", runner.rawValue),
            option("scheme", "--scheme", scheme),
            // With --runner swiftpm the destination is implied. The forms without `=` are written out, so that an
            // id=<UDID> gets its placeholder and the shards of one run compare equal
            options("destination", "--destination", projectOptions.destination.map { SimulatorCheck.expandingShorthand($0) ?? $0 }),
            option("testPlan", "--test-plan", testPlan), options("onlyTestConfiguration", "--only-test-configuration", onlyTestConfiguration),
            options("onlyTesting", "--only-testing", onlyTesting), options("skipTesting", "--skip-testing", skipTesting),
            options("buildArg", "--build-arg", buildArg), options(nil, "--test-arg", testArg), option(nil, "--prepare", prepare),
            keepWarningsAsErrors ? .flag("--keep-warnings-as-errors") : nil,
        ]
        let mutant: [Option?] = [
            option(nil, "--root", root), option(nil, "--config", config),
            options(nil, "--enable-operator", enableOperator), options(nil, "--disable-operator", disableOperator),
            options(nil, "--arid", arid), option(nil, "--max-switches-per-expression", maxSwitchesPerExpression.map(String.init)),
        ]
        let sources = RunProfile.settings(of: invocation.expansion)?.fromFile.mapValues(\.source) ?? [:]
        let top = Paths.canonical(rootURL), here = Paths.canonical(cwd)
        let directory: String? = here == top ? "" : here.hasPrefix(top + "/") ? String(here.dropFirst(top.count + 1)) : nil
        return .make(project: project.compactMap { $0 }, mutant: mutant.compactMap { $0 }, sources: sources, directory: directory)
    }

    /// The gates of `run` and `merge`, with the earlier report of `--baseline-report` read, and the commit of that report.
    static func gate(failUnder: Double?, failOnSurvived: Bool, baselineReport: String?, cwd: URL) throws -> (Gate, String?) {
        var gate = Gate(failUnder: failUnder, failOnSurvived: failOnSurvived)
        var earlierCommit: String?
        if let baselineReport {
            let url = URL(fileURLWithPath: baselineReport, relativeTo: cwd)
            guard let data = FileManager.default.contents(atPath: url.path) else { throw ValidationError("--baseline-report: cannot read \(url.path)") }
            do {
                let earlier = try Gate.earlierReport(data)
                // Mutants whose state the earlier report does not know (not run because that run was interrupted, or
                // without a verdict) are not new gaps
                gate.earlierUndetected = earlier.undetected.union(earlier.unknown)
                gate.earlierFiles = earlier.files
                gate.earlierLeftOutInlinableBodies = earlier.leftOutInlinableBodies
                earlierCommit = earlier.commit
                if earlier.leftOutInlinableBodies {
                    warn("--baseline-report \(url.path): the report was made by an earlier version, which left the bodies of @inlinable declarations out. Their undetected mutants are not counted as new; an earlier report made with this version gives a stricter gate.")
                }
                if !earlier.unknown.isEmpty {
                    warn("--baseline-report \(url.path): \(earlier.interrupted ? "that run was interrupted; " : "")the report does not know the state of \(earlier.unknown.count) mutants (not run, left out of a sample, RunnerError or NotActivated). They are not counted as new undetected mutants; a complete earlier report gives a stricter gate.")
                }
            } catch {
                throw ValidationError("--baseline-report \(url.path): \(error)")
            }
        }

        return (gate, earlierCommit)
    }

    /// Writes the reports and ends with the exit code of the gates: the end of `run` and of `merge`.
    /// `--history`: which project of the repository the root is, as `root <path from the top level>` ("." for the top
    /// level itself); nothing outside a git repository.
    static func rootWithinRepository(_ root: URL) -> [String] {
        guard let top = try? GitDiff.git(["rev-parse", "--show-toplevel"], cwd: root.path).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty else { return [] }
        let topPath = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
        let rootPath = root.resolvingSymlinksInPath().path
        guard rootPath.hasPrefix(topPath) else { return [] }
        let relative = String(rootPath.dropFirst(topPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return ["root " + (relative.isEmpty ? "." : relative)]
    }

    /// - Parameter recorder: The command's progress, which `runEnd` explains the exit code with; nil for a command
    ///   without a progress file (`merge`).
    static func finish(_ runReport: RunReport, outputs: [(format: String, path: URL?)], gate: Gate, earlierCommit: String?, rootURL: URL,
                       progress recorder: ProgressRecorder? = nil, history: URL? = nil, historyTargets: [String]? = nil) throws {
        var gate = gate
        var runReport = runReport
        // --history: the change since the last comparable run goes into the reports; this run's line is appended
        // after them, before the gates decide the exit code
        if let history {
            var text = ""
            // Under a shared lock: a line that another run or merge is appending to the file is all there or not
            do { text = try ScoreHistory.snapshot(of: history).map { String(decoding: $0, as: UTF8.self) } ?? "" }
            catch { FileHandle.standardError.write(Data("\(ToolInfo.name): --history: \(history.path) could not be read (\(error)); the change since an earlier run is not shown\n".utf8)) }
            let entries = ScoreHistory.read(text)
            if entries.unreadable > 0 {
                FileHandle.standardError.write(Data("\(ToolInfo.name): --history: \(entries.unreadable) lines of \(history.path) could not be read and were skipped\n".utf8))
            }
            runReport.scoreChange = ScoreHistory.change(of: ScoreHistory.entry(for: runReport, targets: historyTargets), after: entries.entries)
        }
        defer {
            if let history {
                do { try ScoreHistory.append(ScoreHistory.entry(for: runReport, targets: historyTargets), to: history) }
                catch { FileHandle.standardError.write(Data("\(ToolInfo.name): --history: could not append to \(history.path): \(error)\n".utf8)) }
            }
        }
        // Reports (several formats can be output at once)
        let stdoutTaken = outputs.contains { $0.path == nil && $0.format != "text" }
        var written: [String] = []
        for output in outputs where output.format != "text" {
            let data: Data
            switch output.format {
            case "json": data = try JSONEncoder.pretty.encode(JSONReport(report: runReport))
            // Without indentation: the reader is a program or a model, and the indentation was a quarter of the size
            case "agent": data = try JSONEncoder.compact.encode(AgentReport(report: runReport))
            case "stryker": data = try StrykerReport(report: runReport).json()
            case "html": data = Data(try HTMLReport.render(runReport).utf8)
            case "markdown": data = Data(MarkdownReport.render(runReport).utf8)
            case "github": data = Data(GitHubReport.render(runReport, workspace: ProcessInfo.processInfo.environment["GITHUB_WORKSPACE"]).utf8)
            case "comment": data = Data(CommentReport.render(runReport).utf8)
            case "sarif":
                // Paths from the top of the repository: GitHub's workspace, else the top of the git repository of the root
                let workspace = ProcessInfo.processInfo.environment["GITHUB_WORKSPACE"]
                    ?? (try? GitDiff.git(["-C", rootURL.path, "rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                data = try SARIFReport(report: runReport, root: rootURL.path, workspace: workspace).json()
            case "codequality":
                // Paths from the top of the repository: GitLab's project directory, else the top of the git repository
                let workspace = ProcessInfo.processInfo.environment["CI_PROJECT_DIR"]
                    ?? (try? GitDiff.git(["-C", rootURL.path, "rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                let codeQuality = CodeQualityReport(report: runReport, root: rootURL.path, workspace: workspace)
                if !codeQuality.complete {
                    warn("the codequality report is of a run that did not examine every mutant it was asked to; GitLab would show the mutants that were not examined as resolved, so do not publish it as artifacts:reports:codequality")
                }
                data = try codeQuality.json()
            default: data = Data(XcodeReport.render(runReport).utf8)
            }
            if let path = output.path {
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                if output.format == "markdown", FileManager.default.fileExists(atPath: path.path), ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"] == path.path {
                    // The GitHub job summary is appended to the content from earlier steps
                    let handle = try FileHandle(forWritingTo: path)
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                    try handle.close()
                } else {
                    try data.write(to: path)
                }
                written.append("\(output.format) report: \(path.path)")
            } else if !data.isEmpty {
                print(String(decoding: data, as: UTF8.self))
            }
        }
        for output in outputs where output.format == "text" {
            let text = TextReport.render(runReport) + (written.isEmpty ? "" : "\n\n" + written.joined(separator: "\n"))
            if let path = output.path {
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((text + "\n").utf8).write(to: path)
            } else if stdoutTaken {
                FileHandle.standardError.write(Data((text + "\n").utf8))
            } else {
                print(text)
            }
        }
        if !outputs.contains(where: { $0.format == "text" }) {
            for line in written { FileHandle.standardError.write(Data("\(ToolInfo.name): \(line)\n".utf8)) }
        }

        // Exit code (the decisions are in MutatorRunner, where unit tests reach them)
        if runReport.endsAsInterrupted {
            recorder?.exitReason = "the run was interrupted; the reports cover the mutants that finished"
            throw ExitCode(ExitCodes.interrupted)
        }
        // Files with undetected mutants that the earlier report did not examine. Two cases that must not be mixed up:
        // the file existed then and that run was limited to other files (not known to the baseline, not new), or it
        // did not exist then (new code: its gaps are new gaps). Which one is asked of git, at the commit of the
        // earlier report; whatever cannot be shown to have existed then counts as new.
        let outsideFiles = gate.filesOutsideEarlier(runReport)
        if !outsideFiles.isEmpty {
            var existed: Set<String> = []
            // Is the commit of the earlier report in this clone at all? In a shallow clone it is not, and "the file did
            // not exist at that commit" cannot be said. The gate then cannot be confirmed (exit code 7), which is not
            // the same as a new gap (exit code 5).
            let commitKnown = earlierCommit.map { (try? GitDiff.git(["-C", rootURL.path, "cat-file", "-e", "\($0)^{commit}"])) != nil }
            if let earlierCommit, commitKnown == true {
                for file in outsideFiles where (try? GitDiff.git(["-C", rootURL.path, "cat-file", "-e", "\(earlierCommit):./\(file)"])) != nil { existed.insert(file) }
            }
            gate.filesLeftOutThen = existed
            if let earlierCommit, commitKnown == false {
                gate.undeterminedFiles = Set(outsideFiles)
                gate.undeterminedReason = "the commit of the earlier report (\(earlierCommit.prefix(10))) is not in this clone, so it cannot be told whether \(outsideFiles.count) file\(outsideFiles.count == 1 ? "" : "s") with undetected mutants \(outsideFiles.count == 1 ? "is" : "are") new or were left out of the earlier run (\(outsideFiles.prefix(3).joined(separator: ", "))\(outsideFiles.count > 3 ? ", …" : "")). In a shallow clone, fetch the history (`git fetch --unshallow`; with actions/checkout: `fetch-depth: 0`)"
                warn("--baseline-report: " + (gate.undeterminedReason ?? ""))
            }
            let new = commitKnown == false ? [] : outsideFiles.filter { !existed.contains($0) }
            if !new.isEmpty {
                warn("--baseline-report: \(new.count) file\(new.count == 1 ? "" : "s") with undetected mutants \(new.count == 1 ? "is" : "are") not in the earlier report and \(earlierCommit == nil ? "the report does not name its commit" : "did not exist at its commit (\(earlierCommit!.prefix(10)))") (\(new.prefix(3).joined(separator: ", "))\(new.count > 3 ? ", …" : "")). Their undetected mutants count as new.")
            }
        }
        let outside = gate.outsideEarlierFiles(runReport)
        if !outside.isEmpty {
            let files = Array(Set(outside.map(\.mutant.file))).sorted()
            warn("--baseline-report: \(outside.count) undetected mutants are in \(files.count) file\(files.count == 1 ? "" : "s") that existed when the earlier report was made and that it did not examine (\(files.prefix(3).joined(separator: ", "))\(files.count > 3 ? ", …" : "")). They are not counted as new undetected mutants; include the files in the run that makes the baseline.")
        }
        let failures = gate.evaluate(runReport)
        for failure in failures {
            FileHandle.standardError.write(Data("\(ToolInfo.name): \(gate.isRequested ? "gate failed: " : "")\(failure.message)\n".utf8))
        }
        if let exit = Gate.exit(of: failures) {
            recorder?.exitReason = exit.reason
            throw ExitCode(exit.code)
        }
    }
}

/// `xcmutate merge`: the JSON reports of the shards of a run (`run --shard k/n`) as one report, with the gates.
struct Merge: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Combine the JSON reports of the shards of a run (run --shard) into one report, and check the gates over all of them.",
        discussion: """
        Give the JSON report of every shard. They must be the n shards of the same split: every index once, the same \
        sources, options and tool version. A shard that is missing or given twice, or a report of other sources, is an \
        error (exit code 2), so that missing work cannot pass a gate. Reports and exit codes are those of run.

        Example (after four jobs of a matrix ran run --shard 1/4 … 4/4 --report json:shard-<k>.json):
          \(ToolInfo.name) merge shard-1.json shard-2.json shard-3.json shard-4.json \\
            --report markdown:mutation.md --report json:mutation.json --fail-under 80
        """)

    @Argument(help: "The JSON reports of the shards.")
    var reports: [String]

    @Option(help: "Report format (repeatable): text (the default), json, agent, markdown, html, stryker, sarif, codequality, xcode, github, comment. agent, xcode and github print to standard output (text then goes to standard error); the others write a file under ./report/ unless --report gives a path.")
    var reporter: [String] = ["text"]

    @Option(help: "Write a report to a path, as <format>:<path> (repeatable; '-' is standard output).")
    var report: [String] = []

    @Flag(help: "Exit with status 3 if any mutant was not detected (Survived or NotReached; accepted mutants do not count).")
    var failOnSurvived = false

    @Option(help: "Exit with status 4 if the mutation score in percent is below this value.")
    var failUnder: Double?

    @Option(name: [.customLong("baseline-report"), .customLong("baseline")],
            help: "JSON report of an earlier run. Exit with status 5 if a mutant is undetected now and was not undetected then.")
    var baselineReport: String?

    @Option(help: "The root of the run, for --baseline-report (git is asked there whether a file existed at the earlier report's commit). Default: the root that the reports name.")
    var root: String?

    @Option(help: "Append one line for this run (commit, date, counts, scores; JSON Lines) to this file, and say in the text, Markdown, comment and JSON reports how the score changed since the last comparable run in it (the same paths, operators and --max-mutants; not --since or --only; not cut short). Keep the file between CI runs (a cache or a branch). Gates do not read it.")
    var history: String?

    func validate() throws {
        if reports.isEmpty { throw ValidationError("Give the JSON reports of the shards.") }
        if let failUnder, !(0...100).contains(failUnder) { throw ValidationError("--fail-under takes a percentage between 0 and 100.") }
    }

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Before anything is read or written: no output at the path of a shard report, the baseline report or another
        // output (#648)
        try checkFileUses(cwd: cwd)
        var inputs: [(name: String, report: RunReport)] = []
        for path in reports {
            let url = URL(fileURLWithPath: path, relativeTo: cwd)
            guard let data = FileManager.default.contents(atPath: url.path) else { throw ValidationError("\(path): cannot be read") }
            // Every input is read and checked before anything is merged or written: keys of another scheme, or of a
            // report that names none, never match those of the other shards (#644)
            do {
                inputs.append((path, try ReportKeyScheme.decodeReport(data)))
            } catch let problem as ReportKeyScheme.Problem {
                switch problem {
                case .malformed: throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) (\(problem))")
                case .missing: throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) in its current form: \(problem), so its keys cannot be matched with those of the other shards. Merge the JSON reports that run --shard wrote, unchanged.")
                case .unsupported: throw ValidationError("\(path): \(problem). Merge the reports with the version of \(ToolInfo.name) that wrote them.")
                }
            } catch {
                throw ValidationError("\(path): not a JSON report of \(ToolInfo.name) (\(error))")
            }
        }
        let merged: RunReport
        do {
            merged = try ShardMerge.merge(inputs)
        } catch let error as ShardMerge.MergeError {
            FileHandle.standardError.write(Data("\(ToolInfo.name): merge: \(error)\n".utf8))
            throw ExitCode(ExitCodes.infrastructure)
        }
        let outputs = try Run.reportOutputs(reporter: reporter, report: report, jsonOutput: nil, workURL: cwd, cwd: cwd)
        let (gate, earlierCommit) = try Run.gate(failUnder: failUnder, failOnSurvived: failOnSurvived, baselineReport: baselineReport, cwd: cwd)
        let rootURL = root.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL } ?? URL(fileURLWithPath: merged.root)
        try Run.finish(merged, outputs: outputs, gate: gate, earlierCommit: earlierCommit, rootURL: rootURL,
                       history: history.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL },
                       // The shards do not say which paths they were given: merges are compared with merges of as many shards
                       historyTargets: ["merge of \(merged.mergedShards ?? reports.count) shards"] + (merged.sampling.map { ["--max-mutants \($0.limit)"] } ?? []))
    }
}

enum Paths {
    /// The path with symbolic links resolved, also when its last components do not exist yet: the deepest existing
    /// directory is resolved (`realpath`) and the rest appended.
    static func canonical(_ url: URL) -> String { CanonicalPath.of(url) }
}

enum CopyScope: String, ExpressibleByArgument {
    case gitRoot = "git-root"
    case root
}

enum WorkCopyFiles {
    /// Selects the Swift files tracked by git (plus untracked ones that are not ignored) using the default rules and the config's `exclude` (`FileSelector`).
    static func select(root: URL, patterns: [String]) throws -> FileSelector.Selection {
        let listing = try GitDiff.git(["-C", root.path, "ls-files", "-z", "-co", "--exclude-standard", "--", "*.swift"])
        // A path in a merge with a conflict is listed once per stage (up to three times): each is taken once, or its
        // mutants would be made once per listing (#511)
        // Nor is a file that git does not track inside a work directory of the tool (a copy of the sources, #651)
        let paths = try GitPathList.withoutUntrackedInWorkDirectories(GitPathList.parse(listing), root: root) {
            Set(GitPathList.parse(try GitDiff.git(["-C", root.path, "ls-files", "-z", "-c", "--", "*.swift"])))
        }
        return FileSelector.select(paths: paths, patterns: patterns) { path in
            try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
    }
}

extension KillConfirmation: ExpressibleByArgument {}

extension TestRunner: ExpressibleByArgument {}

/// `--shared-process`: always, `auto` (the default) or `off`.
enum TestSelectionMode: String, ExpressibleByArgument {
    case auto, reach, impact, none

    /// Mutants are narrowed to the suites that reached them (`impact` chooses the selection first, then narrows the same way).
    var narrowsByReach: Bool { self == .reach || self == .impact }
}

/// `init`: tries the project and writes the run options of the config file (`ProjectSetup`).
struct InitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Try the project and write the run options of \(MutatorConfig.defaultName): a `run` object and the profiles pr and nightly.",
        discussion: """
        Finds the workspace, project or package and its scheme, builds for testing, leaves out UI test targets and extra \
        test-plan configurations, and runs a sample of mutants twice: with one process per mutant and with the faster modes \
        (--select-tests reach --shared-process, and --confirm-kills restore for app-hosted tests on a simulator). A faster \
        mode is chosen only when it gave the same verdicts and was faster per mutant; otherwise the file says \
        sharedProcess: false. Options that make verdicts weaker \
        and gates are never chosen. The reasons are printed and kept in the file as comments. The sample is taken from the \
        files given, --path, or the current directory below the root, else from the --package directory below the root \
        as run --package takes its files, when init is started where a run takes the root by itself (a package \
        without a file to mutate stops init). Trials on a simulator use a simulator of their \
        own, created like the booted one with its privacy settings for the app, and deleted at the end.
        """
    )

    @Option(help: "The repository (default: the top level of the git repository of the current directory).")
    var root: String?
    @Option(help: "Xcode workspace (default: the one at the top of the repository).")
    var workspace: String?
    @Option(help: "Xcode project.")
    var project: String?
    @Option(help: "Swift package directory.")
    var package: String?
    @Option(help: "Scheme (default: the only one, or with --yes the one named after the project; for a package, <name>-Package when there is one).")
    var scheme: String?
    @Option(help: "Destination (default: macOS for a package, the booted iOS simulator for a project). As with run: macOS or a simulator's UDID alone stand for platform=macOS and id=<UDID>.")
    var destination: String?
    @Option(help: "What builds and runs the tests, as with run: xcodebuild (the default on macOS), or swiftpm for a Swift package (the default on Linux, which has no xcodebuild). With swiftpm, init tries `run --runner swiftpm` and writes `runner: swiftpm`; on Linux it makes no trial of shared processes or --select-tests reach, which Linux does not have.")
    var runner: TestRunner?
    @Option(help: "Config file to write (default: <root>/\(MutatorConfig.defaultName)). A path ending in .json is written as JSON, with the reasons under `_why`.")
    var config: String?
    @Argument(help: "Swift files (relative to the current directory) that the trials mutate: the sample is taken from them. Default: the files below --path, or below the current directory when it is inside the repository, else those of the --package directory below the root when a run started here takes the root by itself, else the whole repository.")
    var files: [String] = []
    @Option(help: "A directory whose Swift files the trials mutate (tests, generated code and the exclude patterns left out).")
    var path: String?
    @Option(parsing: .singleValue, help: "Extra argument for the build (repeatable; write it as --build-arg=-quiet). Used for the trials and written into `run`.")
    var buildArg: [String] = []
    @Option(help: "A SourcePackages directory to copy before the build (as with run). Used for the trials and written into `run`.")
    var packageCache: String?
    @Option(help: "Work directory for the trials, written into `run` for later runs. Default: the trials work in the temporary directory, and runs in their default work directory.")
    var workDir: String?
    @Option(help: "Shell command run in a copy of the project before the discovery build and before each trial's build, as with run (for files that git ignores, such as generated sources); the discovery build then builds that copy instead of the checkout. Written into `run`.")
    var prepare: String?
    @Option(help: "Run only these tests in the trials (repeatable; as with run, for example a target or <target>/<class>). Written into `run`. Default: all, or the unit-test targets when the scheme has UI test targets.")
    var onlyTesting: [String] = []
    @Option(help: "Do not run these tests in the trials (repeatable; as with run), for example tests that fail without mutants. Written into `run`.")
    var skipTesting: [String] = []
    @Option(help: "Mutants in each trial.")
    var sample: Int = 10
    @Flag(help: "Print the file instead of writing it.")
    var dryRun = false
    @Flag(help: "Do not stop where a choice is open (several schemes): take the default and say so. For CI and coding agents.")
    var yes = false
    @Flag(help: "Replace the run options of an existing config file (its other keys are kept). With \(ConfigFile.jsonName) of an earlier version at the root: write its settings into \(MutatorConfig.defaultName) and remove it.")
    var force = false

    func validate() throws {
        if let destination, SimulatorCheck.expandingShorthand(destination) == nil {
            throw ValidationError(SimulatorCheck.unknownShorthand(destination))
        }
    }

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let rootURL: URL
        if let root {
            rootURL = URL(fileURLWithPath: root, relativeTo: cwd).standardizedFileURL
        } else if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
            rootURL = URL(fileURLWithPath: top)
        } else {
            rootURL = cwd
        }
        // The trials take their files from git: a repository that git refuses for its owner would make them fail
        // for a reason that their output does not name
        if let refusal = GitOwnership.refusal(at: rootURL.path) { throw ValidationError(refusal) }
        // Where init writes, and the JSON file of an earlier version that it moves there
        let targets: (target: URL, legacy: URL?)
        do {
            targets = try ProjectSetup.targets(given: config.map { URL(fileURLWithPath: $0, relativeTo: cwd).standardizedFileURL }, root: rootURL)
        } catch let ambiguous as ConfigFile.Ambiguous {
            throw ValidationError(ambiguous.description)
        }
        let file = targets.target
        let executable = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        var options = ProjectSetup.Options(root: rootURL, configFile: file, executable: executable, cwd: cwd)
        options.files = files
        options.legacyConfig = targets.legacy
        options.path = path
        options.buildArguments = buildArg
        options.packageCache = packageCache
        options.workDir = workDir
        options.prepare = prepare
        options.onlyTesting = onlyTesting
        options.skipTesting = skipTesting
        options.workspace = workspace
        options.project = project
        options.package = package
        options.scheme = scheme
        options.destination = destination.map { SimulatorCheck.expandingShorthand($0) ?? $0 }
        options.runner = runner
        options.dryRun = dryRun
        options.yes = yes
        options.force = force
        options.sample = max(sample, 1)
        let stop = RunStop()
        options.stop = stop
        InterruptHandler.install(routingTo: stop)
        do {
            let code = try ProjectSetup.perform(options) { FileHandle.standardError.write(Data("\(ToolInfo.name): \($0)\n".utf8)) }
            if code != 0 { throw ExitCode(code) }
        } catch let failure as ProjectSetup.Failure {
            FileHandle.standardError.write(Data("\(ToolInfo.name): init: \(failure.description)\n".utf8))
            throw ExitCode(ExitCodes.infrastructure)
        }
    }
}

struct Accept: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Record a mutant that no test can detect.",
        discussion: """
        For an equivalent mutant: no input can tell the mutated code from the original. \
        The keys go into \(AcceptedFile.defaultName), which is meant to be committed and reviewed like code. Later \
        runs report these mutants as Accepted: not counted, not listed as gaps. A run warns when an accepted mutant \
        is detected again or no longer exists. Accept only keys taken from the gaps of a run.

        Example:
          \(ToolInfo.name) accept '<key from the report>' \\
            --reason "both branches return the same value when the sides are equal"
        """)

    @Argument(help: "Stable keys of the mutants (from the report).")
    var keys: [String]

    @Option(help: "Why no input can tell the mutated code from the original.")
    var reason: String

    @Option(help: "Accepted mutants file (default: <root>/\(AcceptedFile.defaultName), the same file run reads).")
    var file: String?

    @Option(help: "Root directory, as passed to run --root (default: the git top-level directory of the current directory).")
    var root: String?

    @Option(help: "JSON report of the run the keys came from; used to record the location of each mutant.")
    var report: String?

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let url: URL
        if let file {
            url = URL(fileURLWithPath: file, relativeTo: cwd)
        } else if let root {
            url = URL(fileURLWithPath: root, relativeTo: cwd).standardizedFileURL.appendingPathComponent(AcceptedFile.defaultName)
        } else {
            let top = (try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? cwd.path
            url = URL(fileURLWithPath: top).appendingPathComponent(AcceptedFile.defaultName)
        }
        var locations: [String: String] = [:]
        var statuses: [String: String] = [:]
        var reportRead = false
        if let report {
            let reportURL = URL(fileURLWithPath: report, relativeTo: cwd)
            guard let data = FileManager.default.contents(atPath: reportURL.path),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let results = json["results"] as? [Any] else {
                throw ValidationError("--report \(reportURL.path): cannot be read as a \(ToolInfo.name) JSON report")
            }
            // Before anything is written: keys of another scheme, or of a report that names none, do not name mutants
            // of this version (#644)
            do {
                try ReportKeyScheme.check(json)
            } catch {
                switch error {
                case .malformed, .missing:
                    throw ValidationError("--report \(reportURL.path): not a \(ToolInfo.name) JSON report in its current form: \(error), so its keys may not name mutants of this version. Run again and accept from the new report")
                case .unsupported:
                    throw ValidationError("--report \(reportURL.path): the report was written with another scheme of stable keys (\(error)); its keys do not name mutants of this version. Run again and accept from the new report")
                }
            }
            reportRead = true
            for case let result as [String: Any] in results {
                guard let m = result["mutant"] as? [String: Any], let key = m["key"] as? String,
                      let file = m["file"] as? String, let start = m["start"] as? [String: Any] else { continue }
                let original = m["original"] as? String ?? "", replacement = m["replacement"] as? String ?? ""
                let removal = ["side-effect-removal", "closure-statement-removal"].contains(m["operator"] as? String ?? "")
                let change = !removal ? "\(original) -> \(replacement)"
                    : replacement.isEmpty ? "remove `\(original)`" : "replace `\(original)` with `\(replacement)`"
                locations[key] = "\(file):\(start["line"] as? Int ?? 0):\(start["column"] as? Int ?? 0) \(change)"
                statuses[key] = result["status"] as? String
            }
        }
        var accepted = try AcceptedFile.load(url)
        let formatter = ISO8601DateFormatter()
        var added = 0
        var updated = 0
        for key in keys {
            // With the report at hand, a key that the report does not hold, or holds as detected, is most likely a mistake
            if reportRead {
                if let status = statuses[key] {
                    if status != MutantStatus.survived.rawValue, status != MutantStatus.notReached.rawValue, status != MutantStatus.accepted.rawValue {
                        warn("\(key) is \(status) in the report, not an undetected mutant; it is recorded all the same, and the next run will warn if it is detected.")
                    }
                } else {
                    warn("\(key) is not in the report; it is recorded all the same, and the next run will warn if no mutant has this key.")
                }
            }
            if accepted.accepted.contains(where: { $0.key == key }) { updated += 1 } else { added += 1 }
            accepted.accepted.removeAll { $0.key == key }
            accepted.accepted.append(AcceptedFile.Entry(key: key, reason: reason, location: locations[key], acceptedAt: formatter.string(from: Date())))
        }
        accepted.accepted.sort { $0.key < $1.key }
        try accepted.save(url)
        func count(_ n: Int) -> String { "\(n) mutant\(n == 1 ? "" : "s")" }
        print("accepted \(count(added))\(updated > 0 ? " and updated the reason of \(count(updated))" : "") in \(url.path)")
    }
}

struct Clean: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Remove the work directory of `run`.",
        discussion: """
        The work directory holds the copy of the sources, the build, logs and reports. \
        Without options: the work directories of the current repository (under ~/Library/Caches/\(ToolNaming.cacheDirectoryName)), \
        which all of its worktrees share. The build inside can take gigabytes; deleting a repository does not delete \
        it. `run` removes the ones that no run used for \(Run.defaultCleanUnusedAfter) days (--clean-unused-after). --orphans removes the \
        directories whose repository (or, outside git, root) no longer exists, --all every one of them. \
        Simulators that a run with --workers left behind are removed as well.

        Examples:
          \(ToolInfo.name) clean
          \(ToolInfo.name) clean --orphans
        """)

    @Option(help: "Root directory, as passed to run --root (default: the git top-level directory of the current directory).")
    var root: String?

    @Option(help: "Work directory passed to run --work-dir. Only removed if \(ToolInfo.name) created it.")
    var workDir: String?

    @Flag(help: "Every directory under ~/Library/Caches/\(ToolNaming.cacheDirectoryName), whichever checkout or session it belongs to (on a shared machine, look at --all --dry-run first; directories that a run is using are skipped).")
    var all = false

    @Flag(help: "Only directories under ~/Library/Caches/\(ToolNaming.cacheDirectoryName) whose repository no longer exists (no worktree of it is left), or, for a root outside git, whose root no longer exists.")
    var orphans = false

    @Flag(help: "Show what would be removed and its size, without removing.")
    var dryRun = false

    func validate() throws {
        if [all, orphans, workDir != nil, root != nil].filter({ $0 }).count > 1 {
            throw ValidationError("Specify at most one of --all, --orphans, --work-dir and --root.")
        }
    }

    func run() throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Worker simulators (run --workers) whose run no longer exists. Always, whichever directories are asked for
        if dryRun {
            for name in SimulatorWorkers.orphanNames(interruptedBy: nil) { print("would remove the worker simulator \(name) (its run no longer exists)") }
        } else {
            for name in SimulatorWorkers.removeOrphans(interruptedBy: nil) { print("removed the worker simulator \(name) (its run no longer exists)") }
        }
        var entries: [WorkDirectoryInfo.Entry] = []
        if !dryRun { WorkDirectoryInfo.sweepTrash(in: WorkDirectoryInfo.cacheRoot) }
        if all || orphans {
            entries = WorkDirectoryInfo.listDefault()
            if orphans { entries = entries.filter(\.isOrphan) }
        } else if let workDir {
            let url = URL(fileURLWithPath: Paths.canonical(URL(fileURLWithPath: workDir, relativeTo: cwd)))
            // What an earlier `clean --work-dir` that was stopped left next to it (`.xcmutate-trash-*`; outside the
            // cache root, no run sweeps there)
            if !dryRun { WorkDirectoryInfo.sweepTrash(in: url.deletingLastPathComponent()) }
            guard FileManager.default.fileExists(atPath: url.path) else {
                print("nothing to remove: \(url.path) does not exist")
                return
            }
            guard WorkDirectoryInfo.isRemovable(url) else {
                throw ValidationError("\(url.path) was not created by \(ToolInfo.name) (no \(WorkDirectoryInfo.fileName) inside); not removing it.")
            }

            entries = [WorkDirectoryInfo.entry(url)]
        } else {
            let rootURL: URL
            if let root {
                rootURL = URL(fileURLWithPath: root, relativeTo: cwd).standardizedFileURL
            } else if let top = try? GitDiff.git(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .whitespacesAndNewlines), !top.isEmpty {
                rootURL = URL(fileURLWithPath: top).standardizedFileURL
            } else {
                rootURL = cwd.standardizedFileURL
            }
            // Every directory of the repository and root (the first one and those that runs side by side took), and
            // those that earlier versions made per path of the root (with and without .noindex)
            let current = WorkDirectoryInfo.defaultDirectory(forRoot: rootURL)
            entries = WorkDirectoryInfo.existingDefaultDirectories(forRoot: rootURL).map(WorkDirectoryInfo.entry)
            if entries.isEmpty {
                print("nothing to remove: no work directory for \(rootURL.path) (\(current.path))")
                return
            }
        }
        if entries.isEmpty {
            print("nothing to remove")
            return
        }
        var total: Int64 = 0
        var skippedBusy = 0
        for entry in entries {
            let root = entry.info.map { "root \($0.root)\(entry.isOrphan ? ($0.repository != nil ? " (its repository no longer exists)" : " (no longer exists)") : ""), last used \($0.lastUsedAt)" } ?? "root unknown (no marker file: a directory that holds several work directories, or one made by an earlier version)"
            print("\(dryRun ? "would remove" : "removing") \(entry.url.path)  \(WorkDirectoryInfo.formatSize(entry.sizeBytes))  \(root)")
            if let unfinished = WorkDirectoryInfo.unfinishedRunDescription(entry.url) {
                print("  it holds \(unfinished), which --resume could continue; \(dryRun ? "removing the directory would lose it" : "it is lost with the directory")")
            }
            if dryRun {
                if WorkDirectoryLock.isHeld(entry.url) {
                    print("  would be skipped: a \(ToolInfo.name) run is using it")
                    skippedBusy += 1
                } else {
                    total += entry.sizeBytes ?? 0
                }
                continue
            }
            // The lock is held while the directory is renamed aside and deleted, so no run can start in it meanwhile
            guard let lock = try? WorkDirectoryLock.acquire(entry.url, purpose: "clean", createDirectory: false) else {
                if !FileManager.default.fileExists(atPath: entry.url.path) {
                    print("  already gone (another process removed it)")
                    continue
                }
                print("  skipped: a \(ToolInfo.name) run is using it")
                skippedBusy += 1
                continue
            }
            try WorkDirectoryInfo.remove(entry.url, holding: lock)
            lock.release()
            total += entry.sizeBytes ?? 0
        }
        let removed = entries.count - skippedBusy
        print("\(dryRun ? "would free" : "freed") about \(WorkDirectoryInfo.formatSize(total)) in \(removed) director\(removed == 1 ? "y" : "ies")")
        if skippedBusy > 0, !all, !orphans { throw ExitCode(ExitCodes.infrastructure) }
    }
}

enum OperatorDeclarationSources {
    /// The Swift files tracked by git under root (plus files passed on the command line), as text.
    static func sources(root: URL, extraFiles: [String]) -> [String] { files(root: root, extraFiles: extraFiles).map(\.text) }

    /// The same files with their paths.
    static func files(root: URL, extraFiles: [String]) -> [(path: String, text: String)] {
        var paths = Set(extraFiles.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        if let listing = try? GitDiff.git(["-C", root.path, "ls-files", "-z", "-co", "--exclude-standard", "--", "*.swift"]) {
            for line in listing.split(separator: "\0") where !line.isEmpty {
                paths.insert(root.appendingPathComponent(String(line)).standardizedFileURL.path)
            }
        }
        return paths.sorted().compactMap { path in (try? String(contentsOfFile: path, encoding: .utf8)).map { (path, $0) } }
    }

    /// Collects what the generator needs from the other files of the project: operator declarations, the names of
    /// functions that do not return, the names of result builder types, members named as the methods of `collection-method`,
    /// and the parameter lists that `argument-removal` matches calls with.
    static func apply(to options: inout GeneratorOptions, root: URL, extraFiles: [String]) {
        let files = files(root: root, extraFiles: extraFiles)
        let sources = files.map(\.text)
        options.extraOperatorDeclarations = OperatorDeclarations.extract(from: sources)
        ProjectDeclarations.scan(sources: sources, memberNames: options.operators.contains(.collectionMethod),
                                 parameterLists: options.operators.contains(.argumentRemoval),
                                 testSources: options.operators.contains(.argumentRemoval) ? testSide(files, root: root) : [])
            .apply(to: &options)
    }

    /// The indices of the files of the test side, as `FileSelector` tells them: a file that imports a test framework,
    /// or one in a folder named like a test target that holds such a file.
    static func testSide(_ files: [(path: String, text: String)], root: URL) -> Set<Int> {
        let prefix = root.standardizedFileURL.path + "/"
        let relative = files.map { $0.path.hasPrefix(prefix) ? String($0.path.dropFirst(prefix.count)) : $0.path }
        let importing = Set(files.indices.filter { TestImports.importsTestFramework(files[$0].text) })
        let directories = Set(importing.compactMap { FileSelector.conventionalTestDirectory(of: relative[$0]) })
        return Set(files.indices.filter { index in
            importing.contains(index) || FileSelector.conventionalTestDirectory(of: relative[index]).map(directories.contains) == true
        })
    }
}

extension ProjectOptions {
    /// The destinations as the run uses them, for `plan` and `run` alike: a shorthand (`macOS`, a simulator's UDID)
    /// expanded, and `platform=macOS` for `--runner swiftpm` without a destination. A value without `=` that is not a
    /// shorthand stays as it is; the run refuses it.
    var effectiveDestinations: [String] { effectiveDestinations(runner: runner) }

    /// The same with `runner` in place of `--runner`: the one that `plan` chose and adds to the command it offers.
    func effectiveDestinations(runner: TestRunner) -> [String] {
        destination.isEmpty && runner == .swiftpm
            ? ["platform=macOS"] : destination.map { SimulatorCheck.expandingShorthand($0) ?? $0 }
    }

    /// The platform that `#if` is evaluated for: the one of the first effective destination (the build's).
    enum ConditionalPlatform: Equatable {
        case known(TargetPlatform)
        /// No destination yet: every branch is counted.
        case noDestination
        /// The destination's platform cannot be told without more than a read of the simulator list (an id that is
        /// not a simulator here, a value that names no platform): every branch is counted, by the run too.
        /// `simulatorsRead` is false when the list of simulators was needed for an id and could not be read.
        case unknown(destination: String, simulatorsRead: Bool)

        var platform: TargetPlatform? {
            if case .known(let platform) = self { return platform }
            return nil
        }
    }

    /// `simctlJSON` is the output of `xcrun simctl list devices -j`, read only for a destination by id: nothing is
    /// booted, built or prepared to decide this.
    func conditionalCompilationPlatform(runner: TestRunner? = nil, simctlJSON: () -> Data? = SimulatorCheck.deviceListJSON) -> ConditionalPlatform {
        guard let destination = effectiveDestinations(runner: runner ?? self.runner).first else { return .noDestination }
        var simulatorsRead = true
        let platform = SimulatorCheck.platform(forDestination: destination) {
            let data = simctlJSON()
            simulatorsRead = data != nil
            return data
        }
        return platform.map { .known($0) } ?? .unknown(destination: destination, simulatorsRead: simulatorsRead)
    }
}
