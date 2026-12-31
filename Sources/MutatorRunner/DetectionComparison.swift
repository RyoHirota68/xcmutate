import Foundation
import MutatorCore

/// `compare` (experimental): the verdicts of two runs on the same production code, one with the tests before a change
/// and one with the tests after it, matched by stable key.
///
/// Two claims are kept apart:
/// - a selected test detects a mutant: the run after the change failed on that mutant in that test (its `killedBy`);
/// - the change adds detection: the same mutant was not detected by the tests before the change and is detected
///   after it, with identical production sources and the same test selection in both runs.
/// The second needs both runs. When they cannot be compared, the entry says why (unavailable, skipped, unmatched)
/// instead of counting it either way.
public enum DetectionComparison {
    public enum Outcome: String, Codable, Sendable, CaseIterable {
        /// Undetected before, detected after
        case added
        /// Detected in both runs
        case kept
        /// Detected before, undetected after
        case lost
        /// Undetected in both runs
        case undetected
        /// The two verdicts cannot be compared: the production source of the file differs or could not be compared,
        /// or the runs used different tests
        case unavailable
        /// At least one run has no verdict for the mutant (CompileError, NotActivated, RunnerError, Accepted, or not
        /// run: left for --resume, or left out by a sample)
        case skipped
        /// The stable key is in only one of the runs
        case unmatched
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var key: String
        public var file: String
        public var line: Int?
        public var before: String?
        public var after: String?
        public var outcome: Outcome
        public var reason: String?
        /// The tests that failed on the mutant in the run after the change.
        public var killedBy: [String]
        /// The tests that failed on the mutant in the run before the change, as that report names them (#487). Set
        /// only when that run detected the mutant; empty when it named no failing test (a crash or a timeout can stop
        /// the tests before one is named). It says which tests failed then, not which edit made the loss or that no
        /// other test could detect the mutant. Absent in results written before this field.
        public var beforeKilledBy: [String]? = nil
        /// True when the run before the change detected the mutant and its `beforeKilledBy` does not name every
        /// failed test (#633). Absent otherwise.
        public var beforeKilledByIncomplete: Bool? = nil
        /// True when the result of the run before, or of the run after (`reused`), was taken over from an earlier run
        /// by `--reuse`: its tests were not run on the mutant in that run. Absent otherwise.
        public var beforeReused: Bool? = nil
        public var reused: Bool? = nil
        /// The mutation, from the reports: its operator, and the text it replaces and the text it puts in place.
        public var `operator`: String? = nil
        public var original: String? = nil
        public var replacement: String? = nil
        /// A lost detection only: the input at which the original and the mutated comparison differ, when the
        /// mutation shows it (a `boundary` mutant of a name and an integer literal; `ReportText.boundaryInput`).
        public var hint: String? = nil
        /// With selected tests: whether one of them is among `killedBy`. Nil when no test was selected, the mutant
        /// was not detected after the change, a selected whole target cannot be matched with a failing test that
        /// is named without its target, or none of them is among a `killedBy` that does not name every failed test
        /// (`killedByIncomplete`).
        public var bySelectedTest: Bool?
        /// True when the run after the change detected the mutant and its `killedBy` does not name every failed test
        /// (#633). Absent otherwise.
        public var killedByIncomplete: Bool? = nil
    }

    public struct Result: Codable, Sendable, Equatable {
        public var entries: [Entry]
        public var counts: [String: Int]
        /// Reasons that apply to the whole comparison (the test selections differ).
        public var problems: [String]
        /// Notes that do not stop the comparison (different tool versions).
        public var notes: [String]
        public var selectedTests: [String]
        /// Detected after the change by a selected test.
        public var detectedBySelectedTests: Int
        /// Detected after the change, but `killedBy` names no selected test (other tests failed first, or the
        /// failure could not be attributed to a test: a crash or a timeout).
        public var detectedOtherwise: Int
        /// Detected after the change, and whether by a selected test cannot be told.
        public var detectedUnattributed: Int
    }

    /// - Parameters:
    ///   - sourceDifference: for a file, nil when its production source is the same in both runs, else why it is not
    ///     known to be.
    ///   - selectedTests: `-only-testing:` identifiers of the tests that the change adds or edits.
    public static func compare(before: RunReport, after: RunReport, sourceDifference: (String) -> String?, selectedTests: [String]) -> Result {
        var problems: [String] = []
        var notes: [String] = []
        if let a = before.testSelection, let b = after.testSelection {
            // Tests chosen per shard (`merge` of `--select-tests auto`) are not what each mutant was run against
            if a.mode != b.mode || Set(a.onlyTesting) != Set(b.onlyTesting) || Set(a.skipTesting ?? []) != Set(b.skipTesting ?? [])
                || a.chosenPerShard == true || b.chosenPerShard == true {
                problems.append("the runs selected tests differently (before: \(describe(a)); after: \(describe(b))): a mutant that only the after run looks at for longer is not detection that the change adds")
            }
        } else if (before.testSelection == nil) != (after.testSelection == nil) {
            problems.append("only one of the reports says which tests it ran")
        }
        // Every mutant may have a result while the check for state left by earlier runs has none (#474)
        for (name, report) in [("before", before), ("after", after)] {
            if let stopped = report.stoppedCheck {
                problems.append("the run \(name) the change was stopped in its check for state left by earlier runs (\(stopped))")
            }
            if let places = report.checksNotRepeated, !places.isEmpty {
                problems.append("the run \(name) the change continued one whose check for state left by earlier runs cannot be repeated (\(places.joined(separator: ", ")))")
            }
        }
        if before.tool.version != after.tool.version {
            notes.append("the reports were written by different versions (\(before.tool.version), \(after.tool.version)); verdict rules can differ between versions")
        }
        let beforeByKey = Dictionary(before.results.map { ($0.mutant.key, $0) }, uniquingKeysWith: { first, _ in first })
        let afterByKey = Dictionary(after.results.map { ($0.mutant.key, $0) }, uniquingKeysWith: { first, _ in first })
        let notRunBefore = Set(before.pendingKeys + (before.sampling?.omittedKeys ?? []))
        let notRunAfter = Set(after.pendingKeys + (after.sampling?.omittedKeys ?? []))
        let keys = Set(beforeByKey.keys).union(afterByKey.keys).union(notRunBefore).union(notRunAfter)
        var differences: [String: String?] = [:]
        func difference(_ file: String) -> String? {
            if let known = differences[file] { return known }
            let found = sourceDifference(file)
            differences[file] = found
            return found
        }
        var entries: [Entry] = []
        for key in keys.sorted() {
            let b = beforeByKey[key], a = afterByKey[key]
            let file = (a ?? b)?.mutant.file ?? String(key[..<(key.range(of: "::")?.lowerBound ?? key.endIndex)])
            var entry = Entry(key: key, file: file, line: (a ?? b)?.mutant.start.line, before: b?.status.rawValue, after: a?.status.rawValue,
                              outcome: .unmatched, reason: nil, killedBy: a?.killedBy ?? [], bySelectedTest: nil)
            if let mutant = (a ?? b)?.mutant {
                entry.operator = mutant.operator.rawValue
                entry.original = mutant.original
                entry.replacement = mutant.replacement
            }
            if let b, b.status.isDetected {
                entry.beforeKilledBy = b.killedBy
                if b.killedByIncomplete == true { entry.beforeKilledByIncomplete = true }
            }
            // Not every failed test is named (#633), with selected tests or without
            if let a, a.status.isDetected, a.killedByIncomplete == true { entry.killedByIncomplete = true }
            if b?.reused == true { entry.beforeReused = true }
            if a?.reused == true { entry.reused = true }
            if let a, a.status.isDetected, !selectedTests.isEmpty {
                entry.bySelectedTest = attribution(killedBy: a.killedBy, selectedTests: selectedTests, inTarget: a.killedByInTarget,
                                                   ranIn: testsThatRan(a, after.testSelection))
                // A test that is not named may be a selected one (#633)
                if a.killedByIncomplete == true, entry.bySelectedTest == false { entry.bySelectedTest = nil }
            }
            if notRunBefore.contains(key) || notRunAfter.contains(key) {
                entry.outcome = .skipped
                entry.reason = "not run in the \(notRunBefore.contains(key) ? "before" : "after") run (left for --resume, or left out by a sample)"
            } else if let b, let a {
                if !(b.status.isDetected || b.status.isUndetected) || !(a.status.isDetected || a.status.isUndetected) {
                    entry.outcome = .skipped
                    entry.reason = "no verdict in one of the runs (\(b.status.rawValue), \(a.status.rawValue))"
                } else if !problems.isEmpty {
                    entry.outcome = .unavailable
                    entry.reason = problems[0]
                } else if let differs = difference(file) {
                    entry.outcome = .unavailable
                    entry.reason = differs
                } else {
                    switch (b.status.isDetected, a.status.isDetected) {
                    case (false, true): entry.outcome = .added
                    case (true, true): entry.outcome = .kept
                    case (true, false):
                        entry.outcome = .lost
                        entry.hint = ReportText.boundaryInput(b.mutant).map { "Test the exact boundary and assert on the result: for example \($0)." }
                    case (false, false): entry.outcome = .undetected
                    }
                }
            } else {
                entry.reason = b == nil
                    ? "only in the after run: the mutant's code or its key differs, or the before run did not mutate the file"
                    : "only in the before run: the mutant's code or its key differs, or the after run did not mutate the file"
            }
            entries.append(entry)
        }
        var counts: [String: Int] = [:]
        for outcome in Outcome.allCases { counts[outcome.rawValue] = entries.filter { $0.outcome == outcome }.count }
        return Result(entries: entries, counts: counts, problems: problems, notes: notes, selectedTests: selectedTests,
                      detectedBySelectedTests: entries.filter { $0.bySelectedTest == true }.count,
                      detectedOtherwise: entries.filter { $0.bySelectedTest == false }.count,
                      detectedUnattributed: entries.filter { $0.after.flatMap(MutantStatus.init(rawValue:))?.isDetected == true && $0.bySelectedTest == nil }.count)
    }

    /// The `-only-testing` identifiers among which the test that detected the mutant ran, or nil when they are not
    /// known: the mutant's narrowed tests when its verdict rests on them alone (`narrowedOnly`), otherwise the run's
    /// `--only-testing` (not when each shard chose its own tests, nor for a result taken over by `--reuse` without
    /// the narrowed tests of the run it comes from).
    static func testsThatRan(_ result: MutantResult, _ selection: RunReport.TestSelection?) -> [String]? {
        if result.narrowedOnly == true, let narrowed = result.selectedTests, !narrowed.isEmpty { return narrowed }
        // A result taken over by --reuse was decided by an earlier run, which may have run other tests
        if result.reused == true { return nil }
        guard let selection, selection.chosenPerShard != true, !selection.onlyTesting.isEmpty else { return nil }
        return selection.onlyTesting
    }

    /// Why the detections counted in `detectedUnattributed` cannot be attributed: a test named without its target,
    /// and a list of failed tests that does not name all of them (#633), each when an entry has it.
    static func unattributedReasons(_ result: Result) -> String {
        let target = "the failing test is named without its target, and the run does not tell which target it is in"
        let unnamed = "not every failed test is named"
        let unattributed = result.entries.filter { $0.after.flatMap(MutantStatus.init(rawValue:))?.isDetected == true && $0.bySelectedTest == nil }
        let incomplete = unattributed.filter { $0.killedByIncomplete == true }.count
        if incomplete == 0 { return target }
        return incomplete == unattributed.count ? unnamed : target + ", or " + unnamed
    }

    /// Whether a failing test of `killedBy` is one of the selected tests: true, false, or nil when it cannot be told.
    /// `killedBy` names a failing test without its target (`Suite/test()`, or `test()` for a Swift Testing function
    /// outside a type). With `inTarget` (`killedByInTarget`: each test with its target) the selected identifiers are
    /// compared with those. Without it, a name matches a selected `Target/Suite` only when the tests that ran
    /// (`ranIn`: `-only-testing` identifiers) put that suite in the selected target alone: a suite of the same name
    /// in another target may have failed (#519). A selected whole target cannot be compared with a name that has no
    /// target unless the tests that ran tell in the same way. A target that matches only as a module name (`My-Tests`
    /// is `My_Tests`, as `swift test` names it) cannot be told from it unless the tests that ran name the target itself.
    static func attribution(killedBy: [String], selectedTests: [String], inTarget: [String]? = nil, ranIn: [String]? = nil) -> Bool? {
        // A selected identifier is one of `-only-testing`: its first part is the target
        if let inTarget, !inTarget.isEmpty {
            // `xcodebuild` names a target as the project does, `swift test` by its module (`My-Tests` is `My_Tests`), and
            // the report does not say which ran: a match only of the module names cannot be told from two targets
            // whose names differ in such characters
            if inTarget.contains(where: { qualified in selectedTests.contains { TestScope.covers($0, qualified) } }) { return true }
            // Only as module names: the tests that ran may still tell, below
            if !inTarget.contains(where: { qualified in selectedTests.contains { TestScope.covers(Self.module(of: $0), Self.module(of: qualified)) } }) {
                return false
            }
        }
        var unknown = false
        for failed in killedBy {
            // A name of three parts or more is taken to hold its target, as it was before #519 (a suite nested in a suite
            // is the other name of that length)
            let withTarget = failed.split(separator: "/").count >= 3
            for selected in selectedTests {
                if withTarget, TestScope.covers(selected, failed) { return true }
                let parts = selected.split(separator: "/")
                // A name that may have no target (`Suite/test()`, `test()`, or `swift test`'s `Module/function()`)
                // reads the same in every target that has a suite or function of that name: only the tests that ran
                // tell which target it is in. A whole target can hold any such name
                let named = parts.count == 1 ? !withTarget
                    : TestScope.covers(parts.dropFirst().joined(separator: "/"), failed) || (!withTarget && TestScope.covers(selected, failed))
                guard named else { continue }
                // The tests that ran name a target as the selection does, or by its module (the narrowed tests of
                // `swift test`): a match of module names alone cannot be told
                let target = String(parts[0])
                guard let found = Self.targets(of: failed, in: ranIn), !found.isEmpty else { unknown = true; continue }
                if found == [target] { return true }
                if !Set(found.map { Self.module(of: $0) }).contains(Self.module(of: target)) { continue }
                unknown = true
            }
        }
        return unknown ? nil : false
    }

    /// An identifier with its first part (the target) written as the module's name: `My-Tests/Suite` as `My_Tests/Suite`.
    static func module(of identifier: String) -> String {
        guard let slash = identifier.firstIndex(of: "/") else { return SwiftPMResults.moduleName(identifier) }
        return SwiftPMResults.moduleName(String(identifier[..<slash])) + identifier[slash...]
    }

    /// The targets of `ranIn` that can hold a test named without its target: a whole target, or a suite or test of
    /// it that covers the name. nil when the tests that ran are not known.
    static func targets(of failed: String, in ranIn: [String]?) -> Set<String>? {
        guard let ranIn else { return nil }
        var targets: Set<String> = []
        for identifier in ranIn {
            let parts = identifier.split(separator: "/")
            guard let target = parts.first else { continue }
            // The identifier without its target covers the name, or the whole identifier does (`swift test`'s
            // `Module/function()`)
            if parts.count == 1 || TestScope.covers(parts.dropFirst().joined(separator: "/"), failed) || TestScope.covers(identifier, failed) {
                targets.insert(String(target))
            }
        }
        return targets
    }

    static func describe(_ selection: RunReport.TestSelection) -> String {
        var parts = [selection.mode]
        if selection.chosenPerShard == true { parts.append("chosen per shard") }
        if !selection.onlyTesting.isEmpty { parts.append("only " + selection.onlyTesting.sorted().joined(separator: ", ")) }
        if let skip = selection.skipTesting, !skip.isEmpty { parts.append("skip " + skip.sorted().joined(separator: ", ")) }
        return parts.joined(separator: ", ")
    }

    /// At most `limit` test names, and how many more there are: the JSON result keeps them all.
    static func names(_ tests: [String], limit: Int = 5) -> String {
        tests.count > limit ? tests.prefix(limit).joined(separator: ", ") + " and \(tests.count - limit) more (all in the JSON result)" : tests.joined(separator: ", ")
    }

    /// How a run detected a mutant, from its status and the tests its report names: a Killed names tests that failed,
    /// a Crash the test during which the test process crashed; a Timeout names none. A result taken over
    /// by `--reuse` was not run, and the names come from an earlier run. `incomplete`: the run did not name every
    /// failed test (#633).
    static func witnessed(_ status: String?, _ tests: [String], reused: Bool, incomplete: Bool = false) -> String {
        var text: String
        if tests.isEmpty {
            text = "detected (\(status ?? "-")); the run named no failing test" + (incomplete ? " (it did not name every failed test)" : "")
        } else {
            switch status {
            case MutantStatus.killed.rawValue?: text = "failed in \(names(tests))" + (incomplete ? ", and in failed tests that are not named" : "")
            case MutantStatus.crash.rawValue?: text = "the test process crashed in \(names(tests)) (Crash)"
            default: text = "detected (\(status ?? "-")) in \(names(tests))"
            }
        }
        if reused { text += ", taken over from an earlier run by --reuse (not run in this one)" }
        return text
    }

    /// The text of the comparison.
    public static func text(_ result: Result) -> String {
        var lines: [String] = []
        let c = result.counts
        lines.append("compare (experimental): \(result.entries.count) mutants")
        lines.append("  added detection \(c["added"] ?? 0), detected in both \(c["kept"] ?? 0), lost \(c["lost"] ?? 0), undetected in both \(c["undetected"] ?? 0)")
        lines.append("  not compared: unavailable \(c["unavailable"] ?? 0), skipped \(c["skipped"] ?? 0), unmatched \(c["unmatched"] ?? 0)")
        if !result.selectedTests.isEmpty {
            lines.append("  selected tests (\(result.selectedTests.joined(separator: ", "))): detected \(result.detectedBySelectedTests) after the change; \(result.detectedOtherwise) more detected by other tests or without a named test" + (result.detectedUnattributed > 0 ? "; \(result.detectedUnattributed) detected where it cannot be told (\(Self.unattributedReasons(result)))" : ""))
        }
        for problem in result.problems { lines.append("  not comparable: \(problem)") }
        for note in result.notes { lines.append("  note: \(note)") }
        let order: [Outcome] = [.added, .lost, .unavailable, .skipped, .unmatched]
        for outcome in order {
            let shown = result.entries.filter { $0.outcome == outcome }
            guard !shown.isEmpty else { continue }
            lines.append("")
            lines.append("\(outcome.rawValue):")
            for entry in shown {
                var line = "  \(entry.file)\(entry.line.map { ":\($0)" } ?? "") \(entry.before ?? "-") -> \(entry.after ?? "-")"
                if !entry.killedBy.isEmpty, entry.outcome == .added { line += " by \(names(entry.killedBy))" + (entry.killedByIncomplete == true ? ", and failed tests that are not named" : "") }
                if let selected = entry.bySelectedTest { line += selected ? " (a selected test)" : " (not a selected test)" }
                else if !result.selectedTests.isEmpty, entry.after.flatMap(MutantStatus.init(rawValue:))?.isDetected == true { line += " (whether by a selected test cannot be told)" }
                lines.append(line)
                lines.append("    key: \(entry.key)")
                if let original = entry.original, let replacement = entry.replacement, outcome == .added || outcome == .lost {
                    lines.append("    mutation: \(entry.operator.map { "\($0) " } ?? "")\(original.isEmpty ? "(nothing)" : ReportText.oneLine(original)) -> \(replacement.isEmpty ? "(nothing)" : ReportText.oneLine(replacement))")
                }
                if outcome == .added, entry.killedBy.isEmpty || entry.after != MutantStatus.killed.rawValue || entry.reused == true {
                    lines.append("    after: " + witnessed(entry.after, entry.killedBy, reused: entry.reused == true, incomplete: entry.killedByIncomplete == true))
                }
                if outcome == .lost, let before = entry.beforeKilledBy {
                    lines.append("    before: " + witnessed(entry.before, before, reused: entry.beforeReused == true, incomplete: entry.beforeKilledByIncomplete == true) + "; after: \(entry.after ?? "-")")
                }
                if let hint = entry.hint { lines.append("    hint: \(hint)") }
                if let reason = entry.reason, outcome != .added, outcome != .lost { lines.append("    why: \(reason)") }
            }
        }
        return lines.joined(separator: "\n")
    }
}
