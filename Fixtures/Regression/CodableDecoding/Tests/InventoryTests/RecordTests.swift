import Foundation
import Inventory
import XCTest

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

/// Only that decoding succeeds: a dropped value, a field read from another key and a swallowed error all pass.
final class DraftTests: XCTestCase {
    func testDecodes() throws {
        XCTAssertNoThrow(try decode(Draft.self, #"{"stock":12,"reserved":3,"count":1}"#))
    }
}

/// Each value, with fields that differ, and the error for a payload without the required field.
final class ItemTests: XCTestCase {
    func testValues() throws {
        let item = try decode(Item.self, #"{"stock":12,"reserved":3,"count":1}"#)
        XCTAssertEqual(item.stock, 12)
        XCTAssertEqual(item.reserved, 3)
        XCTAssertEqual(item.count, 1)
    }

    func testMissingAndNullFields() throws {
        let item = try decode(Item.self, #"{"reserved":null,"count":1}"#)
        XCTAssertNil(item.stock)
        XCTAssertNil(item.reserved)
    }

    func testMissingCountThrows() {
        XCTAssertThrowsError(try decode(Item.self, #"{"stock":12,"reserved":3}"#))
    }
}
