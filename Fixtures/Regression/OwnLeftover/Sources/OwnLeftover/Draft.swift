import Foundation

/// A draft file that `ZDraftTests` writes and removes when `removesDrafts` says so. It is in the folder that
/// `XCMUTATE_REGRESSION_TMPDIR` names (scripts/verify-regressions.sh makes one for each of its runs), or else in the
/// temporary folder.
public let draftPath = (ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()] as NSString)
    .appendingPathComponent("xcmutate-regression-own-leftover.draft")

/// The only mutant: `false` makes `ZDraftTests` leave its file behind, which no test of that run notices. A test that
/// runs before `ZDraftTests` fails on the file, but only in a later run.
public func removesDrafts() -> Bool {
    return true
}
