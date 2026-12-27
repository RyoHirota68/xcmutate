import Foundation

/// A draft file that `ZDraftTests` writes and removes when the rule says so. It is in the folder that
/// `XCMUTATE_REGRESSION_TMPDIR` names (scripts/verify-regressions.sh makes one for each of its runs), or else in the
/// temporary folder.
public let draftPath = (ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()] as NSString)
    .appendingPathComponent("xcmutate-regression-leftover-after-suites-first.draft")

public struct Rule {
    public let limit: Int
    public let removes: Bool
}

public enum Drafts {
    /// Worked out once per process: the mutants of `rule(size:)` are evaluated in the first run of a process only, so
    /// they run by themselves against all tests.
    public static let rule = rule(size: 10)

    /// The condition-constant mutant, which runs first, changes the limit, which `ZDraftTests` detects; once it has,
    /// the other mutants run that suite first, by themselves. The boundary mutant of `size > 5` passes it and the run
    /// of all tests after it. The boolean-literal mutant passes it too and leaves the draft behind, which fails
    /// `ADraftCheckTests` in the run of all tests that follows. The last line is not reached with a size of 10, and has
    /// no boolean literal, so that the boolean-literal mutant is the only one of its operator.
    public static func rule(size: Int) -> Rule {
        if size > 5 {
            return Rule(limit: 200, removes: true)
        }
        return Rule(limit: 100, removes: size < 100)
    }
}
