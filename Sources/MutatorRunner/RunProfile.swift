import Foundation
import MutatorCore

/// The `run` options that the config file (`xcmutate.yml`) can hold, under `run` (for every run) and under `profiles.<name>`
/// (with `run --profile <name>`). This table is the one place where a key of the file and a command-line option are
/// tied together; a unit test checks every option against `run --help`.
///
/// A value is turned into the option it stands for and handed to the same parser as the command line, so a value
/// from the file is checked and recorded exactly like one typed (it is part of what `--resume` compares). The order:
/// the command line, then the profile, then `run`, then the defaults. An option given on the command line replaces
/// the file's value of that key (for a repeatable option, all of its values).
public enum RunProfile {
    public enum Kind: Sendable, Equatable {
        /// `"key": "value"` → `--option value`
        case string
        /// `"key": ["a", "b"]` (or one string) → `--option a --option b`
        case strings
        /// `"key": true` → `--option`; false gives nothing
        case flag
        /// `"key": 12` → `--option 12`
        case number
        /// `"sharedProcess": true | false | "auto"` (`--shared-process`, `--shared-process off`, `--shared-process auto`)
        case sharedProcess
    }

    public struct Key: Sendable, Equatable {
        public var name: String
        public var option: String
        public var kind: Kind
        /// A path: a leading `~/` is the home directory (a shell does that on the command line, the file needs it
        /// here), and a relative path is relative to the directory of the config file (the root), wherever the run is
        /// started from.
        public var isPath = false
        /// Other spellings of the option on the command line (`--baseline` for `--baseline-report`). The config key
        /// and `option`, the name in the settings of a run and of a plan, stay the same.
        public var aliases: [String] = []

        /// Every spelling of the option on the command line, `option` first. `--shared-process auto` and `off` are
        /// also the flags that `XCMutate.rewrittenArguments` makes of them.
        public var spellings: [String] {
            kind == .sharedProcess ? [option, option + "-auto", option + "-off"] + aliases : [option] + aliases
        }
    }

    public static let keys: [Key] = [
        Key(name: "workspace", option: "--workspace", kind: .string),
        Key(name: "project", option: "--project", kind: .string),
        Key(name: "package", option: "--package", kind: .string),
        Key(name: "scheme", option: "--scheme", kind: .string),
        Key(name: "runner", option: "--runner", kind: .string),
        Key(name: "destination", option: "--destination", kind: .strings),
        Key(name: "testPlan", option: "--test-plan", kind: .string),
        Key(name: "onlyTesting", option: "--only-testing", kind: .strings),
        Key(name: "skipTesting", option: "--skip-testing", kind: .strings),
        Key(name: "onlyTestConfiguration", option: "--only-test-configuration", kind: .strings),
        Key(name: "buildArg", option: "--build-arg", kind: .strings),
        Key(name: "packageCache", option: "--package-cache", kind: .string, isPath: true),
        Key(name: "since", option: "--since", kind: .string),
        Key(name: "selectTests", option: "--select-tests", kind: .string),
        Key(name: "impactMap", option: "--impact-map", kind: .string, isPath: true),
        Key(name: "writeImpactMap", option: "--write-impact-map", kind: .string, isPath: true),
        Key(name: "sharedProcess", option: "--shared-process", kind: .sharedProcess),
        Key(name: "workers", option: "--workers", kind: .number),
        Key(name: "confirmKills", option: "--confirm-kills", kind: .string),
        Key(name: "failUnder", option: "--fail-under", kind: .number),
        Key(name: "failOnSurvived", option: "--fail-on-survived", kind: .flag),
        Key(name: "baselineReport", option: "--baseline-report", kind: .string, isPath: true, aliases: ["--baseline"]),
        Key(name: "history", option: "--history", kind: .string, isPath: true),
        Key(name: "stopWhenGateDecided", option: "--stop-when-gate-decided", kind: .flag),
        Key(name: "timeLimit", option: "--time-limit", kind: .string),
        Key(name: "maxMutants", option: "--max-mutants", kind: .number),
        Key(name: "reporter", option: "--reporter", kind: .strings),
        Key(name: "report", option: "--report", kind: .strings),
        Key(name: "workDir", option: "--work-dir", kind: .string, isPath: true),
        Key(name: "cleanUnusedAfter", option: "--clean-unused-after", kind: .number),
    ]

    /// Keys that the file cannot hold, with their options: the option runs a shell command, and a file in the
    /// repository must not be able to make the tool run one (SECURITY.md). `init` of 0.19.0 to 0.21.0 wrote
    /// `prepare` into `run`, and those versions ran it: a file that has the key stops the run before anything is
    /// run, instead of being ignored, so that the build does not fail later for a step that was left out.
    static let commandLineOnlyKeys: [String: String] = ["prepare": "--prepare"]

    /// Keys of the common `run` options that `--retry-unresolved` leaves out: they choose mutants, or judge the score
    /// of a selection of the project, while its mutants are the gaps of an earlier report.
    /// (`stopWhenGateDecided` goes with them, also from a profile: without `failUnder` it may have no gate left, which
    /// is refused.)
    static let retrySelectionKeys: Set<String> = ["since", "maxMutants", "failUnder", "stopWhenGateDecided"]

    /// Values that make verdicts weaker, which the file cannot hold (the command line still can). As with
    /// `--no-recheck-survivors` and `--trust-shared-survivors`, which have no key at all, weakening the evidence has
    /// to be asked for where the run is started.
    static let weakeningValues: [String: Set<String>] = [
        "confirmKills": [KillConfirmation.none.rawValue],
    ]

    /// The source of a destination that came from neither the command line nor the file: the default of the GitHub
    /// Action (`actionDefaultDestinationVariable`).
    public static let actionDefaultSource = "the default of the GitHub Action"
    /// Set by the GitHub Action when it passes no destination (a profile and no input destination): the destination
    /// to use when neither the command line nor the config file names one. Not a public option.
    public static let actionDefaultDestinationVariable = ToolNaming.environmentPrefix + "ACTION_DEFAULT_DESTINATION"

    /// The options of a command line: the arguments before the first standalone `--`. What follows it are files,
    /// whatever they are named (`--since=Example.swift`), and never replace a value of the file.
    public static func optionTokens<C: Collection<String>>(_ arguments: C) -> C.SubSequence {
        arguments.prefix { $0 != "--" }
    }

    /// Whether the options of `arguments` (before a standalone `--`) give `key`, in any of its spellings, with a
    /// separate value (`--baseline new.json`) or an attached one (`--baseline=new.json`).
    public static func gives<C: Collection<String>>(_ key: Key, in arguments: C) -> Bool {
        let spellings = key.spellings
        return optionTokens(arguments).contains { argument in spellings.contains { argument == $0 || argument.hasPrefix($0 + "=") } }
    }

    /// The values that the options of `arguments` (before a standalone `--`) give for `key`, in any of its spellings,
    /// in order: the argument after a spelling, or what follows `=` in one argument. A flag has none.
    public static func values<C: Collection<String>>(of key: Key, in arguments: C) -> [String] {
        let options = Array(optionTokens(arguments))
        let spellings = key.spellings
        var values: [String] = []
        var index = 0
        while index < options.count {
            let argument = options[index]
            if spellings.contains(argument) {
                if key.kind != .flag, key.kind != .sharedProcess, index + 1 < options.count {
                    values.append(options[index + 1])
                    index += 2
                    continue
                }
            } else if let spelling = spellings.first(where: { argument.hasPrefix($0 + "=") }) {
                values.append(String(argument.dropFirst(spelling.count + 1)))
            }
            index += 1
        }
        return values
    }

    /// The key whose config name is `name`.
    public static func key(named name: String) -> Key? {
        keys.first { $0.name == name }
    }

    /// `expansion` with the Action's default destination added, when the command line `given` and the file name none.
    public static func withActionDefaultDestination(_ expansion: Expansion, given: [String], environment: [String: String]) -> Expansion {
        guard let value = environment[actionDefaultDestinationVariable], !value.isEmpty, expansion.values["destination"] == nil,
              let destination = key(named: "destination"), !gives(destination, in: given) else { return expansion }
        var result = expansion
        result.arguments += ["--destination", value]
        result.values["destination"] = value
        result.defaults["destination"] = actionDefaultSource
        return result
    }

    /// The record of the run options for the report: the keys of the file, the keys the command line replaced, and
    /// the values that came from neither (`defaults`). nil when there is none of them.
    public static func settings(of expansion: Expansion) -> RunReport.Settings? {
        guard !expansion.sources.isEmpty || !expansion.overridden.isEmpty || !expansion.defaults.isEmpty else { return nil }
        func record(_ sources: [String: String]) -> [String: RunReport.Settings.Setting] {
            Dictionary(uniqueKeysWithValues: sources.map { key, source in (key, .init(value: expansion.values[key] ?? "", source: source)) })
        }
        return RunReport.Settings(file: expansion.file, profile: expansion.profile, fromFile: record(expansion.sources),
                                  overriddenByCommandLine: expansion.overridden,
                                  defaults: expansion.defaults.isEmpty ? nil : record(expansion.defaults))
    }

    /// The line printed at the start of a run: the keys of the file with their values and where they came from, the
    /// keys the command line replaced, and the values that came from neither. nil when there is none of them.
    public static func summary(of expansion: Expansion) -> String? {
        guard !expansion.sources.isEmpty || !expansion.overridden.isEmpty || !expansion.defaults.isEmpty else { return nil }
        func list(_ sources: [String: String]) -> String {
            sources.keys.sorted().map { "\($0)=\(expansion.values[$0] ?? "") (\(sources[$0] ?? ""))" }.joined(separator: ", ")
        }
        var line = "settings from \(URL(fileURLWithPath: expansion.file ?? "").lastPathComponent): \(expansion.sources.isEmpty ? "none" : list(expansion.sources))"
        if !expansion.overridden.isEmpty { line += "; the command line replaced \(expansion.overridden.joined(separator: ", "))" }
        if !expansion.defaults.isEmpty { line += "; defaults: \(list(expansion.defaults))" }
        return line
    }

    /// Why a run of `expansion` stops before it starts when its file has `since: null` and the command line gives
    /// neither `--since` nor what else chooses the mutants (files, `--only`, `--retry-unresolved`): how to give the
    /// base, how to keep it in the file, and how to mutate every file on purpose. nil when the file names no such key.
    public static func requiredBaseMessage(_ expansion: Expansion, command: String) -> String? {
        guard let source = expansion.requiredBase else { return nil }
        let file = URL(fileURLWithPath: expansion.file ?? MutatorConfig.defaultName).lastPathComponent
        let profile = expansion.profile.map { " --profile \($0)" } ?? ""
        let place = source == "config" ? "`run`" : "`profiles.\(expansion.profile ?? "")`"
        let keep = ConfigFile.format(of: URL(fileURLWithPath: file)) == .json ? "\"since\": \"origin/<branch>\"" : "since: origin/<branch>"
        return "`since` of \(place) in \(file) is null: these options mutate the lines changed since a base that the file does not name (init writes null when it finds no default branch), so \(command == "run" ? "nothing was run" : "\(command) proposes no run"). Give the branch that the change will be merged into: \(ToolInfo.name) \(command)\(profile) --since origin/<branch> (the GitHub Action gives the pull request's base by itself). To keep it, write it in \(place) of \(file) in place of null (\(keep)). To mutate every file on purpose, \(source == "config" ? "name the files, or take `since: null` out of `run` (it applies to every run, with a profile or without)" : "run without\(profile), or name the files")."
    }

    /// The arguments for one value: `--option value`, or `--option=value` when the value starts with `-` (the
    /// parser would take `-quiet` for an option of its own; the help of `--build-arg` asks for this form).
    static func arguments(_ option: String, _ value: String) -> [String] {
        value.hasPrefix("-") ? ["\(option)=\(value)"] : [option, value]
    }

    /// For a value that was read as a number or a boolean where a string is wanted (`timeLimit: 90`, `since: 1234567`):
    /// how to write it as a string.
    static func quoteHint(_ name: String, _ value: Any, _ url: URL) -> String {
        guard let number = value as? NSNumber else {
            if let list = value as? [Any], let first = list.first(where: { $0 is NSNumber }) as? NSNumber { return quoteHint(name, first, url) }
            return ""
        }
        let text = Platform.isBoolean(number) ? (number.boolValue ? "true" : "false") : number.stringValue
        return ConfigFile.format(of: url) == .json ? "; write it in quotes: \"\(name)\": \"\(text)\"" : "; write it in quotes: \(name): \"\(text)\""
    }

    /// `~/…` with the home directory put in.
    static func expandingHome(_ path: String) -> String {
        path == "~" || path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
    }

    /// A path of the file as the run takes it: the home directory put in, and a relative path made absolute from the
    /// directory of the config file.
    static func resolvedPath(_ path: String, configDirectory: URL) -> String {
        let expanded = expandingHome(path)
        if expanded.hasPrefix("/") { return expanded }
        return URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: configDirectory.path, isDirectory: true)).standardizedFileURL.path
    }

    /// What the file contributed: the arguments to put before the command line's, where each key came from, and
    /// problems (unknown keys; a key of the wrong type stops the run).
    public struct Expansion: Sendable, Equatable {
        public var arguments: [String] = []
        /// Key → "profile <name>" or "config" (only the keys that were used).
        public var sources: [String: String] = [:]
        /// Key → where the value came from, for values that came from neither the command line nor the file
        /// (`actionDefaultSource`).
        public var defaults: [String: String] = [:]
        /// Key → its value as text, for the record of the run.
        public var values: [String: String] = [:]
        /// Keys of the file that the command line replaced.
        public var overridden: [String] = []
        public var warnings: [String] = []
        public var profile: String?
        public var file: String?
        /// Where `since: null` came from ("profile <name>" or "config"), when the command line gives no `--since`:
        /// the file asks for a base that it does not name (`init` writes it so when it found no default branch).
        /// `run` and `plan` then ask for the base instead of mutating every file (`requiredBaseMessage`).
        public var requiredBase: String?

        public init() {}
    }

    public struct Failure: Error, CustomStringConvertible, Equatable {
        public var description: String
    }

    /// The arguments for the `run` options of the config file at `url` (common `run` and profile `profile`) that the
    /// command line `given` does not set itself (in its options before a standalone `--`). Errors and warnings end with where the keys are documented.
    public static func expand(configAt url: URL, profile: String?, given: [String]) throws -> Expansion {
        let link = "see \(ConfigFile.runOptionsDocumentation)"
        do {
            var result = try expandUnlinked(configAt: url, profile: profile, given: given)
            result.warnings = result.warnings.map { "\($0); \(link)" }
            return result
        } catch let failure as Failure {
            throw Failure(description: "\(failure.description); \(link)")
        }
    }

    static func expandUnlinked(configAt url: URL, profile: String?, given: [String]) throws -> Expansion {
        let given = optionTokens(given)
        var result = Expansion()
        result.profile = profile
        guard FileManager.default.fileExists(atPath: url.path) else {
            if let profile { throw Failure(description: "--profile \(profile): there is no config file at \(url.path)") }
            return result
        }
        let top: [String: Any]
        do {
            guard let found = try ConfigFile.object(at: url) else { return result }
            top = found
        } catch {
            throw Failure(description: "\(error)")
        }
        result.file = url.path
        var merged: [String: (value: Any, source: String)] = [:]
        // A key whose children are all commented out is null in YAML: nothing, as an empty object
        if let common = top["run"], !(common is NSNull) {
            guard let object = common as? [String: Any] else { throw Failure(description: "\(url.lastPathComponent): `run` must be an object") }
            for (key, value) in object { merged[key] = (value, "config") }
        }
        if let profile {
            guard let profiles = top["profiles"] as? [String: Any], let chosen = profiles[profile] else {
                let names = ((top["profiles"] as? [String: Any])?.keys.sorted() ?? []).joined(separator: ", ")
                throw Failure(description: "--profile \(profile): \(url.lastPathComponent) has no such profile (profiles: \(names.isEmpty ? "none" : names))")
            }
            guard let object = chosen is NSNull ? [:] : chosen as? [String: Any] else { throw Failure(description: "\(url.lastPathComponent): `profiles.\(profile)` must be an object") }
            for (key, value) in object { merged[key] = (value, "profile \(profile)") }
        }
        if let profiles = top["profiles"], !(profiles is [String: Any]), !(profiles is NSNull) {
            throw Failure(description: "\(url.lastPathComponent): `profiles` must be an object of profiles by name")
        }
        let byName = Dictionary(uniqueKeysWithValues: keys.map { ($0.name, $0) })
        for name in merged.keys.sorted() {
            guard let (value, source) = merged[name] else { continue }
            if ConfigFile.isComment(name, in: url) { continue }
            if let option = commandLineOnlyKeys[name] {
                let command = (value as? String).map(GitOwnership.shellQuoted) ?? "'<command>'"
                throw Failure(description: "\(url.lastPathComponent): `\(name)` (\(source)) is not read, and nothing was run: \(option) runs a shell command, so it can be given only on the command line, and a file in the repository cannot make the tool run one (SECURITY.md). init of versions 0.19.0 to 0.21.0 wrote this key. Remove it from the file and give the command to run: \(option) \(command)")
            }
            guard let key = byName[name] else {
                result.warnings.append("\(url.lastPathComponent): unknown run option `\(name)` in \(source == "config" ? "`run`" : "`profiles.\(profile ?? "")`") is ignored (known: \(keys.map(\.name).joined(separator: ", ")))")
                continue
            }
            if let weak = weakeningValues[name], let text = value as? String, weak.contains(text.lowercased()) {
                throw Failure(description: "\(url.lastPathComponent): `\(name)` (\(source)) cannot be \"\(text)\": it makes verdicts weaker (a failing run would count as a kill without the tests passing again without mutants), so it can be given only on the command line (\(key.option) \(text))")
            }
            // The common `run` options apply to every run; `--retry-unresolved` chooses its mutants itself, and a
            // selection there (a project whose every run is a run of changed lines) would make it impossible to use.
            // A profile is asked for by name: its selection is refused with the option, as one on the command line
            if source == "config" && retrySelectionKeys.contains(name) || name == "stopWhenGateDecided",
               given.contains(where: { $0 == "--retry-unresolved" || $0.hasPrefix("--retry-unresolved=") }) {
                result.overridden.append(name)
                result.warnings.append("\(url.lastPathComponent): `\(name)` (\(source)) is not used with --retry-unresolved, whose mutants are the gaps of an earlier report, not a selection of the project")
                continue
            }
            if gives(key, in: given) {
                result.overridden.append(name)
                continue
            }
            // `since: null` asks for a base: the run needs `--since` (or files, `--only`, `--retry-unresolved`)
            if name == "since", value is NSNull {
                result.requiredBase = source
                continue
            }
            let place = "\(url.lastPathComponent): `\(name)` (\(source))"
            switch key.kind {
            case .string:
                guard var text = value as? String else { throw Failure(description: "\(place) must be a string\(Self.quoteHint(name, value, url))") }
                if key.isPath { text = resolvedPath(text, configDirectory: url.deletingLastPathComponent()) }
                result.arguments += arguments(key.option, text)
                result.values[name] = text
            case .strings:
                let list: [String]
                if let text = value as? String { list = [text] } else if let array = value as? [String] { list = array } else {
                    throw Failure(description: "\(place) must be a string or an array of strings\(Self.quoteHint(name, value, url))")
                }
                for item in list { result.arguments += arguments(key.option, key.isPath ? resolvedPath(item, configDirectory: url.deletingLastPathComponent()) : item) }
                result.values[name] = list.joined(separator: ", ")
            case .flag:
                guard let number = value as? NSNumber, Platform.isBoolean(number) else {
                    throw Failure(description: "\(place) must be true or false")
                }
                if number.boolValue { result.arguments.append(key.option) }
                result.values[name] = String(number.boolValue)
            case .number:
                guard let number = value as? NSNumber, !Platform.isBoolean(number) else { throw Failure(description: "\(place) must be a number") }
                // Beyond what a Double holds exactly, `intValue` would be some other number
                guard number.doubleValue.isFinite, abs(number.doubleValue) <= 9_007_199_254_740_991 else { throw Failure(description: "\(place): the number \(number) is out of range") }
                let text = number.doubleValue == number.doubleValue.rounded() ? String(number.intValue) : number.stringValue
                result.arguments += [key.option, text]
                result.values[name] = text
            case .sharedProcess:
                if let text = value as? String, text == "auto" {
                    result.arguments.append("--shared-process-auto")
                    result.values[name] = "auto"
                } else if let number = value as? NSNumber, Platform.isBoolean(number) {
                    // false is `--shared-process off`: without an option the run decides as with "auto"
                    result.arguments.append(number.boolValue ? "--shared-process" : "--shared-process-off")
                    result.values[name] = String(number.boolValue)
                } else {
                    throw Failure(description: "\(place) must be true, false or \"auto\"")
                }
            }
            result.sources[name] = source
        }
        return result
    }
}
