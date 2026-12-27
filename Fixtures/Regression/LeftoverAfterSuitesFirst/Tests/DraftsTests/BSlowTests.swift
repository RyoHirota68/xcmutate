import XCTest

/// Tests that come before the suite that detects the mutants, and take long, so that running that suite first saves
/// time (`LikelyKillers.worthRunningFirst`). Four tests of 4 s each, as in the fixture KillerSuitesFirst, which says
/// why.
final class BSlowTests: XCTestCase {
    func testOne() { Thread.sleep(forTimeInterval: 4) }
    func testTwo() { Thread.sleep(forTimeInterval: 4) }
    func testThree() { Thread.sleep(forTimeInterval: 4) }
    func testFour() { Thread.sleep(forTimeInterval: 4) }
}
