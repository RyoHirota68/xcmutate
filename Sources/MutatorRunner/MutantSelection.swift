import Foundation
import MutatorCore

/// The mutants of a run before anything is built: those that the files and lines give, then the sample of
/// `--max-mutants` and the share of `--shard`. `RunSession` and `xcmutate plan` use these functions, so a plan counts
/// the mutants that the run would examine (before mutants that do not compile and before the tests' reach).
public enum MutantSelection {
    /// The mutants of the files, with what the run reports about them.
    public struct Generated {
        /// The text of each file, by its path relative to the root.
        public var sources: [String: String] = [:]
        /// The mutants on the selected lines, numbered from 0 across the files.
        public var mutants: [Mutant] = []
        public var ignored: [IgnoredMutant] = []
        /// Files that were not mutated, with the reason (a syntax error, say).
        public var skipped: [String: String] = [:]
        /// The keys of all mutants of the files, also those on lines outside the selection (for stale accepted keys).
        public var allKeys: Set<String> = []
        /// The warnings, in the order of the files: files not mutated and `disable` comments that disable nothing.
        public var warnings: [RunWarning] = []
    }

    /// Why a file was read but not mutated, as the reports say it.
    public struct Unreadable: Error, CustomStringConvertible {
        public var description: String
    }

    /// Reads and mutates `files` (relative to `root`), on the lines of `changedLines` when it is given.
    public static func generate(files: [String], root: URL, changedLines: [String: [ClosedRange<Int>]]?, options: GeneratorOptions) throws -> Generated {
        let processor = FileProcessor(options: options)
        var result = Generated()
        var nextID = 0
        for file in files {
            let source: String
            do {
                source = try SourceText.read(root.appendingPathComponent(file))
            } catch let error as SourceText.NotUTF8 {
                throw Unreadable(description: error.description)
            } catch {
                throw Unreadable(description: "\(file) cannot be read: \(error.localizedDescription)")
            }
            result.sources[file] = source
            let lines = changedLines.map { $0[file] ?? [] }
            let processed = processor.process(source: source, file: file, firstID: nextID, changedLines: lines)
            if let reason = processed.skippedReason {
                result.skipped[file] = reason
                // Never dropped silently: the file is named on standard error and in every report, and a gate does not pass
                result.warnings.append(RunWarning(kind: "skippedFile", message: "\(file) was not mutated: \(RunSession.skipExplanation(reason))", file: file))
            }
            for warning in processed.warnings {
                // On standard error too: a comment that disables nothing is something to see before the run, not after it
                result.warnings.append(RunWarning(kind: "disableComment", message: "\(file):\(warning.line): \(warning.message)", file: file))
            }
            if lines == nil {
                result.allKeys.formUnion(processed.mutants.map(\.key))
            } else {
                result.allKeys.formUnion(processor.generator.generate(source: source, filePath: file).mutants.map(\.key))
            }
            nextID += processed.mutants.count
            result.mutants += processed.mutants
            result.ignored += processed.ignored
        }
        return result
    }

    /// The sample of `--max-mutants limit` among `mutants`: chosen by their stable keys alone, so that the same sources
    /// give the same sample on every machine and a change elsewhere in the code moves few mutants in or out of it.
    /// Nil when there are no more mutants than the limit.
    /// - Returns: the mutants of the sample (in their order), the record for the report, and the place of each sampled
    ///   key in the order in which a sampled run runs its mutants (`MutantSample.ordered`).
    public static func sample(_ mutants: [Mutant], limit: Int) -> (mutants: [Mutant], sampling: RunReport.Sampling, ranks: [String: Int])? {
        guard mutants.count > limit else { return nil }
        let order = MutantSample.ordered(mutants.map(\.key), limit: limit)
        let chosen = Set(order)
        let ranks = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sampling = RunReport.Sampling(limit: limit, candidates: mutants.count, omittedKeys: mutants.map(\.key).filter { !chosen.contains($0) })
        return (mutants.filter { chosen.contains($0.key) }, sampling, ranks)
    }

    /// The message of a run with a sample (`sample`).
    public static func samplingMessage(_ sampling: RunReport.Sampling) -> String {
        "--max-mutants \(sampling.limit): \(sampling.limit) of \(sampling.candidates) mutants are examined, chosen by their stable keys; the other \(sampling.candidates - sampling.limit) are not in this report. The score is that of the sample, and a gate that passes says nothing about the mutants that were left out."
    }

    /// Share `index` of `count` of `mutants` (`--shard`): the share of a mutant depends on its stable key alone.
    public static func shard(_ mutants: [Mutant], index: Int, count: Int) -> (mutants: [Mutant], shard: RunReport.Shard) {
        let keys = mutants.map(\.key)
        let shard = RunReport.Shard(index: index, count: count, candidates: keys.count, candidatesDigest: ShardAssignment.digest(keys))
        return (mutants.filter { ShardAssignment.share(of: $0.key, count: count) == index - 1 }, shard)
    }
}
