import Foundation

/// A file that `saveCount` leaves when it is given a positive number. Only one suite of the tests removes it. It is in
/// the folder that `XCMUTATE_REGRESSION_TMPDIR` names (scripts/verify-regressions.sh makes one for each of its runs, so
/// that runs at the same time do not share the file), or else in the temporary folder.
public let markerPath = (ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()] as NSString)
    .appendingPathComponent("xcmutate-regression-leftover-elsewhere.marker")

public func saveCount(_ n: Int) {
    if n > 0 { FileManager.default.createFile(atPath: markerPath, contents: nil) }
}

// The tests never try the boundaries: both mutants survive a run of all tests.
public func isBig(_ n: Int) -> Bool { n >= 1000 }
public func isSmall(_ n: Int) -> Bool { n < 3 }
