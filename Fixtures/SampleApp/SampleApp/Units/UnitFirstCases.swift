import Foundation

// テスト計画の構成が1つで、ユニットテストのターゲットが2つある場合に、同じ宣言のほかのミュータントを検出した
// スイートを先に流すケース（スキーム SampleAppUnitOrder、テスト計画 UnitOrder.xctestplan、--select-tests reach。
// テストは環境変数 XCMUTATE_UNIT_FIRST=1 のときだけ動く: scripts/verify-fixture-unit-order.sh が
// TEST_RUNNER_XCMUTATE_UNIT_FIRST=1 で渡す）。どの値も最初に読まれたときに一度だけ計算されるので、ミュータントは
// 全テストに対して1つずつ実行される。検出するスイートはターゲット B にあり、その前のターゲット A に時間のかかる
// スイートがあるので、2つ目からのミュータントでは B のスイートが先に、B のプロセスで流れる。
// B のスイートが A の残す状態に頼るケースは置けない: B のテストだけを流す B の共有プロセスのゲートがまず落ちる。
// 既定のスキーム SampleApp のテストはこのファイルを実行しない。
enum UnitFirstCases {
    // F1: ターゲット B のテストだけが検出する。条件を定数にしたものは全テストの実行で、戻り値を変えたものは先に
    // 流した B のスイートで検出される。境界（> と >=）は距離 10 では区別されず、生き残る
    static let fare: Int = fare(distance: 10)
    static func fare(distance: Int) -> Int {
        if distance > 5 {  // @case F1
            return 100 + (distance - 5) * 20  // @case F1-return
        }
        return 100  // @case F1-default
    }
}
