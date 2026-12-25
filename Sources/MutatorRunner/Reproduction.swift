import Foundation
import MutatorCore

extension RunReport {
    /// The arguments with which `show`, `apply` and `run --only` find this run's mutants again and build and test as
    /// the run did. The reports turn them into commands for the first findings (`ReproductionText`).
    public struct Reproduction: Codable, Sendable, Equatable {
        /// Arguments that `show`, `apply` and `run` take alike and that decide which mutants exist and what their keys
        /// are: `--root`, `--config`, the operators, `--arid`, `--max-switches-per-expression`.
        public var mutantArguments: [String]
        /// Arguments of `run` that say what is built and tested: the project, the scheme, the destination, the tests,
        /// the build. A value that came from the `run` object of the config file is left out (the file gives it again);
        /// one that came from a profile or from the GitHub Action's default is written out.
        public var projectArguments: [String]
        /// The directory the run was started from, relative to the root ("" for the root itself), which relative paths
        /// in the arguments are relative to. nil when it was outside the root.
        public var directory: String?
        /// What another machine has to put in itself, one sentence each (a simulator that the run named by its UDID).
        public var replaced: [String]?

        public init(mutantArguments: [String], projectArguments: [String], directory: String?, replaced: [String]? = nil) {
            self.mutantArguments = mutantArguments
            self.projectArguments = projectArguments
            self.directory = directory
            self.replaced = replaced
        }

        /// One option of the run, with the key of the config file that can hold it (nil when the file cannot).
        public struct Option: Sendable {
            public var key: String?
            public var option: String
            /// The values; empty for a flag that is on. An option that is off or has no value is not given at all.
            public var values: [String]
            public var isFlag: Bool

            public init(key: String? = nil, option: String, values: [String]) {
                self.key = key
                self.option = option
                self.values = values
                self.isFlag = false
            }

            public static func flag(_ option: String) -> Option {
                var flag = Option(option: option, values: [])
                flag.isFlag = true
                return flag
            }
        }

        /// The placeholder for a destination that names a simulator by its UDID, which exists on that machine only.
        public static let destinationPlaceholder = "id=<UDID of your simulator>"

        /// - Parameters:
        ///   - project: the options that say what is built and tested, with their values as the run took them.
        ///   - mutant: the options that decide which mutants exist.
        ///   - sources: `RunReport.Settings.fromFile` as key → source; a key whose source is `config` (the `run`
        ///     object of the file) is not written out.
        public static func make(project: [Option], mutant: [Option], sources: [String: String], directory: String?) -> Reproduction {
            var replaced: [String] = []
            func arguments(_ options: [Option], skippingFile: Bool) -> [String] {
                var result: [String] = []
                for option in options {
                    if skippingFile, let key = option.key, sources[key] == "config" { continue }
                    if option.isFlag {
                        result.append(option.option)
                        continue
                    }
                    for value in option.values {
                        var value = value
                        if option.option == "--destination", value.lowercased().hasPrefix("id=") {
                            value = destinationPlaceholder
                            replaced.append("--destination: the run used a simulator by its UDID, which exists on that machine only; give one of yours (`xcrun simctl list devices`).")
                        }
                        result += RunProfile.arguments(option.option, value)
                    }
                }
                return result
            }
            let projectArguments = arguments(project, skippingFile: true)
            return Reproduction(mutantArguments: arguments(mutant, skippingFile: false), projectArguments: projectArguments,
                                directory: directory, replaced: replaced.isEmpty ? nil : Array(Set(replaced)).sorted())
        }
    }
}

/// A word for a POSIX shell: as it is when it holds only characters that no shell treats specially, else in single
/// quotes (a single quote inside becomes `'\''`). Keys hold `<top>`, `(`, `:`, `#` and may hold spaces.
enum ShellWord {
    static let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./:=@%+,")

    static func quoted(_ word: String) -> String {
        if !word.isEmpty, word.allSatisfy({ plain.contains($0) }) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(_ words: [String]) -> String { words.map(quoted).joined(separator: " ") }
}

/// The text of the reports about a finding's evidence and about how to look at it again.
enum ReproductionText {
    /// `show` for one key, with the options that decide which mutants exist.
    static func show(_ key: String, _ reproduction: RunReport.Reproduction?) -> String {
        // A key that starts with "-" would be read as an option
        ShellWord.command([ToolInfo.name, "show"] + (reproduction?.mutantArguments ?? []) + (key.hasPrefix("-") ? ["--", key] : [key]))
    }

    /// `run --only` for the keys, one argument pair per line after the first, joined with backslashes.
    static func run(_ keys: [String], _ reproduction: RunReport.Reproduction) -> String {
        var lines = [ShellWord.command([ToolInfo.name, "run"] + reproduction.projectArguments + reproduction.mutantArguments)]
        for key in keys { lines.append("  --only " + ShellWord.quoted(key)) }
        return lines.joined(separator: " \\\n")
    }

    /// A Markdown code fence longer than any run of backticks in `text` (a Swift name can be in backticks).
    static func fence(for text: String) -> String {
        String(repeating: "`", count: max(3, longestBacktickRun(text) + 1))
    }

    static func longestBacktickRun(_ text: String) -> Int {
        var longest = 0, current = 0
        for character in text {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }

    /// `text` as inline code, with enough backticks around it (and spaces when it starts or ends with one).
    static func inlineCode(_ text: String) -> String {
        let ticks = String(repeating: "`", count: longestBacktickRun(text) + 1)
        let padded = text.hasPrefix("`") || text.hasSuffix("`") ? " \(text) " : text
        return ticks + padded + ticks
    }

    static func codeBlock(_ text: String) -> [String] {
        let fence = fence(for: text)
        return [fence + "sh", text, fence]
    }

    /// The tests that the baseline ran, as a phrase ("all tests of the scheme", "the tests of --only-testing A, B").
    static func selection(_ selection: RunReport.TestSelection?) -> String {
        guard let selection else { return "the selected tests" }
        let skipped = (selection.skipTesting ?? []).isEmpty ? "" : " less --skip-testing"
        if selection.chosenPerShard == true { return "the tests that --select-tests auto chose in this mutant's shard\(skipped)" }
        if selection.onlyTesting.isEmpty { return "all tests of the scheme\(skipped)" }
        let names = selection.onlyTesting.prefix(3).joined(separator: ", ") + (selection.onlyTesting.count > 3 ? " and \(selection.onlyTesting.count - 3) more" : "")
        let chosen: String
        switch selection.mode {
        case "auto": chosen = "the tests that --select-tests auto chose"
        case "impact": chosen = "the suites that --select-tests impact chose"
        default: chosen = "the tests of --only-testing"
        }
        return "\(chosen) (\(names))\(skipped)"
    }

    /// What the run knows about which tests execute the mutated code, labelled with where it comes from. Nothing is
    /// inferred: without the baseline's record, it says that the record is missing.
    /// - Parameter markdown: test names in backticks.
    static func reach(_ result: MutantResult, _ report: RunReport, markdown: Bool, limit: Int = 3) -> String {
        if result.status == .notReached {
            return "Not reached: the run without mutants ran \(selection(report.testSelection)), and none of them executed this code."
        }
        guard let tests = result.coveredBy, !tests.isEmpty else {
            let how = report.testSelection?.mode == "reach" ? ""
                : report.testSelection?.reachUnavailable == true ? " (`--select-tests reach`, which records it, is not available on Linux)"
                : " (`--select-tests reach` records it)"
            return "Which tests execute this code was not recorded in this run\(markdown ? how : how.replacingOccurrences(of: "`", with: ""))."
        }
        let names = tests.prefix(limit).map { markdown ? "`\($0)`" : $0 }.joined(separator: ", ")
        let more = tests.count > limit ? " and \(tests.count - limit) more" : ""
        return "Reach (recorded in the run without mutants): \(tests.count == 1 ? "1 test executes" : "\(tests.count) tests execute") this code: \(names)\(more)."
    }

    /// Where the commands are to be run, and which code they expect.
    static func checkout(_ report: RunReport) -> String {
        let place: String
        switch report.reproduction?.directory {
        case .some(""): place = "From the top of a checkout"
        case let .some(directory): place = "From the directory `\(directory)` of a checkout"
        case .none: place = "From the directory the run was started in, in a checkout"
        }
        let commit = report.commit.map { " of the tested commit `\($0.sha.prefix(10))`\($0.dirty ? " (the run also had uncommitted changes)" : $0.configChanged == true ? " (the run also read a config file with uncommitted changes, which the commit does not have)" : "")" } ?? " of the tested code"
        return "\(place)\(commit). A `pull_request` workflow tests GitHub's merge of the branch into its base; on the branch itself a key still matches while the code of its declaration is the same."
    }
}
