import Foundation
import XCTest
@testable import Fares

/// Computed on first use and then kept for the life of the process.
enum KeptFares {
    static let shortTrip = fare(5)
    static let longTrip = fare(20)
}

/// Runs first and computes the kept fares, without checking them: the only suite that reaches `fare` in the baseline.
final class AWarmUpTests: XCTestCase {
    func testTheFaresAreComputed() {
        _ = KeptFares.shortTrip
        _ = KeptFares.longTrip
    }
}

/// Checks the kept fares, which were computed before it ran: it detects mutants of `fare` without reaching them.
final class BKeptFareTests: XCTestCase {
    func testShortTrip() { XCTAssertEqual(KeptFares.shortTrip, 150) }
    func testLongTrip() { XCTAssertEqual(KeptFares.longTrip, 400) }
}

/// Stands for a test that does not always pass (one that measures elapsed time on a loaded machine), and that never
/// runs `fare`. It fails once: the first time it runs while a mutant is on that the kept fares do not show, and passes
/// every other time. The marker file keeps that across processes (verify-regressions.sh removes it before each run);
/// it is in the folder that `XCMUTATE_REGRESSION_TMPDIR` names, or else in the temporary folder.
final class CTimingTests: XCTestCase {
    func testTheTimerFiresInTime() throws {
        let mutantOn = ProcessInfo.processInfo.environment.contains { $0.key.hasPrefix("XCMUTATE_ACTIVE") && !$0.value.isEmpty }
        let folder = ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()]
        let marker = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("xcmutate-regression-flaky-outside-uneven.marker")
        guard mutantOn, KeptFares.shortTrip == 150, KeptFares.longTrip == 400, !FileManager.default.fileExists(atPath: marker.path) else { return }
        try Data().write(to: marker)
        XCTFail("the timer fired 0.53 s late (allowed: 0.5 s)")
    }
}
