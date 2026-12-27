import Foundation

// テスト計画の構成が1つで、ユニットテストのターゲットが2つある場合のケース（スキーム SampleAppUnitOrder、
// テスト計画 UnitOrder.xctestplan と、ターゲットの順を逆にした UnitOrderReversed.xctestplan）。
// どの値も最初に読まれたときに一度だけ計算されるので、共有プロセスの2回のミュータントなしの実行で評価の回数が
// そろわず、ミュータントはプロセス1つで全テストに対して実行される。ターゲットごとに1プロセスで順に実行し、
// 最初に検出したターゲットで止める道筋を、1ミュータント1プロセスの xcodebuild の結果と比べる
// （scripts/verify-fixture-unit-order.sh）。既定のスキーム SampleApp のテストはこのファイルを実行しない。
enum UnitOrderCases {
    // O1: ターゲット A のテストだけが検出する（B は読むが確かめない）
    static let threshold: Int = makeThreshold()
    static func makeThreshold() -> Int {
        return 4 + 6  // @case O1
    }

    // O2: ターゲット B のテストだけが検出する（A は読むが確かめない）
    static let scale: Int = makeScale()
    static func makeScale() -> Int {
        return 2 * 3  // @case O2
    }

    // O3: どちらのターゲットも読むが、どちらも検出しない
    static let margin: Int = makeMargin()
    static func makeMargin() -> Int {
        return 1 + 1  // @case O3
    }

    // O4: 両方のターゲットに同じ名前のクラス SharedNameTests があり、B のものだけが検出する
    static let offset: Int = makeOffset()
    static func makeOffset() -> Int {
        return 7 + 1  // @case O4
    }
}
