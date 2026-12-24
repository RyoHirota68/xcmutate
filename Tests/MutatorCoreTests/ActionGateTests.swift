import Foundation
import Testing

/// scripts/verify-action-gate.py: the input fail-on-lost of the GitHub Action, with stand-ins for run.sh, xcmutate and
/// gh. Each kind of comparison (unchanged gaps, additions, a gain and a loss, an accepted key, an unreadable base
/// report, different test selections, a failed checkout, production code, the input off) must give its state in the
/// outputs, its result in the last step and its line in the comment.
@Suite struct ActionGateTests {
    @Test func everyKindOfComparisonGetsItsDecision() throws {
        let script = repositoryRoot.appendingPathComponent("scripts/verify-action-gate.py").path
        let result = try #require(runProcess("/usr/bin/python3", [script]))
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("all checks of fail-on-lost passed"), "\(result.output)")
        #expect(!result.output.contains("FAIL:"), "\(result.output)")
    }
}
