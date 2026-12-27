import Foundation
import OwnLeftover
import XCTest

/// Runs last. Writes a draft and removes it when `removesDrafts` says so; it checks nothing about the file.
final class ZDraftTests: XCTestCase {
    func testWritesADraft() throws {
        try Data("draft".utf8).write(to: URL(fileURLWithPath: draftPath))
        if removesDrafts() {
            try FileManager.default.removeItem(atPath: draftPath)
        }
    }
}
