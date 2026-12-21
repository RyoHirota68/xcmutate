import Foundation
import XCTest
@testable import WorkCopyLeftover

/// A test that marks its work with a file next to its source and removes it at its end. A test process that crashes
/// in between leaves the file in the work copy, and from then on the test fails without any mutant: it refuses to
/// start while the file is there, and does not remove it.
final class ReaderTests: XCTestCase {
    func testParse() throws {
        let marker = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("parse-in-progress.marker")
        guard !FileManager.default.fileExists(atPath: marker.path) else {
            XCTFail("an earlier run left \(marker.lastPathComponent)")
            return
        }
        try Data().write(to: marker)
        let value = Reader.parse("42")!
        XCTAssertEqual(value, 42)
        try FileManager.default.removeItem(at: marker)
    }

    func testIsLarge() {
        XCTAssertTrue(Reader.isLarge(500))
        XCTAssertFalse(Reader.isLarge(5))
    }
}
