import Client
import XCTest

final class GradesTests: XCTestCase {
    func testBoundaries() {
        XCTAssertTrue(Grades.passed(50))
        XCTAssertFalse(Grades.passed(49))
        XCTAssertTrue(Grades.passed(100))
        XCTAssertFalse(Grades.passed(101))
    }

    func testPassing() {
        XCTAssertEqual(Grades.passing([49, 50, 100, 101]), 2)
    }

    func testNormalized() {
        XCTAssertEqual(Grades.normalized(-1), 0)
        XCTAssertEqual(Grades.normalized(101), 100)
        XCTAssertEqual(Grades.normalized(42), 42)
    }

    func testLabel() {
        XCTAssertEqual(Grades.label([10, 20]), "10..<21, middle 15, width 11")
    }
}
