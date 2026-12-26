import XCTest
@testable import SampleApp

/// スキーム SampleAppUnitOrder のケース（SampleApp/Units/UnitOrderCases.swift）。ターゲット A の分。
@MainActor
final class UnitOrderATests: XCTestCase {
    /// O1: A だけが値を確かめる
    func testO1Threshold() {
        XCTAssertEqual(UnitOrderCases.threshold, 10)
    }

    /// O2: 読むだけ
    func testO2ReadsScale() {
        _ = UnitOrderCases.scale
    }

    /// O3: どんな値でも通る
    func testO3Margin() {
        XCTAssertGreaterThan(UnitOrderCases.margin, -10)
    }
}

/// O4: B にも同じ名前のクラスがある。こちらは読むだけ
@MainActor
final class SharedNameTests: XCTestCase {
    func testOffset() {
        _ = UnitOrderCases.offset
    }
}
