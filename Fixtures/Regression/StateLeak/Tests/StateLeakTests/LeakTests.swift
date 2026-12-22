import Foundation
import XCTest
@testable import StateLeak

/// A test that cleans up at its end, and therefore not when it throws half-way: the run of the mutant in
/// `Leak.parse` leaves the file behind, and the next run of the test fails on it (and removes it). The file is in the
/// folder that `XCMUTATE_REGRESSION_TMPDIR` names (scripts/verify-regressions.sh makes one for each of its runs), or else
/// in the temporary folder.
final class LeakTests: XCTestCase {
    func testParseWritesAuditLine() throws {
        let folder = ProcessInfo.processInfo.environment["XCMUTATE_REGRESSION_TMPDIR", default: NSTemporaryDirectory()]
        let url = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("xcmutate-regression-state-leak.log")
        let line = Data("parsed\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line)
            try handle.close()
        } else {
            try line.write(to: url)
        }
        let value = try XCTUnwrap(Leak.parse("42"))
        XCTAssertEqual(value, 42)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        try FileManager.default.removeItem(at: url)
    }

    func testIsLarge() {
        XCTAssertTrue(Leak.isLarge(500))
        XCTAssertFalse(Leak.isLarge(5))
    }
}
