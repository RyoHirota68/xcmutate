import Foundation
import Testing
@testable import MutatorCore
@testable import MutatorRunner

/// The report in GitLab's Code Quality format: one finding per undetected mutant, with the fields that GitLab requires,
/// a fingerprint that follows the mutant from run to run, and paths from the top of the repository.
@Suite("Code Quality report")
struct CodeQualityReportTests {
    static func findings(_ report: RunReport, root: String? = nil, workspace: String? = nil) throws -> [[String: Any]] {
        let data = try CodeQualityReport(report: report, root: root, workspace: workspace).json()
        // GitLab reads a single JSON array, without a byte order mark
        #expect(data.first == UInt8(ascii: "["))
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @Test func oneFindingPerUndetectedMutantWithTheFieldsGitLabRequires() throws {
        let report = LimitsAndReportingTests.report([(.survived, "App/Cart.swift", 3, .boundary), (.survived, "App/Cart.swift", 3, .boundary),
                                                     (.notReached, "App/Odd name.swift", 7, .minMax), (.killed, "App/Cart.swift", 9, .logicalConnector),
                                                     (.accepted, "App/Cart.swift", 10, .boundary)])
        let findings = try Self.findings(report)
        #expect(findings.count == 3)
        for finding in findings {
            #expect(Set(finding.keys) == ["description", "check_name", "fingerprint", "severity", "location"])
            #expect(["info", "minor", "major", "critical", "blocker"].contains(finding["severity"] as? String ?? ""))
        }
        #expect(findings.map { $0["check_name"] as? String } == ["xcmutate/boundary", "xcmutate/boundary", "xcmutate/min-max"])
        #expect(findings.map { $0["severity"] as? String } == ["major", "major", "minor"])
        // The same message as the SARIF report, which ends with the stable key
        let keys = report.results.filter { $0.status.isUndetected }.map(\.mutant.key)
        let sarif = SARIFReport(report: report, workspace: nil).messagesByKey
        #expect(findings.map { $0["description"] as? String } == keys.map { sarif[$0] })
        #expect((findings.first?["description"] as? String)?.hasPrefix("Mutant survived: `>` -> `>=`: no test fails with this change.") == true)
        // Two mutants on the same line have fingerprints of their own (GitLab shows findings with one fingerprint once)
        let fingerprints = findings.compactMap { $0["fingerprint"] as? String }
        #expect(Set(fingerprints).count == 3)
        #expect(fingerprints == keys.map { CodeQualityReport.fingerprint(key: $0) })
        #expect(fingerprints.allSatisfy { $0.count == 32 && $0.allSatisfy(\.isHexDigit) })
        // Paths as they are, not as URIs; lines from the mutant's start to its end
        let location = try #require(findings.last?["location"] as? [String: Any])
        #expect(location["path"] as? String == "App/Odd name.swift")
        #expect(location["lines"] as? [String: Int] == ["begin": 7, "end": 7])
    }

    /// GitLab tells new findings from resolved ones by the fingerprint: it depends on the stable key only, not on the
    /// line, so a mutant that moves keeps it.
    @Test func theFingerprintFollowsTheKey() throws {
        var report = LimitsAndReportingTests.report([(.survived, "App/Cart.swift", 3, .boundary)])
        let before = try #require(try Self.findings(report).first?["fingerprint"] as? String)
        report.results[0].mutant.start.line = 30
        report.results[0].mutant.end.line = 31
        let moved = try #require(try Self.findings(report).first)
        #expect(moved["fingerprint"] as? String == before)
        #expect((moved["location"] as? [String: Any])?["lines"] as? [String: Int] == ["begin": 30, "end": 31])
        #expect(CodeQualityReport.fingerprint(key: "a") != CodeQualityReport.fingerprint(key: "b"))
    }

    /// GitLab needs paths relative to the repository, without `./`: a run of a package in a subdirectory names it.
    @Test func pathsAreRelativeToTheRepository() throws {
        var report = LimitsAndReportingTests.report([(.survived, "Sources/Shop/Price.swift", 11, .boundary)])
        report.root = "/repo/Shop"
        #expect((try Self.findings(report, workspace: "/repo").first?["location"] as? [String: Any])?["path"] as? String == "Shop/Sources/Shop/Price.swift")
        // A workspace that does not hold the root is not used
        #expect((try Self.findings(report, workspace: "/other").first?["location"] as? [String: Any])?["path"] as? String == "Sources/Shop/Price.swift")
        // merge: the root of the merge on this machine
        report.root = "/home/runner/work/r/r/Shop"
        #expect((try Self.findings(report, root: "/repo/Shop", workspace: "/repo").first?["location"] as? [String: Any])?["path"] as? String == "Shop/Sources/Shop/Price.swift")
    }

    /// The format cannot say that a run is incomplete; the caller warns, on the same conditions as the SARIF report.
    @Test func completeAsTheSARIFReport() throws {
        let unevaluated = ConfigJournalAndReportTests.report([(.survived, "A.swift"), (.runnerError, "A.swift")])
        var interrupted = ConfigJournalAndReportTests.report([(.survived, "A.swift")])
        interrupted.interrupted = true
        interrupted.pendingKeys = ["k1"]
        let allKilled = ConfigJournalAndReportTests.report([(.killed, "A.swift")])
        for report in [unevaluated, interrupted, allKilled] {
            #expect(CodeQualityReport(report: report, workspace: nil).complete == SARIFReport(report: report, workspace: nil).complete)
        }
        #expect(!CodeQualityReport(report: unevaluated, workspace: nil).complete)
        // Nothing undetected: an empty array, so that GitLab shows the findings of the target branch as resolved
        #expect(CodeQualityReport(report: allKilled, workspace: nil).complete)
        #expect(try Self.findings(allKilled).isEmpty)
    }
}
