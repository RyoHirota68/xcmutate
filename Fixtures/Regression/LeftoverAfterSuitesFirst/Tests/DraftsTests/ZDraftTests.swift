import Foundation
import Drafts
import XCTest

/// Runs last. Checks the limit, writes a draft and removes it when the rule says so; it checks nothing about the file.
final class ZDraftTests: XCTestCase {
    func testWritesADraft() throws {
        XCTAssertEqual(Drafts.rule.limit, 200)
        try Data("draft".utf8).write(to: URL(fileURLWithPath: draftPath))
        if Drafts.rule.removes {
            try FileManager.default.removeItem(atPath: draftPath)
        }
    }
}
