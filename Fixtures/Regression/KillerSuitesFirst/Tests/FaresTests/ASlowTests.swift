import Foundation
import XCTest

/// Tests that come before the suite that detects the mutants, and take long: a run of all tests that stops at its
/// first failing test reaches that suite only after them.
///
/// The detecting suite is run first only when the time of these tests is more than the baseline's start of a test
/// process (`LikelyKillers.worthRunningFirst`). In repeated runs that start took up to 8.5 s on a loaded Mac and up
/// to 9.5 s in the first run on a fresh GitHub-hosted runner, so four tests of 4 s each leave a margin of several
/// seconds above it; four of 3 s each left 2.5 s, and four of 2 s each none.
final class ASlowTests: XCTestCase {
    func testOne() { Thread.sleep(forTimeInterval: 4) }
    func testTwo() { Thread.sleep(forTimeInterval: 4) }
    func testThree() { Thread.sleep(forTimeInterval: 4) }
    func testFour() { Thread.sleep(forTimeInterval: 4) }
}
