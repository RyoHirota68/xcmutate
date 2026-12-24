import Foundation
import MutatorCore

/// `run --retry-unresolved <report.json>`: the gaps of an earlier JSON report (its Survived and NotReached mutants)
/// run again against the current tests, and what became of each of them.
///
/// The mutants are found again by their stable keys alone, as with `--only`: a key that the current sources do not
/// give is a gap without a current match, with the reason that can be observed (the file is gone, excluded now, could
/// not be mutated, its operator is off), never one that was fixed. A gap counts as detected now only when the current
/// run detected the mutant with that key.
public enum RetryUnresolved {
    /// What the earlier report says.
    public struct Source: Sendable, Equatable {
        /// The Survived and NotReached mutants, one per key, in the order of the keys.
        public var gaps: [Gap] = []
        /// Keys that the earlier report holds more than once (a merged report, or a report written by hand): counted once.
        public var duplicateKeys = 0
        /// Mutants that the earlier report gives as Accepted: they are not gaps, and are not run again.
        public var acceptedThen = 0
        /// The earlier report's scope (`all`, `files`, `diff`, `only`, `retry`).
        public var scope: String?
        public var commit: String?
        public var toolVersion: String?
        /// The root of the earlier run, as its report gives it (an absolute path on the machine that made it).
        public var root: String?
        /// What the earlier run did not examine, one line per kind: those mutants are not gaps of that report and are
        /// not run again.
        public var notExaminedThen: [String] = []
        /// The earlier report says that its files were given (`filesGiven`, also with `--since`).
        public var filesGiven = false
        /// The earlier report has the field `filesGiven` (written since the version that added `--retry-unresolved`).
        public var filesGivenKnown = false
        /// The earlier run was given its files or keys (scope `files` or `only`, or `filesGiven`; a recheck's report
        /// has `filesGiven` when its own earlier report named its files): an `exclude` pattern did not leave them out
        /// then, and does not now.
        /// A report of changed lines from an earlier version does not say whether files were given: its files are taken
        /// as named, so that a pattern does not leave out a file that run was given.
        public var namedFiles: Bool { filesGiven || scope == "files" || scope == "only" || (scope == "diff" && !filesGivenKnown) }
    }

    public struct Gap: Codable, Sendable, Equatable {
        public var key: String
        public var file: String
        public var line: Int?
        /// Survived or NotReached.
        public var status: String
    }

    public enum Outcome: String, Codable, Sendable, CaseIterable {
        /// The current run detected the mutant with the key (Killed, Crash, Timeout).
        case detected
        /// The current run did not detect it (Survived, NotReached).
        case stillUndetected
        /// Undetected, and listed in the accepted file now (Accepted).
        case acceptedSince
        /// The key gives a mutant now, but the run has no verdict for it (CompileError, NotActivated, RunnerError, or
        /// not run before the run was stopped).
        case inconclusive
        /// The current sources give no mutant with the key.
        case noCurrentMatch
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var key: String
        public var file: String
        /// The status and line in the earlier report.
        public var earlierStatus: String
        public var earlierLine: Int?
        /// The status and line in this run; nil when the mutant has no result here.
        public var status: String?
        public var line: Int?
        public var outcome: Outcome
        /// Why the gap has no verdict or no match: what could be observed.
        public var reason: String?
        public var killedBy: [String]?
    }

    public struct Summary: Codable, Sendable, Equatable {
        /// The earlier report, as given on the command line.
        public var report: String
        public var earlierScope: String?
        public var earlierCommit: String?
        public var earlierToolVersion: String?
        /// The earlier report's root, when it is not this run's: its paths and keys are relative to it.
        public var earlierRoot: String?
        /// The number of different gaps in the earlier report; every one has one entry.
        public var gaps: Int
        public var counts: [String: Int]
        public var duplicateKeys: Int
        public var acceptedThen: Int
        public var notExaminedThen: [String]
        public var entries: [Entry]
    }

    public enum ReadError: Error, CustomStringConvertible, Equatable {
        case notJSON
        case notAReport
        case keyVersion(found: Int, tool: String?)
        case unsafePath(String)
        case controlCharacters(String)

        public var description: String {
            switch self {
            case .notJSON: "not a JSON file"
            case .notAReport: "not a \(ToolInfo.name) JSON report (no `results` array, or no `keyVersion`)"
            case let .keyVersion(found, tool):
                "the report was written\(tool.map { " by \(ToolInfo.name) \($0)" } ?? "") with stable keys of scheme \(found); this version uses scheme \(MutantKeyScheme.version), and keys of different schemes never match. Make the earlier report again with this version, or name the mutants with --only"
            case let .unsafePath(path):
                "the report names the file \(path), which is not a path inside the root (absolute, or with a `..` component); a report of this tool names files relative to its root"
            case let .controlCharacters(file):
                "the report names the file \(oneLine(file) ?? ""), whose path holds a line break or another control character; --retry-unresolved does not take such a path (name its mutants with --only)"
            }
        }
    }

    /// Reads the gaps of an earlier JSON report. A report of any scope is taken (a run of changed lines too): only
    /// its own Survived and NotReached are rechecked.
    public static func read(_ data: Data) throws -> Source {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) } catch { throw ReadError.notJSON }
        guard let json = object as? [String: Any], let results = json["results"] as? [Any], let keyVersion = json["keyVersion"] as? Int else {
            throw ReadError.notAReport
        }
        let toolVersion = (json["tool"] as? [String: Any])?["version"] as? String
        guard keyVersion == MutantKeyScheme.version else { throw ReadError.keyVersion(found: keyVersion, tool: toolVersion) }
        var source = Source()
        // Shown in the reports only: one line each
        source.scope = oneLine(json["scope"] as? String)
        source.commit = oneLine((json["commit"] as? [String: Any])?["sha"] as? String)
        source.toolVersion = oneLine(toolVersion)
        source.root = oneLine(json["root"] as? String)
        source.filesGiven = json["filesGiven"] as? Bool == true
        source.filesGivenKnown = json["filesGiven"] is Bool
        var byKey: [String: Gap] = [:]
        /// Results without a verdict, by key, with the kind that names them
        var noVerdict: [(key: String, kind: String)] = []
        for case let result as [String: Any] in results {
            guard let status = result["status"] as? String, let mutant = result["mutant"] as? [String: Any], let key = mutant["key"] as? String else {
                throw ReadError.notAReport
            }
            switch status {
            case MutantStatus.survived.rawValue, MutantStatus.notReached.rawValue:
                if byKey[key] != nil { source.duplicateKeys += 1; continue }
                let file = mutant["file"] as? String ?? String(key[..<(key.range(of: "::")?.lowerBound ?? key.endIndex)])
                // The file is read and its instrumented form written under the root and the work copy: a report (an
                // artifact of another job, say) must not name a place outside them, nor hold text that breaks lines
                try check(key: key, file: file)
                byKey[key] = Gap(key: key, file: normalized(file), line: (mutant["start"] as? [String: Any])?["line"] as? Int, status: status)
            case MutantStatus.accepted.rawValue:
                source.acceptedThen += 1
            case MutantStatus.runnerError.rawValue, MutantStatus.notActivated.rawValue:
                noVerdict.append((key, status))
            case MutantStatus.compileError.rawValue where result["collateral"] as? Bool == true:
                // Removed with their whole declaration, whose instrumented form did not compile: never judged
                noVerdict.append((key, "CompileError with the declaration"))
            default:
                break
            }
        }
        // A recheck's own report: its gaps without a current match or without a verdict have no result of their own
        // (or one without a verdict), and are still gaps
        var carried = Set<String>()
        if source.scope == "retry", let entries = (json["retry"] as? [String: Any])?["entries"] as? [Any] {
            for case let entry as [String: Any] in entries {
                guard let outcome = entry["outcome"] as? String, outcome == Outcome.noCurrentMatch.rawValue || outcome == Outcome.inconclusive.rawValue else { continue }
                guard let key = entry["key"] as? String, let file = entry["file"] as? String, let status = entry["earlierStatus"] as? String else { throw ReadError.notAReport }
                guard status == MutantStatus.survived.rawValue || status == MutantStatus.notReached.rawValue else { throw ReadError.notAReport }
                try check(key: key, file: file)
                carried.insert(key)
                if byKey[key] == nil { byKey[key] = Gap(key: key, file: normalized(file), line: entry["earlierLine"] as? Int, status: status) }
            }
        }
        source.gaps = byKey.values.sorted { $0.key < $1.key }
        let pending = ((json["pendingKeys"] as? [String]) ?? []).filter { !carried.contains($0) }.count
        if pending > 0 {
            let why = json["timeLimitReached"] as? Bool == true ? "the time limit was reached" : json["gateDecidedEarly"] as? Bool == true ? "the gate was decided early" : "the run was interrupted"
            source.notExaminedThen.append("\(pending) mutants were not run (\(why))")
        }
        if let sampling = json["sampling"] as? [String: Any] {
            if let omitted = (sampling["omittedKeys"] as? [String])?.count {
                if omitted > 0 { source.notExaminedThen.append("\(omitted) mutants were left out of a sample (--max-mutants)") }
            } else {
                source.notExaminedThen.append("the run was a sample (--max-mutants) whose left-out mutants the report does not list")
            }
        }
        if let shard = json["shard"] as? [String: Any], json["mergedShards"] == nil {
            source.notExaminedThen.append("the report is of shard \(shard["index"] as? Int ?? 0) of \(shard["count"] as? Int ?? 0) (--shard): the mutants of the other shards were not examined in it (`\(ToolInfo.name) merge` combines the shards)")
        }
        var kinds: [String: Int] = [:]
        for (key, kind) in noVerdict where !carried.contains(key) { kinds[kind, default: 0] += 1 }
        if !kinds.isEmpty {
            source.notExaminedThen.append("\(kinds.values.reduce(0, +)) mutants got no verdict (\(kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))")
        }
        // --only: keys that named no mutant then were never examined (a recheck's are among its gaps, carried above)
        if source.scope == "only" {
            let unknown = ((json["warnings"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["kind"] as? String }.filter { $0 == "unknownKey" }.count
            if unknown > 0 { source.notExaminedThen.append("\(unknown) keys given with --only named no mutant") }
        }
        // (In a recheck's report every file is a gap's, and its gaps were carried above as gaps without a match)
        if source.scope != "retry", let skipped = json["skippedFiles"] as? [String: Any], !skipped.isEmpty {
            source.notExaminedThen.append("\(skipped.count) files could not be mutated")
        }
        // A recheck's report: what the run before it did not examine is recorded in it only there
        if source.scope == "retry", let earlier = (json["retry"] as? [String: Any])?["notExaminedThen"] as? [String] {
            // Text of a report from elsewhere goes into the Markdown and comment reports: one plain line each
            source.notExaminedThen += earlier.prefix(20).map(plainLine)
        }
        return source
    }

    /// What became of each gap of `source` in `report`, the report of the run of their keys.
    ///
    /// - Parameter noMatchReason: for a key without a mutant in this run, what can be observed about it (its file
    ///   is gone, excluded, ...); nil when nothing is known beyond the missing key.
    public static func summarize(source: Source, reportPath: String, report: RunReport, noMatchReason: (Gap) -> String?) -> Summary {
        let otherRoot = source.root.flatMap { $0 == report.root ? nil : $0 }
        let results = Dictionary(report.results.map { ($0.mutant.key, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = Set(report.pendingKeys)
        var entries: [Entry] = []
        for gap in source.gaps {
            var entry = Entry(key: gap.key, file: gap.file, earlierStatus: gap.status, earlierLine: gap.line, status: nil, line: nil,
                              outcome: .noCurrentMatch, reason: nil, killedBy: nil)
            if let result = results[gap.key] {
                entry.status = result.status.rawValue
                entry.line = result.mutant.start.line
                switch result.status {
                case .killed, .crash, .timeout:
                    entry.outcome = .detected
                    entry.killedBy = result.killedBy.isEmpty ? nil : result.killedBy
                case .survived, .notReached:
                    entry.outcome = .stillUndetected
                case .accepted:
                    entry.outcome = .acceptedSince
                    entry.reason = "listed in the accepted file now, and not detected"
                case .compileError, .notActivated, .runnerError:
                    entry.outcome = .inconclusive
                    entry.reason = "no verdict in this run (\(result.status.rawValue)\(result.detail.map { ": \($0)" } ?? ""))"
                }
            } else if pending.contains(gap.key) {
                entry.outcome = .inconclusive
                entry.reason = "not run: \(report.timeLimitReached == true ? "the time limit was reached" : report.gateDecidedEarly == true ? "the gate was decided early" : "the run was interrupted") (--resume continues)"
            } else {
                entry.reason = noMatchReason(gap) ?? "no mutant of the current sources has this key: the mutated expression, its declaration or the file's path changed, or the mutant is ignored now. Disappearance is not detection"
            }
            entries.append(entry)
        }
        var counts: [String: Int] = [:]
        for outcome in Outcome.allCases { counts[outcome.rawValue] = entries.filter { $0.outcome == outcome }.count }
        return Summary(report: reportPath, earlierScope: source.scope, earlierCommit: source.commit, earlierToolVersion: source.toolVersion,
                       earlierRoot: otherRoot, gaps: entries.count, counts: counts, duplicateKeys: source.duplicateKeys, acceptedThen: source.acceptedThen,
                       notExaminedThen: source.notExaminedThen, entries: entries)
    }

    /// The reason for a key without a mutant that the selection of files and operators of this run explains.
    ///
    /// - Parameters:
    ///   - exists: whether the file exists under the root now.
    ///   - excluded: why the file is not mutated by default now (`test-code`, a pattern of `exclude`, ...); nil when it is.
    ///   - skipped: why the file could not be mutated in this run; nil when it could.
    ///   - operators: the operators that are on.
    public static func noMatchReason(gap: Gap, exists: Bool, excluded: String?, skipped: String?, operators: Set<String>) -> String? {
        if !exists { return "\(gap.file) does not exist as a file under the root of this run (deleted, renamed or moved, which gives new keys; or the earlier run had another --root, relative to which the report's paths are)" }
        if let excluded { return "\(gap.file) is not mutated in this run (\(excluded))" }
        if let skipped { return "\(gap.file) could not be mutated in this run (\(skipped))" }
        let parts = gap.key.components(separatedBy: "::")
        if parts.count >= 4, !operators.contains(parts[parts.count - 2]) { return "the operator \(parts[parts.count - 2]) is off now" }
        return nil
    }

    /// Refuses a file of a key or of a result that is not a path inside the root, or that holds control characters
    /// (which would break the lines of the reports and could start a workflow command on GitHub). The rest of a key
    /// may hold them (a declaration written over several lines, a name with a joiner): it is shown on one line.
    static func check(key: String, file: String) throws {
        let keyFile = String(key[..<(key.range(of: "::")?.lowerBound ?? key.endIndex)])
        for path in [file, keyFile] {
            if !lacksControlCharacters(path) { throw ReadError.controlCharacters(path) }
            if normalized(path).isEmpty || path.hasPrefix("/") || path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
                throw ReadError.unsafePath(path)
            }
        }
    }

    /// `file` without empty and `.` components: one file has one spelling in the targets of the run.
    static func normalized(_ file: String) -> String {
        file.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
    }

    /// Whether a component of `file` (relative to `root`) is a symbolic link, by `lstat` of each one.
    public static func passesThroughLink(_ file: String, under root: URL) -> Bool {
        var url = root
        for component in file.split(separator: "/") where component != "." {
            url.appendPathComponent(String(component))
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK { return true }
        }
        return false
    }

    static func lacksControlCharacters(_ text: String) -> Bool {
        !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }

    /// A key as text on one line (the text and Markdown reports, the warnings).
    public static func shown(key: String) -> String { oneLine(key) ?? key }

    /// `text` without control characters, on one line, whole (a key is copied from where it is shown): for the
    /// strings of a report from elsewhere.
    static func oneLine(_ text: String?) -> String? {
        text.map { String($0.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : Character($0) }) }
    }

    /// `text` as one line of at most 300 characters without control characters or the characters that Markdown or
    /// HTML give a meaning (a report from another job is not trusted to hold only the tool's own sentences).
    static func plainLine(_ text: String) -> String {
        let special = Set("<>`*_#[]|@\\!~&")
        let cleaned = String(text.unicodeScalars.map { scalar -> Character in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) ? " " : Character(scalar)
        }.filter { !special.contains($0) })
        return cleaned.count > 300 ? String(cleaned.prefix(300)) + "…" : cleaned
    }

    /// Why a recheck cannot stand for the whole question "are the earlier gaps closed", with the reason code of the
    /// agent report and the message of exit code 7: no gap got a verdict in a run that was not stopped, or the earlier
    /// run did not examine everything (its gaps are then not all the gaps). Empty: neither.
    public static func incompleteness(_ report: RunReport) -> [(reason: String, message: String)] {
        guard let retry = report.retry else { return [] }
        var found: [(reason: String, message: String)] = []
        if retry.gaps > 0, report.pendingKeys.isEmpty, retry.entries.allSatisfy({ $0.outcome == .noCurrentMatch || $0.outcome == .inconclusive }) {
            found.append(("retryNoVerdict", "--retry-unresolved: none of the \(retry.gaps) gaps of the earlier report got a verdict in this run (no current match, or no verdict; the reasons are in the report)"))
        }
        if !retry.notExaminedThen.isEmpty {
            found.append(("retryEarlierIncomplete", "--retry-unresolved: the earlier run did not examine everything, so its gaps are not all the gaps: " + retry.notExaminedThen.joined(separator: "; ")))
        }
        return found
    }

    /// For the formats that list only the mutants that were run (GitHub annotations, Xcode warnings): the earlier gaps
    /// that this run did not recheck. Nil when every gap got a verdict, or when no gap did (`retryNoVerdict` says so).
    public static func openNote(_ report: RunReport) -> String? {
        guard let retry = report.retry else { return nil }
        let unmatched = retry.counts[Outcome.noCurrentMatch.rawValue] ?? 0
        let inconclusive = retry.counts[Outcome.inconclusive.rawValue] ?? 0
        guard unmatched + inconclusive > 0, unmatched + inconclusive < retry.gaps || !report.pendingKeys.isEmpty else { return nil }
        return "--retry-unresolved: \(unmatched + inconclusive) of the \(retry.gaps) earlier gaps have no verdict in this run (\(unmatched) with no current match, \(inconclusive) inconclusive); each is in the text and JSON reports (`retry`)"
    }

    /// Whether `url` is a regular file that reads as UTF-8 text; otherwise why not. A report names the files of its
    /// gaps: one that is a pipe, a device or a directory is not read (a pipe would block the run).
    public static func fileProblem(at url: URL) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG else { return "it is not a regular file" }
        guard let data = try? Data(contentsOf: url) else { return "it cannot be read" }
        return String(data: data, encoding: .utf8) == nil ? "it is not UTF-8 text" : nil
    }

    /// One sentence for the Markdown and comment reports, whose lists hold only the gaps that have a result here.
    public static func sentence(_ summary: Summary) -> String {
        let c = summary.counts
        var text = "Recheck of \(summary.gaps) earlier gap\(summary.gaps == 1 ? "" : "s") (--retry-unresolved \(summary.report)): \(c["detected"] ?? 0) detected now, \(c["stillUndetected"] ?? 0) still undetected, \(c["acceptedSince"] ?? 0) accepted since, \(c["inconclusive"] ?? 0) inconclusive, \(c["noCurrentMatch"] ?? 0) with no current match"
        // Gaps without a result here are not in the lists below; those without a verdict are, as not evaluated
        let missing = summary.entries.filter { $0.status == nil }.count
        if missing > 0 { text += ". The \(missing) without a current match or not run have no result in this run and are not among the mutants below; each is in the text and JSON reports (`retry`)" }
        if !summary.notExaminedThen.isEmpty { text += ". Not examined by the earlier run: " + summary.notExaminedThen.joined(separator: "; ") }
        return text + ". Only these mutants were run: this does not replace a run of changed lines or of whole files."
    }

    /// The lines of the text report.
    public static func lines(_ summary: Summary) -> [String] {
        var out: [String] = []
        out.append("Recheck of \(summary.gaps) earlier gap\(summary.gaps == 1 ? "" : "s") (--retry-unresolved \(summary.report)): only these mutants were run; new gaps of a run of changed lines or of whole files are not looked for, and this does not replace such a run")
        let order: [(Outcome, String)] = [(.detected, "detected now"), (.stillUndetected, "still undetected"), (.acceptedSince, "accepted since"),
                                          (.inconclusive, "inconclusive"), (.noCurrentMatch, "no current match")]
        out.append("  " + order.map { "\($0.1) \(summary.counts[$0.0.rawValue] ?? 0)" }.joined(separator: ", "))
        var earlier = "  earlier report: scope \(summary.earlierScope ?? "unknown")"
        if let commit = summary.earlierCommit { earlier += ", commit \(commit.prefix(12))" }
        if let version = summary.earlierToolVersion { earlier += ", \(ToolInfo.name) \(version)" }
        out.append(earlier)
        if let root = summary.earlierRoot {
            out.append("  the earlier report's root was \(root), not this run's: its paths and keys are relative to that root (the same only when both are the same directory of the repository)")
        }
        if summary.acceptedThen > 0 { out.append("  \(summary.acceptedThen) mutants were Accepted in the earlier report and are not rechecked") }
        if summary.duplicateKeys > 0 { out.append("  \(summary.duplicateKeys) keys appear more than once in the earlier report and are counted once") }
        for line in summary.notExaminedThen { out.append("  not examined by the earlier run, and not rechecked: \(line)") }
        for (outcome, label) in order {
            for entry in summary.entries where entry.outcome == outcome {
                let was = "\(entry.file)\(entry.earlierLine.map { ":\($0)" } ?? "") \(entry.earlierStatus)"
                let now = entry.status.map { " -> \($0)\(entry.line.map { " (line \($0))" } ?? "")" } ?? ""
                out.append("  [\(label)] \(was)\(now)\(entry.reason.map { ": \($0)" } ?? "")")
                out.append("    key: \(shown(key: entry.key))")
            }
        }
        return out
    }
}
