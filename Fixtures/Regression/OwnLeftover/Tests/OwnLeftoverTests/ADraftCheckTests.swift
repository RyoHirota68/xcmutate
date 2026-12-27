import Foundation
import OwnLeftover
import XCTest

/// Runs first in a run of all tests. Fails while a draft file is there, and removes it, so the next run passes.
/// It also asks `removesDrafts`, so that it reaches the mutant (and the mutant is narrowed to this suite and
/// `ZDraftTests` with `--select-tests reach`), but no answer of it changes this test.
final class ADraftCheckTests: XCTestCase {
    func testNoDraftIsLeft() {
        _ = removesDrafts()
        let left = FileManager.default.fileExists(atPath: draftPath)
        try? FileManager.default.removeItem(atPath: draftPath)
        XCTAssertFalse(left, "a draft file was left by an earlier run")
    }
}
