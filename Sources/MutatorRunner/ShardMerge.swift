import Foundation

/// `xcmutate merge`: the JSON reports of the shards of one run (`run --shard k/n`) combined into one report.
///
/// The reports must be the n shards of the same selection: the same count n, every index once, the same tool
/// version, commit and scope, and the same candidates (`Shard.candidatesDigest`). Together their results and the
/// mutants they did not run must be exactly those candidates, each in the shard its key belongs to. A report that is
/// missing, given twice or made from other sources is an error, so that missing work cannot pass a gate.
public enum ShardMerge {
    public enum MergeError: Error, CustomStringConvertible, Equatable {
        case noReports
        case notAShard(String)
        case shardCount(String)
        case missingShards([Int])
        case duplicateShard(Int)
        case different(String)
        case wrongShare(key: String, report: String)
        case keyInTwoShards(String)
        case incomplete(found: Int, expected: Int)

        public var description: String {
            switch self {
            case .noReports: "no reports were given"
            case let .notAShard(name): "\(name) is not the report of a run with --shard"
            case let .shardCount(detail): "the reports are not shards of one split: \(detail)"
            case let .missingShards(indices): "shard\(indices.count == 1 ? "" : "s") \(indices.map(String.init).joined(separator: ", ")) \(indices.count == 1 ? "is" : "are") missing"
            case let .duplicateShard(index): "shard \(index) is given twice"
            case let .different(detail): "the shards were not run on the same mutants: \(detail)"
            case let .wrongShare(key, report): "\(report) holds \(key), which belongs to another shard (a report of another split, or made from other sources)"
            case let .keyInTwoShards(key): "\(key) is in two shards"
            case let .incomplete(found, expected): "the shards hold \(found) mutants, and the split was of \(expected): the reports were not made from the same sources, or a report lost mutants"
            }
        }
    }

    /// - Parameter reports: each report with a name for the messages (its path).
    public static func merge(_ reports: [(name: String, report: RunReport)]) throws -> RunReport {
        guard let first = reports.first else { throw MergeError.noReports }
        var shards: [(name: String, report: RunReport, shard: RunReport.Shard)] = []
        for entry in reports {
            guard let shard = entry.report.shard else { throw MergeError.notAShard(entry.name) }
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
        let missing = (1...count).filter { !seen.contains($0) }
        guard missing.isEmpty else { throw MergeError.missingShards(missing) }
        for s in shards.dropFirst() {
            let a = shards[0], b = s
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
        guard keys.count == shards[0].shard.candidates, ShardAssignment.digest(Array(keys)) == shards[0].shard.candidatesDigest else {
            throw MergeError.incomplete(found: keys.count, expected: shards[0].shard.candidates)
        }

        let ordered = shards.sorted { $0.shard.index < $1.shard.index }.map(\.report)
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
        var merged = first.report
        merged.results = results
        merged.warnings = warnings
        merged.macroTargetFiles = macroTargetFiles.isEmpty ? nil : macroTargetFiles
        merged.shard = nil
        merged.mergedShards = count
        // Shards started with different arguments (one simulator each) have no one command that stands for all of them
        merged.reproduction = ordered.allSatisfy { $0.reproduction == first.report.reproduction } ? first.report.reproduction : nil
        merged.startedAt = ordered.map(\.startedAt).min() ?? first.report.startedAt
        merged.finishedAt = ordered.map(\.finishedAt).max() ?? first.report.finishedAt
        if ordered.contains(where: { $0.commit?.dirty == true }) { merged.commit?.dirty = true }
        if ordered.contains(where: { $0.commit?.configChanged == true }) { merged.commit?.configChanged = true }
        // A shard of a version that left the bodies of @inlinable declarations out does not have their mutants
        merged.inlinableBodies = ordered.allSatisfy { $0.inlinableBodies == true } ? true : nil
        merged.interrupted = ordered.contains { $0.interrupted }
        merged.timeLimitReached = ordered.contains { $0.timeLimitReached == true } ? true : nil
        merged.gateDecidedEarly = nil
        merged.gateDecision = nil
        merged.pendingKeys = ordered.flatMap(\.pendingKeys).sorted()
        merged.resumedCount = ordered.reduce(0) { $0 + $1.resumedCount }
        let reuses = ordered.compactMap(\.reuse)
        merged.reuse = reuses.isEmpty ? nil : RunReport.ReuseSummary(reusedCount: reuses.reduce(0) { $0 + $1.reusedCount },
                                                                     refusal: reuses.compactMap(\.refusal).first,
                                                                     storedCount: reuses.reduce(0) { $0 + $1.storedCount })
        merged.durations = sum(ordered.map(\.durations))
        return merged
    }

    /// The times and counts of the shards added up: machine time, not the wall-clock time of the shards side by side.
    static func sum(_ all: [RunDurations]) -> RunDurations {
        var d = RunDurations()
        for x in all {
            d.generationSeconds += x.generationSeconds
            d.copySeconds += x.copySeconds
            d.buildSeconds += x.buildSeconds
            d.buildCount += x.buildCount
            d.baselineSeconds += x.baselineSeconds
            d.finalBaselineSeconds += x.finalBaselineSeconds
            d.mutantSeconds += x.mutantSeconds
            d.executedMutants += x.executedMutants
            d.totalSeconds += x.totalSeconds
            if let phase = x.mutantPhaseSeconds { d.mutantPhaseSeconds = (d.mutantPhaseSeconds ?? 0) + phase }
        }
        return d
    }
}
