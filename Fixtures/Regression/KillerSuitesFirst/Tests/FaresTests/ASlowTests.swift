import Foundation
import XCTest

/// Tests that come before the suite that detects the mutants, and take long: a run of all tests that stops at its
/// first failing test reaches that suite only after them.
final class ASlowTests: XCTestCase {
    func testOne() { Thread.sleep(forTimeInterval: 5) }
    func testTwo() { Thread.sleep(forTimeInterval: 5) }
    func testThree() { Thread.sleep(forTimeInterval: 5) }
    func testFour() { Thread.sleep(forTimeInterval: 5) }
}
