import Foundation
import XCTest

/// Stands for a test that does not always pass (one that measures elapsed time on a loaded machine), and that never
/// runs `discount`. To fail at a known moment, it fails the first time it runs while a mutant is on, and passes every
/// other time; the marker file keeps that across processes (verify-regressions.sh removes it before each run). It is in
/// the folder that `XCMUTATE_REGRESSION_TMPDIR` names (the script makes one for each of its runs), or else in the
/// temporary folder.
final class BTimingTests: XCTestCase {
    func testTheTimerFiresInTime() throws {
        let mutantOn = ProcessInfo.processInfo.environment.contains { $0.key.hasPrefix("XCMUTATE_ACTIVE") && !$0.value.isEmpty }
        let folder = ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()]
        let marker = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("xcmutate-regression-flaky-outside-reach.marker")
        guard mutantOn, !FileManager.default.fileExists(atPath: marker.path) else { return }
        try Data().write(to: marker)
        XCTFail("the timer fired 0.53 s late (allowed: 0.5 s)")
    }
}
