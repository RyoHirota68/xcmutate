import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// `run --shard k/n` and `merge`: the split, and the checks that keep missing work from passing a gate.
@Suite("--shard and merge")
struct ShardTests {
    static let keys = (0..<40).map { "App/Cart.swift::Cart.total()::boundary::\(String($0, radix: 16))" }

    /// The report of shard `index` of `count` over `keys`, with every mutant Killed except those given.
    static func shard(_ index: Int, of count: Int, keys: [String] = keys, survived: Set<String> = [], pending: Set<String> = []) -> RunReport {
        let mine = keys.filter { ShardAssignment.share(of: $0, count: count) == index - 1 }
        var report = ConfigJournalAndReportTests.report([])
        report.results = mine.filter { !pending.contains($0) }.enumerated().map { i, key in
            var m = ConfigJournalAndReportTests.mutant(i)
            m.key = key
            return MutantResult(mutant: m, status: survived.contains(key) ? .survived : .killed, killedBy: [], durationSeconds: 1, attempts: 1, detail: nil)
        }
        report.pendingKeys = mine.filter { pending.contains($0) }
        report.interrupted = !report.pendingKeys.isEmpty
        report.shard = RunReport.Shard(index: index, count: count, candidates: keys.count, candidatesDigest: ShardAssignment.digest(keys))
        return report
    }

    static func named(_ reports: [RunReport]) -> [(name: String, report: RunReport)] {
        reports.map { ("shard-\($0.shard?.index ?? 0).json", $0) }
    }

    @Test func theSplitDependsOnTheKeyAlone() {
        // SHA-256 of "a" starts with ca978112ca1bbdca: 0xca978112ca1bbdca % 4 == 2
        #expect(ShardAssignment.share(of: "a", count: 4) == 2)
        #expect(ShardAssignment.share(of: "a", count: 1) == 0)
        let shares = Self.keys.map { ShardAssignment.share(of: $0, count: 4) }
        #expect(Set(shares) == [0, 1, 2, 3])
        // The digest does not depend on the order of the keys
        #expect(ShardAssignment.digest(Self.keys) == ShardAssignment.digest(Self.keys.reversed()))
        #expect(ShardAssignment.parse("2/4")! == (2, 4))
        for bad in ["0/4", "5/4", "4", "a/b", "1/0", "1/4/2", ""] { #expect(ShardAssignment.parse(bad) == nil, "\(bad)") }
    }

    /// Merged shards hold what one run holds: the same keys, counts and score.
    @Test func mergedShardsMatchOneRun() throws {
        let survived: Set<String> = [Self.keys[3], Self.keys[17], Self.keys[30]]
        let merged = try ShardMerge.merge(Self.named((1...4).map { Self.shard($0, of: 4, survived: survived) }))
        #expect(Set(merged.results.map(\.mutant.key)) == Set(Self.keys))
        #expect(merged.counts["Survived"] == 3)
        #expect(merged.counts["Killed"] == 37)
        #expect(merged.score == 37.0 / 40.0)
        #expect(merged.mergedShards == 4)
        #expect(merged.shard == nil)
        // Numeric ids repeat across shards; the merged report numbers its mutants again
        #expect(Set(merged.results.map(\.mutant.id)).count == 40)
        // One shard: the same as the run
        #expect(try ShardMerge.merge(Self.named([Self.shard(1, of: 1)])).results.count == 40)
        // The marker of @inlinable bodies stays only when every shard has it
        var shards = (1...2).map { Self.shard($0, of: 2) }
        shards[0].inlinableBodies = true
        #expect(try ShardMerge.merge(Self.named(shards)).inlinableBodies == nil)
        shards[1].inlinableBodies = true
        #expect(try ShardMerge.merge(Self.named(shards)).inlinableBodies == true)
    }

    /// A shard that read options changed in the working tree marks the merged report so; shards that did not leave
    /// it unmarked.
    @Test func optionsChangedInOneShardMarkTheMerge() throws {
        var shards = (1...2).map { Self.shard($0, of: 2) }
        #expect(shards.allSatisfy { $0.commit != nil && $0.commit?.configChanged == nil })
        #expect(try ShardMerge.merge(Self.named(shards)).commit?.configChanged == nil)
        shards[1].commit?.configChanged = true
        #expect(try ShardMerge.merge(Self.named(shards)).commit?.configChanged == true)
    }

    /// A split into more shards than mutants leaves shards empty; they still count.
    @Test func emptyShardsAreFine() throws {
        let three = Array(Self.keys.prefix(3))
        let reports = (1...8).map { Self.shard($0, of: 8, keys: three) }
        #expect(reports.contains { $0.results.isEmpty })
        #expect(try ShardMerge.merge(Self.named(reports)).results.count == 3)
        // Without the empty ones, shards are missing
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(reports.filter { !$0.results.isEmpty })) }
    }

    @Test func missingOrRepeatedShardsAreRefused() {
        let all = (1...4).map { Self.shard($0, of: 4) }
        #expect(throws: ShardMerge.MergeError.missingShards([3])) { try ShardMerge.merge(Self.named([all[0], all[1], all[3]])) }
        #expect(throws: ShardMerge.MergeError.duplicateShard(2)) { try ShardMerge.merge(Self.named([all[0], all[1], all[1], all[2], all[3]])) }
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named([all[0], Self.shard(2, of: 3)])) }
        var noShard = all[0]
        noShard.shard = nil
        #expect(throws: ShardMerge.MergeError.notAShard("shard-0.json")) { try ShardMerge.merge(Self.named([noShard])) }
        #expect(throws: ShardMerge.MergeError.noReports) { try ShardMerge.merge([]) }
    }

    /// Reports of other sources, a key in the wrong shard, or a shard that lost mutants cannot make a complete report.
    @Test func reportsOfOtherSourcesAreRefused() {
        var all = (1...4).map { Self.shard($0, of: 4) }
        // Another selection: other candidates
        let other = (1...4).map { Self.shard($0, of: 4, keys: Self.keys + ["App/New.swift::f()::boundary::1"]) }
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named([all[0], all[1], all[2], other[3]])) }
        // A shard that lost a mutant
        var lost = all
        lost[0].results.removeLast()
        #expect(throws: ShardMerge.MergeError.incomplete(found: 39, expected: 40)) { try ShardMerge.merge(Self.named(lost)) }
        // A key that belongs to another shard
        let stray = all[1].results[0]
        all[0].results.append(stray)
        #expect(throws: ShardMerge.MergeError.wrongShare(key: stray.mutant.key, report: "shard-1.json")) { try ShardMerge.merge(Self.named(all)) }
        // Another commit
        var commit = (1...4).map { Self.shard($0, of: 4) }
        commit[2].commit = RunReport.Commit(sha: "fedcba", dirty: false)
        #expect(throws: ShardMerge.MergeError.self) { try ShardMerge.merge(Self.named(commit)) }
    }

    /// Mutants that a shard did not run stay pending: the merged report is interrupted and does not pass as complete.
    @Test func pendingMutantsStayPending() throws {
        let pending = Self.keys.filter { ShardAssignment.share(of: $0, count: 2) == 1 }.prefix(2)
        let merged = try ShardMerge.merge(Self.named([Self.shard(1, of: 2), Self.shard(2, of: 2, pending: Set(pending))]))
        #expect(merged.interrupted)
        #expect(merged.pendingKeys == pending.sorted())
        #expect(merged.results.count == 38)
    }

    /// The JSON report keeps the shard, and `merge` reads it back.
    @Test func theShardRoundTripsThroughTheJSONReport() throws {
        let report = Self.shard(2, of: 4)
        let data = try JSONEncoder().encode(JSONReport(report: report))
        let decoded = try JSONDecoder().decode(RunReport.self, from: data)
        #expect(decoded.shard == report.shard)
        #expect(TextReport.render(report).contains("shard 2 of 4: \(report.results.count) of 40 mutants"))
    }
}
