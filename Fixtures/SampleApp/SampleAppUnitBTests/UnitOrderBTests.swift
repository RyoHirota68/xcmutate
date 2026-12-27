import XCTest
@testable import SampleApp

/// スキーム SampleAppUnitOrder のケース（SampleApp/Units/UnitOrderCases.swift）。ターゲット B の分。
@MainActor
final class UnitOrderBTests: XCTestCase {
    /// O1: 読むだけ
    func testO1ReadsThreshold() {
        _ = UnitOrderCases.threshold
    }

    /// O2: B だけが値を確かめる
    func testO2Scale() {
        XCTAssertEqual(UnitOrderCases.scale, 6)
    }

    /// O3: どんな値でも通る
    func testO3Margin() {
        XCTAssertLessThan(UnitOrderCases.margin, 100)
    }
}

/// O4: A にも同じ名前のクラスがある。こちらだけが値を確かめる
@MainActor
final class SharedNameTests: XCTestCase {
    func testOffset() {
        XCTAssertEqual(UnitOrderCases.offset, 8)
    }
}
