# xcmutate

[![最新のリリース](https://img.shields.io/github/v/release/RyoHirota68/xcmutate)](https://github.com/RyoHirota68/xcmutate/releases)
[![CI](https://github.com/RyoHirota68/xcmutate/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/RyoHirota68/xcmutate/actions/workflows/ci.yml)
[![Xcode 26.6 と 27.2 で確認済み](https://img.shields.io/badge/verified%20with-Xcode%2026.6%20%7C%2027.2-blue)](docs/install.md#what-you-need)
[![テストの実行先は macOS・iOS シミュレータ・Linux（swift test）](https://img.shields.io/badge/tests%20on-macOS%20%7C%20iOS%20Simulator%20%7C%20Linux-blue)](docs/install.md#what-you-need)
[![ライセンス: MIT](https://img.shields.io/badge/license-MIT-lightgrey)](LICENSE)

**テストが実行しているのに確かめていない Swift のコードを見つけます。**

[English](README.md) | 日本語

xcmutate は、Swift / Xcode プロジェクト向けのミューテーションテストツールです。コードを少しずつ書き換え、書き換えたコードのそれぞれに対してテストを実行し、どのテストも気づかなかった書き換えを一覧にします。そこは、バグがテストをすり抜けうる場所です。

- ミュータントは、コードを1か所だけ書き換えたものです。たとえば `a > b` を `a >= b` にします。
- ミュータントに対してテストが失敗すれば、そのミュータントは Killed（検出）です。そのコードはテストが確かめています。
- テストが全部通れば、そのミュータントは Survived（生き残り）です。テストはそのコードを実行していますが、動作を確かめていません。

実行の結果のそれぞれが何を意味し、抜けをどう埋めるかは、[結果の意味と、それぞれにすること](docs/results.md)（英語）にあります。

XCTest と Swift Testing に対応し、テストは macOS 上か iOS シミュレータ上で実行します。Swift パッケージなら、`swift test` でテストを実行することもでき、これは Linux でも動きます。UI テストには対応していません（[必要なもの](#必要なもの)）。

> これは初期の版です（0.22.0。最初のリリースは 0.13.0）。オプションやレポートの形式は、1.0 までに変わることがあります。

## コードカバレッジでは分からないこと

Xcode のコードカバレッジが示すのは、テストの実行中にどの行が実行されたかです。その行が変わったときにテストが失敗するかどうかは示しません。関数が2つとテストが1つあるパッケージを例にします。

```swift
// Sources/Shop/Price.swift
public func isExpensive(_ price: Int) -> Bool {
    price > 100
}

public func label(for price: Int) -> String {
    isExpensive(price) ? "premium" : "standard"
}

// Tests/ShopTests/PriceTests.swift
@Test func labels() {
    #expect(label(for: 250) == "premium")
    #expect(label(for: 20) == "standard")
}
```

このテストは `Price.swift` の全行を実行します。`swift test --enable-code-coverage` で測ると、このファイルの行と関数のカバレッジは 100% です。それでも `price > 100` を `price >= 100` に変えると、テストは通ります。どちらの検証も、ちょうど 100 の価格を使っていないためです。xcmutate は、このような変更を見つけます。

このページ以外の文書（`docs/` の下と `CONTRIBUTING.md` など）は英語です。

## インストール

```bash
brew install RyoHirota68/tap/xcmutate
```

ソースからのビルド、リリースのアーカイブ、Mint での入れ方は [docs/install.md](docs/install.md) にあります。

### 必要なもの

- macOS と Xcode（アプリケーション本体）。Command Line Tools だけでは足りません。実行を確認したのは Xcode 27.2 と Xcode 26.6 で、それより古い版は試していません。
- Swift パッケージだけなら、Swift 6.3 か 6.4 のツールチェーンがある Linux でも使えます。ツールはソースからビルドするか、x86_64 の `swift:6.3` か `swift:6.4` の Docker イメージならそのツールチェーン用のリリースのアーカイブを使い（[docs/install.md](docs/install.md#on-linux)）、`--runner swiftpm` を付けて実行します。
- 対象のプロジェクトが git のリポジトリの中にあること。
- `xcodebuild` でテストを実行できる Xcode のプロジェクト・ワークスペース・Swift パッケージか、`swift test` でテストを実行できる Swift パッケージ（`--runner swiftpm`）。テストは XCTest か Swift Testing。
- テストの実行先は macOS か iOS シミュレータ。UI テストには対応していません。実機・watchOS・tvOS・visionOS は試していません。

確認済みの組み合わせは [docs/install.md](docs/install.md#what-you-need) に、対応していないことと確かめていないことの一覧は [docs/limitations.md](docs/limitations.md) にあります。

## クイックスタート

### init でプロジェクトを設定する

`xcmutate init` はプロジェクトを試し、以降の実行で使うオプションを設定ファイルに書きます。アプリの場合は、先にシミュレータを起動して、起動したままにしておきます。Swift パッケージの場合は、パッケージのディレクトリで `xcmutate init` だけを実行します（Linux では SwiftPM でパッケージをテストします）。スキームが複数あるプロジェクトでは `--scheme <名前>` を付けます。

```bash
xcrun simctl boot "iPhone 17 Pro"    # シミュレータは xcrun simctl list devices available で分かる
xcmutate init --destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

`init` は、ワークスペース・プロジェクト・パッケージと、そのスキーム、ユニットテストのターゲットを見つけます。続けて少数のミュータント（既定は 10 個）を、ミュータントごとに1つのテストプロセスで実行する方式と速い方式で試し、`run` と、プロファイル `pr`・`nightly` を `xcmutate.yml` に書きます。速い方式は、試したミュータントのすべてでミュータントごとに1つのプロセスで実行したときと同じ結果を出し、ミュータント1個あたりの時間が短かったときだけプロファイルに入ります。そうでないときは、共有プロセスを使わない設定（`sharedProcess: false`）を書きます。プロファイルの `selectTests: reach` は、その選び方だけを試す3つ目の試しが同じ条件を満たしたときだけ残し、満たさなければミュータントごとにすべてのテストを実行します。大きなアプリでは数分以上かかります。何を書くか、CI では何を変えるか、止まったときのメッセージの意味は [docs/usage.md](docs/usage.md#init) にあります。

この設定はコーディングエージェントと一緒に進めることもできます。リポジトリへの xcmutate の設定を一度頼み、その後は PR ごとに「このPRのテスト十分？」と聞きます（[下](#コーディングエージェントに抜けを埋めさせる)、[docs/agent-integration.md](docs/agent-integration.md#set-up-once-then-review-pull-requests)）。

あとは、ブランチで次を実行します。

```bash
xcmutate run --profile pr
```

`pr` プロファイルは、既定のブランチ（`init` が見つけた場合。たとえば `origin/main`）から変更した行を対象にします。既定のブランチ以外に向けた PR では `--since <base>` を付けます。コマンドラインの指定がプロファイルより優先されます。`init` が既定のブランチを見つけられなかったときは、プロファイルが `since: null` になります。このとき `run --profile pr` はすべてのファイルを変異させずに止まり、変更のマージ先のブランチを求めます。そのブランチをプロファイルに書いておけば、次からは聞かれません。`xcmutate plan --profile pr` は、実行で対象になるファイルとミュータントを、何もビルドせずに表示します（プロファイルが基準を求めるときは `--since <ブランチ>` を付けます）。上のパッケージを追加したブランチでは、レポートの最後は次のようになります。

```
xcmutate 0.22.0: 2 mutants (scope: diff)
  Killed 1, Survived 1
  …
Survived / not reached:
  (of 1 Survived, 1 never had a different value in the tests (they need an input), 0 had one that no test checked (they need an assertion))
  Sources/Shop/Price.swift:2:11 [Survived] boundary `>` -> `>=`  (isExpensive(_:))
    No test input changes this value. Try price = 100, where `>` and `>=` differ, and assert on the result.
    key: Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f
```

Survived のミュータントが抜けです。`>` を `>=` に変えても、テストは全部通りました。価格 100 のテストを足したら、`key` を `--only` に渡して、そのミュータントだけを実行し直します。結果ごと、書き換えの種類ごとに何をすればよいかは [docs/results.md](docs/results.md) にあります。`run` はリポジトリの複製に対して動くので、手元のファイルを書き換えません。

同じ種類の抜けは何もインストールせずに GitHub 上で見られます。[境界値の抜けの PR](https://github.com/RyoHirota68/xcmutate-action-test/pull/3) では、テストが送料無料の境目から離れた金額だけを確かめていて、境目そのものを確かめていません。action はその行に警告を出し、PR にコメントを書きます。[iOS アプリの PR](https://github.com/RyoHirota68/xcmutate-action-test/pull/9) では、アプリのユニットテストをシミュレータで実行しています。サンプルの PR の一覧が [docs/examples.md](docs/examples.md) にあります。

### 設定ファイルを使わずに実行する

オプションはすべてコマンドラインでも指定できます。Swift パッケージでは、パッケージのディレクトリで次を実行します（スキーム名は `xcodebuild -list` で分かります）。

```bash
xcmutate run --package . --scheme <scheme> --destination 'platform=macOS'
```

iOS シミュレータ上のアプリでは、シミュレータを指定します。止まっているシミュレータは、実行の始めに 1 回だけ起動し、終わりに止めて元に戻します。そうしないと `xcodebuild` がミュータント1個ごとに起動し直すので、数倍遅くなります。`--since origin/main` で、変更した行だけを対象にします。

```bash
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17 Pro' --only-testing AppTests
```

git が無視するファイルがビルドに要る場合、実行を速くしたい場合、CI でゲートを使う場合など、ほかの用途に使うオプションは [docs/recipes.md](docs/recipes.md) にあります。

[docs/getting-started.md](docs/getting-started.md) では、パッケージの例を1つずつ追い、続けてもう少し大きなパッケージとシミュレータ上のアプリを扱います。

## コーディングエージェントに抜けを埋めさせる

上の流れ（実行する → 抜けを読む → テストを書く → 確かめ直す）は、コーディングエージェントに任せられます。エージェント向けの手順はツール自身が出力します。どのエージェントにも、次のようなプロンプトを渡すだけで足ります。

```
Run "xcmutate agent-guide" and follow it to find and close the gaps in the tests
for the changes on this branch. Ask me before you change production code, accept
a mutant as equivalent, or start a run that takes more than 15 minutes.
```

毎回貼りたくない場合は、リポジトリで次を1回実行します。

```bash
xcmutate agent-guide --install
```

プロジェクトにあるものに合わせて、`.claude/` には Claude Code のスキルを、`.agents/` には Codex のスキルを書き出し、`AGENTS.md` には短い節を書き足します。どれも無ければ `AGENTS.md` を作ります。その後はエージェントに「ミューテーションテストでテストを確かめて」と頼むだけで足ります（[docs/agent-integration.md](docs/agent-integration.md)）。スキルと節は、頼まれた内容に合う手順をエージェントに選ばせます。「このPRのテスト十分？」のような問いにはファイルを変えずに報告する手順（`xcmutate agent-guide --task review`）を、テストを足す依頼には上の流れ（`--task repair`）を使います。xcmutate の設定の依頼には `--task setup` を使います。エージェントは `xcmutate plan` で実行の内容を先に確かめ、了承を得て `init` を1回実行し、プロファイル `pr` が PR の差分を対象にすることを確かめます。

手引きは製品コードを変えないこと、テストを消したりスキップしたり弱めたりしないこと、ミュータントを承認する前と 15 分を超える実行の前に尋ねることを、エージェントに指示しています。これはエージェントへの指示で、ツールが守らせるわけではありません。小さなパッケージでの試行では、このプロンプトだけを渡したエージェントが、最初の実行の抜け 6 個のうち 4 個をテストを足して埋め、残りの 2 個を報告し、コードを直す前に尋ねました（[試行の経過](docs/agent-integration.md#4-an-example-from-a-trial)）。

## ほかにできること

- レポート: テキスト・Markdown・HTML・JSON のレポート、Xcode と GitHub Actions でのソースの該当行への警告、テストが実行しているのにどの書き換えにも気づかない関数の一覧（[recipes](docs/recipes.md#reading-and-acting-on-the-results)、[docs/reports.md](docs/reports.md)）。
- CI のゲート: スコアがしきい値を下回ったとき、または新しい抜けがあるときだけ失敗する終了コード、GitHub Action、長い実行の複数のジョブへの分割（[recipes](docs/recipes.md#ci)、[docs/ci.md](docs/ci.md)）。
- エージェントとの流れ: コーディングエージェント向けの手順と、エージェントが読むためのレポート（[上の節](#コーディングエージェントに抜けを埋めさせる)、[recipes](docs/recipes.md#coding-agents)）。
- Swift パッケージと Linux: パッケージのテストを `xcodebuild` ではなく `swift test` で実行します。Linux でも使えます（[recipes](docs/recipes.md#swift-packages-and-linux)）。

![Xcode のエディタで、Price.swift の 2 行目に生き残ったミュータントが警告として表示されている](docs/images/xcode-warnings.png)

Run Script のビルドフェーズから `--reporter xcode` を呼ぶと、生き残ったミュータントが Xcode の該当行に警告として出ます（[docs/reports.md](docs/reports.md#report-formats)、[docs/ci.md](docs/ci.md#practical-notes)）。

## 判定をどう確かめているか

ミューテーションテストツールは、誰も気づかないまま間違えることがあります。実際にはテストされていないミュータントを Survived と報告したり、別の理由（前の実行が残したファイルなど）でテストが失敗したミュータントを Killed と報告したりします。どちらの場合も、スコアは同じように見えます。

そこで xcmutate は、根拠があるときだけ判定を出します。Survived には、テストの実行中にそのミュータントが有効になったという記録と、テストが全部実行されたことが必要です。Killed には、同じテストがその前にミュータント無しで通っていることが必要です。速い方式では答えが変わりうる場合は、報告の前に、遅い方式でそのミュータントを実行し直します。判定できなかったミュータントは、そのとおりに報告してスコアに数えません。その実行は終了コード 7 で終わります。

正確な条件と、それを変えるオプションは [docs/verification.md](docs/verification.md#what-each-verdict-needs) にあります。同じページに、判定を何と突き合わせて確かめているか（500 件を超える期待値を持つ検証用アプリなど）があります。

## どのくらい速いか

ミュータント1個あたりの時間は、それを検出しうるテストを1回実行する時間と、テストのプロセスの起動でほぼ決まります。版 0.13.0 では上のパッケージで 2.0 秒、シミュレータ上の小さな iOS アプリで 11.0 秒、約 1,200 件のテストを持つ大きなアプリで 22〜24 秒でした。共有プロセスは1つのテストプロセスの中で多くのミュータントを実行し、前の2つを 0.3 秒と 1.4 秒にしました。ただし、テストが同じプロセスの中で2回続けて通る必要があります。実行は、ベースラインの時間から見て時間の節約になるときに、既定で共有プロセスを使います（`--shared-process auto`）。`--shared-process off` を付けると、ミュータントごとに1つのプロセスで実行します。大きなアプリ全体を一度に対象にするのは現実的ではありません。PR では `--since`、ほかに夜間の実行や `--max-mutants` による抽出を使ってください。計測値と、実行を速くするすべてのオプションとその代償は [docs/speed.md](docs/speed.md) にあります。

## Muter との違い

Swift のミューテーションテストツールとしては [Muter](https://github.com/muter-mutation-testing/muter) が広く使われています。xcmutate は、Muter の設計・issue・テストデータから学びました。Muter の README と版 17 のリリースノートに書かれていることと比べると、xcmutate には次の違いがあります。

- 差分の行を書き換えの対象にします（`--since`）。Muter では、ファイル単位で選びます。
- どのテストも実行していないコード（NotReached）と、書き換えてもテストが気づかないコード（Survived）を分けて報告し、自分の判定を確かめます。
- 「新しい抜けを増やしていないか」を判定する CI 向けのゲート（`--baseline-report`）、承認した等価なミュータントのファイル、コーディングエージェント向けのレポートがあります。
- コンパイルできないミュータントを取り除いてビルドし直します。アプリをホストにしたテストでも、複数の iOS シミュレータでミュータントを同時に実行できます（`--workers`）。Muter 17 がミュータントを並列に実行するのは、Swift Package Manager のプロジェクトだけです。

実績の長いツールを使いたい場合、UI テスト・tvOS・watchOS が必要な場合、テストを `xcodebuild` と `swift test` 以外で起動している場合は、Muter のほうが向いています。GitHub の runner で 1 つの iOS アプリに両方を実行したところ、両者は同じ 49 個のミュータントを作り、判定もすべて一致しました。実行時間の中央値は Muter が 1,856 秒、xcmutate が 835 秒でした（[測定](docs/comparison.md#measured-against-muter)）。詳細と根拠は [docs/comparison.md](docs/comparison.md) にあります。

## 文書

| ページ | 内容 |
|---|---|
| [Getting started](docs/getting-started.md) | 最初の実行、レポートの読み方、抜けの埋め方 |
| [Results](docs/results.md) | 結果それぞれの意味と、それぞれにすること |
| [Recipes](docs/recipes.md) | やりたいことごとに使うオプション |
| [Usage reference](docs/usage.md) | すべてのサブコマンド（`run`・`plan`・`merge`・`init`・`accept`・`clean`・`list`・`show`・`apply`・`agent-guide`・`instrument`、試験的な `test-scope`・`compare`）とすべてのオプション、用語集、設定ファイルの項目 |
| [Limitations](docs/limitations.md) | 対応していないこと、まだ確認できていないこと、既知の問題 |
| [Reports](docs/reports.md) | 結果の種類、スコア、レポートの形式、警告、ゲートと終了コード |
| [Configuration](docs/configuration.md) | 設定ファイル（`xcmutate.yml`）、どのファイルを書き換えるか、無効化コメント |
| [Operators](docs/operators.md) | 34 個のミューテーション演算子（既定で有効なのは 19 個）と、既定を決める基準 |
| [Speed](docs/speed.md) | 計測値と、実行を速くする方法 |
| [Examples](docs/examples.md) | GitHub Action の結果の見え方を示す GitHub 上のプルリクエスト（注記、プルリクエストのコメント、ゲート、iOS アプリ、Linux、分割実行） |
| [CI](docs/ci.md) | GitHub Action、ワークフローの例、シェルスクリプト、時間の予算 |
| [How it works](docs/how-it-works.md) | 設計の目標、埋め込みの仕組み、自己検査 |
| [Verification](docs/verification.md) | 各判定に必要な条件と、判定を何と突き合わせて確かめているか |
| [Comparison](docs/comparison.md) | Muter・swift-mutation-testing との違いと、その根拠 |
| [Agents](docs/agent-integration.md) | プロンプト、手順（`agent-guide`）、`agent-guide --install` が書き出すファイル、コーディングエージェント向けのレポート |
| [Contributing](CONTRIBUTING.md)、[Changelog](CHANGELOG.md) | ビルドの方法と、変更ごとに実行する確認。版ごとの変更 |

## ライセンスと謝辞

[MIT](LICENSE)。依存しているソフトウェアのライセンスと出典は [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) にまとめています。

- [mizchi/mutator](https://github.com/mizchi/mutator): 差分を起点にする設計、ミュータントの安定キー、エージェント向けのレポート、スキルの原型。
- [Muter](https://github.com/muter-mutation-testing/muter): Swift での mutant schemata の方式と、このツールの確認に使っているテストデータ。
- [ericodx/swift-mutation-testing](https://github.com/ericodx/swift-mutation-testing): テストごとに到達を記録する考え方。
- [debugholic/litmus](https://github.com/debugholic/litmus): テストを繰り返すドライバを使い、1つのテストプロセスで多くのミュータントを実行する考え方。
- [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements)（Stryker）: レポートのスキーマと HTML の表示部品。
