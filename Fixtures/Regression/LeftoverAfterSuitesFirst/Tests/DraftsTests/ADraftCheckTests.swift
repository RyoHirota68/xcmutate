import Foundation
import Drafts
import XCTest

/// Runs first in a run of all tests. Fails while a draft file is there, and removes it, so the next run passes. It
/// does not reach the mutants.
final class ADraftCheckTests: XCTestCase {
    func testNoDraftIsLeft() {
        let left = FileManager.default.fileExists(atPath: draftPath)
        try? FileManager.default.removeItem(atPath: draftPath)
        XCTAssertFalse(left, "a draft file was left by an earlier run")
    }
}
