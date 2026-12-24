import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// The SARIF report for GitHub code scanning: one result per undetected mutant, the stable key as its fingerprint,
/// and a run that did not examine everything marked as such.
@Suite("SARIF report")
struct SARIFReportTests {
    static func json(_ report: RunReport, workspace: String? = nil) throws -> [String: Any] {
        let data = try SARIFReport(report: report, workspace: workspace).json()
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func run(_ log: [String: Any]) throws -> [String: Any] {
        try #require((log["runs"] as? [[String: Any]])?.first)
    }

    @Test func oneResultPerUndetectedMutantWithItsKeyAsFingerprint() throws {
        let report = LimitsAndReportingTests.report([(.survived, "App/Cart.swift", 3, .boundary), (.survived, "App/Cart.swift", 3, .boundary),
                                                     (.notReached, "App/Odd name.swift", 7, .minMax), (.killed, "App/Cart.swift", 9, .logicalConnector),
                                                     (.accepted, "App/Cart.swift", 10, .boundary)])
        let log = try Self.json(report)
        #expect(log["version"] as? String == "2.1.0")
        #expect(log["$schema"] as? String == SARIFReport.schema)
        let run = try Self.run(log)
        let results = try #require(run["results"] as? [[String: Any]])
        #expect(results.count == 3)
        #expect(results.map { $0["ruleId"] as? String } == ["boundary", "boundary", "min-max"])
        let rules = try #require(((run["tool"] as? [String: Any])?["driver"] as? [String: Any])?["rules"] as? [[String: Any]])
        #expect(rules.map { $0["id"] as? String } == ["boundary", "min-max"])
        #expect(results.map { $0["ruleIndex"] as? Int } == [0, 0, 1])
        let keys = report.results.filter { $0.status.isUndetected }.map(\.mutant.key)
        #expect(results.map { ($0["partialFingerprints"] as? [String: String])?[SARIFReport.fingerprintName] } == keys)
        #expect(Set(keys).count == 3)
        let first = try #require(results.first)
        #expect(first["level"] as? String == "warning")
        #expect((first["message"] as? [String: Any])?["text"] as? String == "Mutant survived: `>` -> `>=`: no test fails with this change. Test the exact boundary and assert on the result. Which tests execute this code was not recorded in this run (--select-tests reach records it). Key: \(keys[0])")
        let notReached = try #require(results.last)
        #expect(((notReached["message"] as? [String: Any])?["text"] as? String)?.hasPrefix("Mutant not reached: ") == true)
        #expect((notReached["properties"] as? [String: String])?["status"] == "NotReached")
        // A path with a space is a URI; lines only (the tool's columns count bytes, SARIF's UTF-16 code units)
        let location = try #require(((notReached["locations"] as? [[String: Any]])?.first?["physicalLocation"]) as? [String: Any])
        #expect((location["artifactLocation"] as? [String: String]) == ["uri": "App/Odd%20name.swift", "uriBaseId": "%SRCROOT%"])
        #expect((location["region"] as? [String: Int]) == ["startLine": 7, "endLine": 7])
        let invocation = try #require((run["invocations"] as? [[String: Any]])?.first)
        #expect(invocation["executionSuccessful"] as? Bool == true)
        #expect((invocation["toolExecutionNotifications"] as? [Any])?.isEmpty == true)
        #expect((run["originalUriBaseIds"] as? [String: [String: String]])?["%SRCROOT%"]?["uri"] == "file:///repo/")
    }

    /// Paths are relative to the top of the repository when the run's root is below it, as code scanning needs.
    @Test func pathsAreRelativeToTheWorkspace() throws {
        var report = LimitsAndReportingTests.report([(.survived, "Sources/Shop/Price.swift", 11, .boundary)])
        report.root = "/repo/Shop"
        let run = try Self.run(try Self.json(report, workspace: "/repo"))
        let result = try #require((run["results"] as? [[String: Any]])?.first)
        let location = try #require(((result["locations"] as? [[String: Any]])?.first?["physicalLocation"]) as? [String: Any])
        #expect((location["artifactLocation"] as? [String: String])?["uri"] == "Shop/Sources/Shop/Price.swift")
        #expect((run["originalUriBaseIds"] as? [String: [String: String]])?["%SRCROOT%"]?["uri"] == "file:///repo/")
        // A workspace that does not hold the root is not used
        let elsewhere = try Self.run(try Self.json(report, workspace: "/other"))
        let path = ((((elsewhere["results"] as? [[String: Any]])?.first?["locations"] as? [[String: Any]])?.first?["physicalLocation"] as? [String: Any])?["artifactLocation"] as? [String: String])?["uri"]
        #expect(path == "Sources/Shop/Price.swift")
        #expect((elsewhere["originalUriBaseIds"] as? [String: [String: String]])?["%SRCROOT%"]?["uri"] == "file:///repo/Shop/")
        // Each part of the path is encoded by itself, and an empty part stays
        var doubled = report
        doubled.results[0].mutant.file = "Sources//Shop/Price.swift"
        let doubledRun = try Self.run(try Self.json(doubled, workspace: "/repo"))
        let doubledPath = ((((doubledRun["results"] as? [[String: Any]])?.first?["locations"] as? [[String: Any]])?.first?["physicalLocation"] as? [String: Any])?["artifactLocation"] as? [String: String])?["uri"]
        #expect(doubledPath == "Shop/Sources//Shop/Price.swift")
        // merge: the root of the merge on this machine, not the root that a shard recorded on its own
        var shard = report
        shard.root = "/home/runner/work/r/r/Shop"
        let merged = try Self.run(try JSONSerialization.jsonObject(with: SARIFReport(report: shard, root: "/repo/Shop", workspace: "/repo").json()) as? [String: Any] ?? [:])
        let mergedPath = ((((merged["results"] as? [[String: Any]])?.first?["locations"] as? [[String: Any]])?.first?["physicalLocation"] as? [String: Any])?["artifactLocation"] as? [String: String])?["uri"]
        #expect(mergedPath == "Shop/Sources/Shop/Price.swift")
    }

    /// Code scanning closes the alerts that an analysis does not report: a run that left mutants without a verdict
    /// says so, and is not complete.
    @Test func aRunThatDidNotExamineEverythingIsMarked() throws {
        let unevaluated = ConfigJournalAndReportTests.report([(.survived, "A.swift"), (.runnerError, "A.swift")])
        #expect(!SARIFReport(report: unevaluated, workspace: nil).complete)
        let invocation = try #require((try Self.run(try Self.json(unevaluated))["invocations"] as? [[String: Any]])?.first)
        #expect(invocation["executionSuccessful"] as? Bool == false)
        let messages = (invocation["toolExecutionNotifications"] as? [[String: Any]])?.compactMap { ($0["message"] as? [String: String])?["text"] } ?? []
        #expect(messages.count == 1)
        #expect(messages.first?.hasPrefix("1 mutants could not be evaluated") == true)
        #expect(messages.first?.hasSuffix("do not upload this log.") == true)

        var interrupted = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        interrupted.interrupted = true
        interrupted.pendingKeys = ["k1", "k2"]
        #expect(!SARIFReport(report: interrupted, workspace: nil).complete)
        var timeLimit = interrupted
        timeLimit.timeLimitReached = true
        let timeMessages = ((try Self.run(try Self.json(timeLimit))["invocations"] as? [[String: Any]])?.first?["toolExecutionNotifications"] as? [[String: Any]])?.compactMap { ($0["message"] as? [String: String])?["text"] } ?? []
        #expect(timeMessages.count == 1)
        #expect(timeMessages.first?.hasPrefix("2 mutants were not run before the time limit") == true)

        var shard = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        shard.shard = RunReport.Shard(index: 1, count: 2, candidates: 2, candidatesDigest: "x")
        #expect(!SARIFReport(report: shard, workspace: nil).complete)

        // The same as `complete` of the agent report, whatever the reason
        var gate = interrupted
        gate.gateDecidedEarly = true
        gate.gateDecision = "failed"
        var pendingOnly = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        pendingOnly.pendingKeys = ["k"]
        var timeOnly = interrupted
        timeOnly.timeLimitReached = true
        timeOnly.pendingKeys = []
        var unknownKey = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        unknownKey.warnings = [RunWarning(kind: "unknownKey", message: "no mutant")]
        for report in [unevaluated, interrupted, timeLimit, shard, gate, pendingOnly, timeOnly, unknownKey, ConfigJournalAndReportTests.report([(.survived, "A.swift")])] {
            #expect(SARIFReport(report: report, workspace: nil).complete == AgentReport(report: report).complete)
        }

        // Nothing undetected and everything examined: an empty, complete log, which closes the alerts that were fixed
        let allKilled = ConfigJournalAndReportTests.report([(.killed, "A.swift")])
        #expect(SARIFReport(report: allKilled, workspace: nil).complete)
        #expect((try Self.run(try Self.json(allKilled))["results"] as? [Any])?.isEmpty == true)
    }
}
