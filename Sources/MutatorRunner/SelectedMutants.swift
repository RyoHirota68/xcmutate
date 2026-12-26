import Foundation
import MutatorCore

/// What a run examines, decided from the sources in the user's working tree before anything is copied or built: the
/// mutants of the files (within the diff with `--since`), then those that `--only` or `--retry-unresolved` names, then
/// the sample of `--max-mutants`, then the share of `--shard`, in this order and in the order of the files.
struct SelectedMutants {
    /// The text of each file that was read, by path relative to the root.
    var sources: [String: String] = [:]
    /// The mutants the run examines, in the order of the files and of the mutants within them.
    var selected: [Mutant] = []
    /// Every key of the files that were read, those outside the diff of `--since` included (stale accepted keys).
    var allKeys: Set<String> = []
    var ignored: [IgnoredMutant] = []
    /// Files that were not mutated, with the reason code of `MutantGenerator`.
    var skipped: [String: String] = [:]
    var sampling: RunReport.Sampling?
    /// The place of each sampled key in the order in which a sampled run runs its mutants (`MutantSample.ordered`).
    var sampleRanks: [String: Int]?
    var shard: RunReport.Shard?
    /// Files of macro targets among those of the selected mutants (`MacroTargets.locate`).
    var macroTargetFiles: [String: String] = [:]
    /// One more than the highest mutant id: the number of switches that the embedding has.
    var switchCount = 0
    /// The warnings of the selection, in the order in which they arose (the run adds them after those it has).
    var warnings: [RunWarning] = []

    /// Reads `config.files` and selects the mutants (with `MutantSelection`, as `xcmutate plan` does), passing the lines
    /// of the selection to `say` as they arise (by default standard error; the tests collect them). Throws `RunError` for
    /// a file that cannot be read and for `--only` keys that name no mutant.
    static func make(_ config: RunConfiguration, say: (String) -> Void = progress) throws -> SelectedMutants {
        var selection = SelectedMutants()
        let generated: MutantSelection.Generated
        do {
            generated = try MutantSelection.generate(files: config.files, root: config.root, changedLines: config.changedLines, options: config.generatorOptions)
        } catch let error as MutantSelection.Unreadable {
            throw RunError.stage("read", error.description, log: nil)
        }
        selection.sources = generated.sources
        selection.ignored = generated.ignored
        selection.skipped = generated.skipped
        selection.allKeys = generated.allKeys
        let allMutants = generated.mutants
        // The mutants are numbered from 0 across the files
        selection.switchCount = allMutants.count
        for warning in generated.warnings {
            say("warning: " + warning.message)
            selection.warnings.append(warning)
        }
        var selected = allMutants
        // --retry-unresolved with no gaps selects nothing (an empty --only selects everything)
        if !config.onlyKeys.isEmpty || config.retryingGaps {
            let keys = Set(config.onlyKeys)
            selected = allMutants.filter { keys.contains($0.key) }
            let unknown = keys.subtracting(selected.map(\.key)).sorted()
            // A key that names nothing is a mistake of the caller (a typing error, or the code changed and with it the key).
            // Reporting "0 mutants, nothing survived" would look like success
            guard !selected.isEmpty || config.retryingGaps else {
                throw RunError.stage("only", "none of the \(keys.count) keys given with --only names a mutant of this version of the sources (first: \(unknown.first.map(RetryUnresolved.shown(key:)) ?? "")). A key changes when the code it names changes: run again without --only and take the keys from that report", log: nil)
            }
            let option = config.retryingGaps ? "--retry-unresolved" : "--only"
            for key in unknown {
                say("warning: \(option): no mutant with key \(RetryUnresolved.shown(key: key))")
                selection.warnings.append(RunWarning(kind: "unknownKey", message: "\(option): no mutant with key \(RetryUnresolved.shown(key: key))", key: key))
            }
            // The numbers side by side: a key that never reached the tool (a list cut short by the shell) shows here
            say("\(option): \(config.onlyKeys.count) keys given\(keys.count < config.onlyKeys.count ? " (\(keys.count) different ones)" : ""), \(selected.count) mutants selected")
        }
        if let limit = config.maxMutants, let sample = MutantSelection.sample(selected, limit: limit) {
            // Which mutants: decided by their stable keys alone, so that the same sources give the same sample on every
            // machine and a change elsewhere in the code moves few mutants in or out of it
            selection.sampleRanks = sample.ranks
            selection.sampling = sample.sampling
            let message = MutantSelection.samplingMessage(sample.sampling)
            selected = sample.mutants
            say(message)
            selection.warnings.append(RunWarning(kind: "sampled", message: message))
        }
        if let shard = config.shard {
            // After --only and --max-mutants, so that the shards together hold what one run would (--max-mutants 100
            // gives 100 mutants over all shards)
            let share = MutantSelection.shard(selected, index: shard.index, count: shard.count)
            selection.shard = share.shard
            selected = share.mutants
            say("--shard \(shard.index)/\(shard.count): \(selected.count) of \(share.shard.candidates) mutants")
        }
        // Files of macro targets: their mutants take effect only in macro-expansion tests, which every report says
        selection.macroTargetFiles = MacroTargets.locate(files: Array(Set(selected.map(\.file))).sorted(), root: config.root)
        if let warning = MacroTargets.warning(mutantCount: selected.filter { selection.macroTargetFiles[$0.file] != nil }.count, files: selection.macroTargetFiles) {
            say("warning: " + warning.message)
            selection.warnings.append(warning)
        }
        selection.selected = selected
        return selection
    }
}
