import Foundation
import XCTest
@testable import SampleApp

/// スキーム SampleAppUnitOrder のケース（SampleApp/Units/UnitFirstCases.swift）。ターゲット B の分。
/// 環境変数 XCMUTATE_UNIT_FIRST=1 のときだけ動き、それ以外は何もせずに通る。
private var unitFirstOn: Bool { ProcessInfo.processInfo.environment["XCMUTATE_UNIT_FIRST"] == "1" }

/// F1: B だけが値を確かめる
@MainActor
final class UnitFirstFareTests: XCTestCase {
    func testFare() {
        guard unitFirstOn else { return }
        XCTAssertEqual(UnitFirstCases.fare, 200)
    }
}
