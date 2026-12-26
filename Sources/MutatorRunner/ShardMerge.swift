import Foundation

/// `xcmutate merge`: the JSON reports of the shards of one run (`run --shard k/n`) combined into one report.
///
/// The reports must be the n shards of the same selection: the same count n, every index once, the same tool
/// version, commit and scope, and the same candidates (`Shard.candidatesDigest`). Together their results and the
/// mutants they did not run must be exactly those candidates, each in the shard its key belongs to. A report that is
/// missing, given twice or made from other sources is an error, so that missing work cannot pass a gate.
///
/// The merged report does not depend on the order in which the reports are given: they are taken in the order of
/// their shard index, and each field is combined by what it describes.
/// - The same in every shard, or the merge is refused: the tool version, the scope, the commit, the candidates, the
///   reason for each skipped file, and the tests that the mutants were run against (`testSelection.mode`,
///   `onlyTesting` except with `--select-tests auto`, `skipTesting`, `recheckSurvivors`; a shard of
///   `--select-tests reach` that could not use its record of reach and ran the whole selection, with the warning
///   reachSelectionUnavailable, is accepted, and its mutants count as not narrowed).
/// - Joined: the results, the mutants not run, the files, the skipped files, the ignored mutants, the warnings, the
///   files of macro targets, the accepted mutants found Killed or stale, and the tests and suites chosen by `auto`
///   (each shard chose them for the files of its own mutants).
/// - Added up: the counts of `testSelection` that count mutants, the switches reached in the baselines (each shard
///   instruments only its own mutants), the resumed and reused results, and the durations (machine time).
/// - Of the whole selection, taken from shard 1: the root, the settings, the generator, the exclusions and the sample.
/// - Of one run, left out: `scoreChange` (`merge --history` writes its own) and the decision of an early gate.
/// The baseline is one test population that every shard ran: its counts are kept when they agree, and when they do not
/// (shards on destinations that run other tests, or `--select-tests auto`, which chose other tests in each shard), the
/// merged report has no baseline and a warning says why.
public enum ShardMerge {
    public enum MergeError: Error, CustomStringConvertible, Equatable {
        case noReports
        case notAShard(String)
        case invalidShard(String, String)
        case shardCount(String)
        /// The first missing indices (at most `shownMissing`) and how many are missing.
        case missingShards([Int], total: Int)
        case duplicateShard(Int)
        case different(String)
        case wrongShare(key: String, report: String)
        case keyInTwoShards(String)
        case incomplete(found: Int, expected: Int)
        /// A count that the reports add up to more than the tool can hold: a report that was edited or is corrupt.
        case countOverflow(String)

        public var description: String {
            switch self {
            case .noReports: "no reports were given"
            case let .notAShard(name): "\(name) is not the report of a run with --shard"
            case let .invalidShard(name, detail): "\(name) is not a valid shard report: \(detail)"
            case let .shardCount(detail): "the reports are not shards of one split: \(detail)"
            case let .missingShards(indices, total) where total > indices.count:
                "\(total) shards are missing (the first: \(indices.map(String.init).joined(separator: ", ")))"
            case let .missingShards(indices, _): "shard\(indices.count == 1 ? "" : "s") \(indices.map(String.init).joined(separator: ", ")) \(indices.count == 1 ? "is" : "are") missing"
            case let .duplicateShard(index): "shard \(index) is given twice"
            case let .different(detail): "the shards were not run on the same mutants: \(detail)"
            case let .wrongShare(key, report): "\(report) holds \(key), which belongs to another shard (a report of another split, or made from other sources)"
            case let .keyInTwoShards(key): "\(key) is in two shards"
            case let .incomplete(found, expected): "the shards hold \(found) mutants, and the split was of \(expected): the reports were not made from the same sources, or a report lost mutants"
            case let .countOverflow(what): "the shards' \(what) add up to more than \(Int.max): a report was edited or is corrupt"
            }
        }
    }

    /// The most missing indices that a message names.
    static let shownMissing = 20

    typealias Entry = (name: String, report: RunReport, shard: RunReport.Shard)

    /// - Parameter reports: each report with a name for the messages (its path).
    public static func merge(_ reports: [(name: String, report: RunReport)]) throws -> RunReport {
        guard !reports.isEmpty else { throw MergeError.noReports }
        var shards: [Entry] = []
        for entry in reports {
            guard let shard = entry.report.shard else { throw MergeError.notAShard(entry.name) }
            // The fields of a JSON report are not those that `run --shard` checked: they are checked again here,
            // before any of them sizes a loop or a message
            guard shard.count >= 1 else { throw MergeError.invalidShard(entry.name, "its shard count is \(shard.count), and a split has at least one shard") }
            guard shard.index >= 1, shard.index <= shard.count else {
                throw MergeError.invalidShard(entry.name, "it is shard \(shard.index) of \(shard.count), and the index of a shard lies between 1 and its count")
            }
            guard shard.candidates >= 0 else { throw MergeError.invalidShard(entry.name, "its split was of \(shard.candidates) mutants") }
            guard entry.report.retry == nil, entry.report.scope != "retry" else {
                throw MergeError.invalidShard(entry.name, "it is the report of a run with --retry-unresolved, which does not take --shard")
            }
            _ = try end(of: entry.report, name: entry.name)
            shards.append((entry.name, entry.report, shard))
        }
        let count = shards[0].shard.count
        if let other = shards.first(where: { $0.shard.count != count }) {
            throw MergeError.shardCount("\(shards[0].name) is one of \(count), \(other.name) one of \(other.shard.count)")
        }
        var seen: Set<Int> = []
        for s in shards {
            guard seen.insert(s.shard.index).inserted else { throw MergeError.duplicateShard(s.shard.index) }
        }
        // Every index lies in 1...count and is there once, so the missing ones are counted without going through them
        let missingCount = count - shards.count
        if missingCount > 0 {
            var first: [Int] = []
            var index = 1
            while first.count < min(missingCount, shownMissing) {
                if !seen.contains(index) { first.append(index) }
                index += 1
            }
            throw MergeError.missingShards(first, total: missingCount)
        }
        // From here on in the order of the shards, whatever the order of the arguments
        shards.sort { $0.shard.index < $1.shard.index }
        let base = shards[0]
        for b in shards.dropFirst() {
            let a = base
            if a.report.tool.version != b.report.tool.version { throw MergeError.different("\(a.name) was written by \(ToolInfo.name) \(a.report.tool.version), \(b.name) by \(b.report.tool.version)") }
            if a.report.scope != b.report.scope { throw MergeError.different("the scope of \(a.name) is \(a.report.scope), that of \(b.name) is \(b.report.scope)") }
            if a.report.commit?.sha != b.report.commit?.sha { throw MergeError.different("\(a.name) is of commit \(a.report.commit?.sha ?? "none"), \(b.name) of \(b.report.commit?.sha ?? "none")") }
            if a.shard.candidatesDigest != b.shard.candidatesDigest || a.shard.candidates != b.shard.candidates {
                throw MergeError.different("\(a.name) split \(a.shard.candidates) mutants, \(b.name) split \(b.shard.candidates) other ones (the sources, the options or the selection differ)")
            }
        }
        // Every key in the shard it belongs to, and in one shard only; together exactly the candidates
        var keys: Set<String> = []
        for s in shards {
            for key in s.report.results.map(\.mutant.key) + s.report.pendingKeys {
                guard ShardAssignment.share(of: key, count: count) == s.shard.index - 1 else { throw MergeError.wrongShare(key: key, report: s.name) }
                guard keys.insert(key).inserted else { throw MergeError.keyInTwoShards(key) }
            }
        }
        guard keys.count == base.shard.candidates, ShardAssignment.digest(Array(keys)) == base.shard.candidatesDigest else {
            throw MergeError.incomplete(found: keys.count, expected: base.shard.candidates)
        }
        let skippedFiles = try mergedSkippedFiles(shards)
        let testSelection = try mergedTestSelection(shards)

        let ordered = shards.map(\.report)
        var results = ordered.flatMap(\.results).sorted { a, b in
            let (x, y) = (a.mutant, b.mutant)
            if x.file != y.file { return x.file < y.file }
            if x.start.line != y.start.line { return x.start.line < y.start.line }
            if x.start.column != y.start.column { return x.start.column < y.start.column }
            return x.key < y.key
        }
        // The numeric ids are per run and repeat across shards
        for index in results.indices { results[index].mutant.id = index }
        var warnings: [RunWarning] = []
        var seenWarnings: Set<String> = []
        // Each shard counted the mutants of its own share in the files of macro targets: one warning for all of them below
        for w in ordered.flatMap(\.warnings) where w.kind != "macroTarget" && seenWarnings.insert("\(w.kind)\u{0}\(w.message)\u{0}\(w.key ?? "")\u{0}\(w.file ?? "")").inserted {
            warnings.append(w)
        }
        let macroTargetFiles = ordered.compactMap(\.macroTargetFiles).reduce(into: [String: String]()) { $0.merge($1) { a, _ in a } }
        let macroMutants = results.filter { macroTargetFiles[$0.mutant.file] != nil }.count
            + ordered.flatMap(\.pendingKeys).filter { key in macroTargetFiles[key.components(separatedBy: "::").first ?? ""] != nil }.count
        if let warning = MacroTargets.warning(mutantCount: macroMutants, files: macroTargetFiles) { warnings.append(warning) }
        let (baseline, baselineWarning) = try mergedBaseline(shards, testsPerShard: testsChosenPerShard(shards))
        if let baselineWarning { warnings.append(baselineWarning) }
        var merged = base.report
        // Its times add up those of the shards: no next step is read from them
        merged.nextStep = nil
        merged.results = results
        merged.macroTargetFiles = macroTargetFiles.isEmpty ? nil : macroTargetFiles
        merged.shard = nil
        merged.mergedShards = count
        merged.files = joined(ordered.map(\.files))
        merged.skippedFiles = skippedFiles
        merged.ignored = joined(ordered.map(\.ignored))
        merged.baseline = baseline
        merged.testSelection = testSelection
        // An empty shard has no acceptance (it stops before the accepted file is compared); the others each found
        // the accepted mutants of their own share Killed, and the stale ones of the whole selection
        let acceptances = ordered.compactMap(\.acceptance)
        merged.acceptance = acceptances.isEmpty ? nil
            : RunReport.Acceptance(killed: Set(acceptances.flatMap(\.killed)).sorted(), stale: Set(acceptances.flatMap(\.stale)).sorted())
        // Each shard's --history compared its share with its own history; `merge --history` compares the whole
        merged.scoreChange = nil
        // Shards started with different arguments (one simulator each) have no one command that stands for all of them
        merged.reproduction = ordered.allSatisfy { $0.reproduction == base.report.reproduction } ? base.report.reproduction : nil
        merged.startedAt = ordered.map(\.startedAt).min() ?? base.report.startedAt
        merged.finishedAt = ordered.map(\.finishedAt).max() ?? base.report.finishedAt
        if ordered.contains(where: { $0.commit?.dirty == true }) { merged.commit?.dirty = true }
        if ordered.contains(where: { $0.commit?.configChanged == true }) { merged.commit?.configChanged = true }
        // A shard of a version that left the bodies of @inlinable declarations out does not have their mutants
        merged.inlinableBodies = ordered.allSatisfy { $0.inlinableBodies == true } ? true : nil
        // One cause for the merged run, by precedence (`End`); each shard that stopped for another one keeps a warning
        let ends = try shards.map { try end(of: $0.report, name: $0.name) }
        let primary = ends.max() ?? .completed
        merged.interrupted = primary != .completed
        merged.timeLimitReached = primary == .timeLimit ? true : nil
        // Only a signal can take precedence over a shard that stopped too: a time limit over another time limit is the same cause
        if let first = zip(shards, ends).first(where: { $0.1 == primary }) {
            for (s, end) in zip(shards, ends) where end != .completed && end != primary {
                warnings.append(RunWarning(kind: "shardStopped", message: "Shard \(s.shard.index) of \(count) \(end.described) with \(s.report.pendingKeys.count) mutant\(s.report.pendingKeys.count == 1 ? "" : "s") not run; the merged run counts as interrupted because shard \(first.0.shard.index) \(primary.described)"))
            }
        }
        merged.warnings = warnings
        merged.gateDecidedEarly = nil
        merged.gateDecision = nil
        // A shard stopped in its last check stays so in the merge (its keys are not pending, its check has no outcome)
        merged.stoppedCheck = ordered.compactMap(\.stoppedCheck).first
        let notRepeated = ordered.flatMap { report in
            (report.checksNotRepeated ?? []).map { place in report.shard.map { "\(place) (shard \($0.index)/\($0.count))" } ?? place }
        }
        merged.checksNotRepeated = notRepeated.isEmpty ? nil : notRepeated
        merged.pendingKeys = ordered.flatMap(\.pendingKeys).sorted()
        merged.resumedCount = try add(ordered.map(\.resumedCount), "resumed results")
        let reuses = ordered.compactMap(\.reuse)
        merged.reuse = reuses.isEmpty ? nil : RunReport.ReuseSummary(reusedCount: try add(reuses.map(\.reusedCount), "reused results"),
                                                                     refusal: reuses.compactMap(\.refusal).first,
                                                                     storedCount: try add(reuses.map(\.storedCount), "stored results"))
        merged.durations = try sum(ordered.map(\.durations))
        return merged
    }

    /// How the run of one shard ended. The cases are in order of precedence: the merged run ends as the greatest of
    /// its shards' ends. A signal (an interrupt by the user, a job that was cancelled) comes first, because it asks the
    /// merged run to end as interrupted (exit code 130) whatever the other shards did; then the time limit, a budget
    /// that leaves mutants not run; then a run that finished.
    /// (`Comparable` is synthesized from the order of the cases.)
    enum End: Comparable {
        case completed, timeLimit, signal

        var described: String {
            switch self {
            case .completed: "finished"
            case .timeLimit: "reached its time limit (--time-limit)"
            case .signal: "was interrupted"
            }
        }
    }

    /// The end of a shard's run, from its report's flags, which are checked against each other first: a report whose
    /// flags no run writes is refused, naming the report. A shard cut short with no mutant left to run (a stopped
    /// final run without mutants) is valid; a report of an earlier version, without the optional flags, is read as
    /// that version wrote it.
    static func end(of report: RunReport, name: String) throws -> End {
        if report.gateDecidedEarly == true || report.gateDecision != nil {
            throw MergeError.invalidShard(name, "it says that --stop-when-gate-decided cut it short, and a shard takes no gate")
        }
        if report.timeLimitReached == true, !report.interrupted {
            throw MergeError.invalidShard(name, "it says that the time limit was reached and that the run was not cut short")
        }
        if !report.interrupted, !report.pendingKeys.isEmpty {
            throw MergeError.invalidShard(name, "it lists \(report.pendingKeys.count) mutant\(report.pendingKeys.count == 1 ? "" : "s") as not run and says that the run was not cut short")
        }
        guard report.interrupted else { return .completed }
        return report.timeLimitReached == true ? .timeLimit : .signal
    }

    /// The elements of the lists in their first order, each once.
    static func joined<T: Hashable>(_ lists: [[T]]) -> [T] {
        var seen: Set<T> = []
        return lists.flatMap { $0 }.filter { seen.insert($0).inserted }
    }

    /// The files that a shard could not mutate, from every shard: the files are read before the split, so every shard
    /// names the same ones; a file that one shard names is kept even when another does not, so that it still keeps a
    /// gate from passing. One file with two reasons is evidence of other sources or options.
    static func mergedSkippedFiles(_ shards: [Entry]) throws -> [String: String] {
        var skipped: [String: (reason: String, name: String)] = [:]
        for s in shards {
            for (file, reason) in s.report.skippedFiles.sorted(by: { $0.key < $1.key }) {
                if let known = skipped[file], known.reason != reason {
                    throw MergeError.different("\(known.name) did not mutate \(file) because \(known.reason), \(s.name) because \(reason)")
                }
                if skipped[file] == nil { skipped[file] = (reason, s.name) }
            }
        }
        return skipped.mapValues(\.reason)
    }

    /// The tests that the shards ran their mutants against. A shard without mutants has none, and does not count. The
    /// selection must be the same in every shard, except the tests that `--select-tests auto` chose: each shard chose
    /// them for the files of its own mutants, so they are joined and marked `chosenPerShard` (a mutant was run against
    /// those of its shard; the reports say so instead of naming the joined list). The counts of mutants are added up.
    /// (`onlyTesting` of `auto` holds `--only-testing` together with the tests it chose, so shards started with other
    /// `--only-testing` values cannot be told apart there.)
    static func mergedTestSelection(_ shards: [Entry]) throws -> RunReport.TestSelection? {
        let present = shards.compactMap { s in s.report.testSelection.map { (name: s.name, selection: $0, report: s.report) } }
        guard let first = present.first else { return nil }
        func describe(_ s: RunReport.TestSelection) -> String {
            var text = "--select-tests \(s.mode)"
            if !s.onlyTesting.isEmpty { text += ", only \(s.onlyTesting.joined(separator: ", "))" }
            if let skipped = s.skipTesting, !skipped.isEmpty { text += ", except \(skipped.joined(separator: ", "))" }
            if let recheck = s.recheckSurvivors { text += recheck ? ", survivors rechecked" : ", --no-recheck-survivors" }
            return text
        }
        // A shard of `--select-tests reach` that could not use its record of reach says `all` or `manual`, with the
        // warning reachSelectionUnavailable: it ran its mutants against the whole selection. Another shard that says
        // `all` or `manual` was started without `--select-tests reach`
        let reach = present.first { $0.selection.mode == "reach" }
        func fellBack(_ entry: (name: String, selection: RunReport.TestSelection, report: RunReport)) -> Bool {
            ["all", "manual"].contains(entry.selection.mode) && entry.report.warnings.contains { $0.kind == "reachSelectionUnavailable" }
        }
        for other in present.dropFirst() {
            let (a, b) = (first.selection, other.selection)
            let testsDiffer = a.mode != "auto" && Set(a.onlyTesting) != Set(b.onlyTesting)
            if testsDiffer || Set(a.skipTesting ?? []) != Set(b.skipTesting ?? []) {
                throw MergeError.different("\(first.name) ran its mutants against \(describe(a)), \(other.name) against \(describe(b))")
            }
        }
        for entry in present {
            let model = reach ?? first
            guard entry.selection.mode == model.selection.mode || (reach != nil && fellBack(entry)) else {
                throw MergeError.different("\(model.name) ran its mutants against \(describe(model.selection)), \(entry.name) against \(describe(entry.selection))")
            }
        }
        // Every value that a shard recorded: a fallen-back shard has none
        let rechecks = present.compactMap { entry in entry.selection.recheckSurvivors.map { (entry.name, $0) } }
        if let a = rechecks.first, let b = rechecks.first(where: { $0.1 != a.1 }) {
            throw MergeError.different("\(a.0) \(a.1 ? "rechecked its survivors against all tests" : "ran with --no-recheck-survivors"), \(b.0) \(b.1 ? "rechecked its survivors against all tests" : "ran with --no-recheck-survivors")")
        }
        let all = present.map(\.selection)
        func total(_ path: KeyPath<RunReport.TestSelection, Int?>, _ what: String) throws -> Int? {
            let values = all.compactMap { $0[keyPath: path] }
            return values.isEmpty ? nil : try add(values, what)
        }
        var merged = first.selection
        merged.narrowedMutants = try total(\.narrowedMutants, "narrowed mutants")
        merged.unnarrowedMutants = try total(\.unnarrowedMutants, "mutants not narrowed")
        merged.allSuitesMutants = try total(\.allSuitesMutants, "mutants reached by all suites")
        merged.survivedNarrowedOnly = try total(\.survivedNarrowedOnly, "survivors not rechecked")
        merged.detectedNarrowedOnly = try total(\.detectedNarrowedOnly, "detections by narrowed tests")
        merged.detectedNarrowedOnlyShared = try total(\.detectedNarrowedOnlyShared, "detections by narrowed tests in shared processes")
        // A shard of `--select-tests reach` whose record of reach could not be used ran its mutants against the whole
        // selection, and says `all` or `manual` (with the warning reachSelectionUnavailable)
        // whose mutants count as not narrowed
        if reach != nil {
            merged.mode = "reach"
            let wholeSelection = try add(present.filter { $0.selection.mode != "reach" }.map(\.report.durations.executedMutants), "executed mutants")
            if wholeSelection > 0 { merged.unnarrowedMutants = try add([merged.unnarrowedMutants ?? 0, wholeSelection], "mutants not narrowed") }
        }
        if testsChosenPerShard(shards) {
            merged.onlyTesting = Set(all.flatMap(\.onlyTesting)).sorted()
            merged.chosenPerShard = true
        }
        merged.recheckSurvivors = all.compactMap(\.recheckSurvivors).first
        merged.fallback = all.contains { $0.fallback }
        merged.matches = joined(all.map(\.matches))
        let unmatched = all.compactMap(\.unmatchedFiles)
        merged.unmatchedFiles = unmatched.isEmpty ? nil : Set(unmatched.flatMap { $0 }).sorted()
        merged.impact = all.compactMap(\.impact).first
        merged.reachUnavailable = all.contains { $0.reachUnavailable == true } ? true : nil
        return merged
    }

    /// Whether `--select-tests auto` chose other tests in different shards (each for the files of its own mutants):
    /// then their runs without mutants ran those tests, and are not one test population.
    static func testsChosenPerShard(_ shards: [Entry]) -> Bool {
        let chosen = shards.compactMap(\.report.testSelection).filter { $0.mode == "auto" }.map { Set($0.onlyTesting) }
        return Set(chosen).count > 1
    }

    /// The runs without mutants of the shards as one: each shard ran the same tests, so the counts of tests are those
    /// of one run, not their sum. The switches reached are added up (each shard instruments only its own mutants), and
    /// the duration and the timeout are the longest. When the shards ran different tests, there is no one baseline:
    /// nil, and a warning with each shard's counts and why.
    static func mergedBaseline(_ shards: [Entry], testsPerShard: Bool) throws -> (RunReport.Baseline?, RunWarning?) {
        let present = shards.compactMap { s in s.report.baseline.map { (index: s.shard.index, baseline: $0) } }
        guard let first = present.first?.baseline else { return (nil, nil) }
        func tests(_ b: RunReport.Baseline) -> String {
            "\(b.testCount) tests" + (b.passedTests.map { ", \($0) passed" } ?? "") + (b.skippedTests.map { ", \($0) skipped" } ?? "")
        }
        if testsPerShard {
            let each = present.map { "shard \($0.index): \(tests($0.baseline))" }.joined(separator: "; ")
            return (nil, RunWarning(kind: "shardBaselinesDiffer",
                                    message: "--select-tests auto chose the tests of each shard for the files of its own mutants, and each shard's run without mutants ran those tests (\(each)), so the merged report has no baseline. The verdicts of each shard rest on that shard's own baseline"))
        }
        guard present.allSatisfy({ $0.baseline.testCount == first.testCount && $0.baseline.passedTests == first.passedTests && $0.baseline.skippedTests == first.skippedTests }) else {
            let each = present.map { "shard \($0.index): \(tests($0.baseline))" }.joined(separator: "; ")
            return (nil, RunWarning(kind: "shardBaselinesDiffer",
                                    message: "The shards' runs without mutants did not run the same tests (\(each)), so the merged report has no baseline. The verdicts of each shard rest on that shard's own baseline; destinations that run different tests (another OS version) are a usual cause"))
        }
        let all = present.map(\.baseline)
        return (RunReport.Baseline(durationSeconds: all.map(\.durationSeconds).max() ?? first.durationSeconds, testCount: first.testCount,
                                   passedTests: first.passedTests, skippedTests: first.skippedTests,
                                   reachedCount: try add(all.map(\.reachedCount), "switches reached in the baselines"),
                                   timeoutSeconds: all.map(\.timeoutSeconds).max() ?? first.timeoutSeconds), nil)
    }

    /// The counts of the shards added up; a sum that the tool cannot hold is an error, not a trap.
    static func add(_ values: [Int], _ what: String) throws -> Int {
        try values.reduce(0) { total, value in
            let (sum, overflow) = total.addingReportingOverflow(value)
            if overflow { throw MergeError.countOverflow(what) }
            return sum
        }
    }

    /// The times and counts of the shards added up: machine time, not the wall-clock time of the shards side by side.
    static func sum(_ all: [RunDurations]) throws -> RunDurations {
        var d = RunDurations()
        d.buildCount = try add(all.map(\.buildCount), "builds")
        d.executedMutants = try add(all.map(\.executedMutants), "executed mutants")
        for x in all {
            d.generationSeconds += x.generationSeconds
            d.copySeconds += x.copySeconds
            d.buildSeconds += x.buildSeconds
            d.baselineSeconds += x.baselineSeconds
            d.finalBaselineSeconds += x.finalBaselineSeconds
            d.mutantSeconds += x.mutantSeconds
            d.totalSeconds += x.totalSeconds
            if let phase = x.mutantPhaseSeconds { d.mutantPhaseSeconds = (d.mutantPhaseSeconds ?? 0) + phase }
        }
        return d
    }
}
