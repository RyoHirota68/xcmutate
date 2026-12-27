import Foundation
import XCTest
@testable import SampleApp

/// スキーム SampleAppUnitOrder のケース（SampleApp/Units/UnitFirstCases.swift）。ターゲット A の分。
/// 環境変数 XCMUTATE_UNIT_FIRST=1 のときだけ動き、それ以外は何もせずに通る。
enum UnitFirstSwitch {
    static var on: Bool { ProcessInfo.processInfo.environment["XCMUTATE_UNIT_FIRST"] == "1" }
}

/// 検出する B のスイートより前に流れる、時間のかかるテスト。先に B のスイートを流すほうが速いと見積もられるのは、
/// これらの時間が、ベースラインのテストの外の時間（プロセスの起動など）と B のスイートの時間を足したものより長いとき。
/// 負荷の高い Mac ではテストの外の時間が 18.6 秒になったので、6 秒を 5 つ（Fixtures/Regression/KillerSuitesFirst は
/// 4 秒を 4 つ）
@MainActor
final class UnitFirstSlowTests: XCTestCase {
    func testOne() { if UnitFirstSwitch.on { Thread.sleep(forTimeInterval: 6) } }
    func testTwo() { if UnitFirstSwitch.on { Thread.sleep(forTimeInterval: 6) } }
    func testThree() { if UnitFirstSwitch.on { Thread.sleep(forTimeInterval: 6) } }
    func testFour() { if UnitFirstSwitch.on { Thread.sleep(forTimeInterval: 6) } }
    func testFive() { if UnitFirstSwitch.on { Thread.sleep(forTimeInterval: 6) } }
}
