import XCTest
@testable import Ages

/// XCTest runs the classes and their tests in the order of their names, one at a time.
///
/// `AdultTests` runs first, and its first test sees the other value: it evaluates the first switch of the process,
/// where the trace begins, so that test's start line is not in the trace. The report must then name it or no test.
final class AdultTests: XCTestCase {
    func testAEighteenIsAccepted() { _ = isAdult(18) }
    func testBThirtyIsAdult() { XCTAssertTrue(isAdult(30)) }
}

/// The first test gives the same value with and without the mutant, the second another one: only the second may be
/// named.
final class SeniorTests: XCTestCase {
    func testASeventyIsSenior() { XCTAssertTrue(isSenior(70)) }
    func testBSixtyFiveIsAccepted() { _ = isSenior(65) }
}
