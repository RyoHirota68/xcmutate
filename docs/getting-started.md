# Getting started

This guide takes you through the loop of the tool: run it, read the report, write a test for a gap, and check that the test closes it. Section 1 does one loop on a package with two functions. Section 2 does it again on a slightly larger package, whose report also shows code that no test runs, and explains each part of the report. Section 3 shows what to do with a mutant that no test can detect. Both are Swift packages on macOS, so nothing but Xcode is needed and each run takes seconds. The last section shows the same loop for an app on an iOS simulator.

Every option is described in the [reference](usage.md). Words such as *reached* and *selection* are explained in its [glossary](usage.md#glossary).

## Before you start

- `xcmutate` is on your `PATH` ([install.md](install.md)).
- The project is in a git repository. The tool copies the files that git knows into a work directory and mutates the copy. Your working tree is not modified by `run`. (Outside a git repository, `run` needs the Swift files named as arguments, and `--since` cannot be used.)
- Xcode is installed and selected (`xcode-select -p`).

## 1. A first loop

### The package

A package with two small functions and one test. Skip this step if you want to use a package of your own.

```bash
mkdir Shop && cd Shop
mkdir -p Sources/Shop Tests/ShopTests
```

`Package.swift`:

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Shop",
    products: [.library(name: "Shop", targets: ["Shop"])],
    targets: [
        .target(name: "Shop"),
        .testTarget(name: "ShopTests", dependencies: ["Shop"]),
    ]
)
```

`Sources/Shop/Price.swift`:

```swift
public func isExpensive(_ price: Int) -> Bool {
    price > 100
}

public func label(for price: Int) -> String {
    isExpensive(price) ? "premium" : "standard"
}
```

`Tests/ShopTests/PriceTests.swift`:

```swift
import Testing
import Shop

@Test func labels() {
    #expect(label(for: 250) == "premium")
    #expect(label(for: 20) == "standard")
}
```

Commit it:

```bash
printf '.build/\n' > .gitignore
git init && git add -A && git commit -m "Shop"
```

### The run

```bash
xcmutate run --package . --scheme Shop --destination 'platform=macOS'
```

- `--package .` names the package directory. For an Xcode project use `--project` or `--workspace` instead.
- `--scheme` is the scheme that `xcodebuild` builds and tests. `xcodebuild -list` in the package directory shows the schemes. It is usually the product's name when the package declares exactly one product, and `<package name>-Package` when it declares none or several.

There is no `--since` here, so every line of the package is mutated. On a real project you will almost always pass `--since <branch>` to mutate only the lines you changed.

While it runs, the tool prints its progress to standard error: the baseline, a line that starts with `timeouts:` (the limits after which a run is stopped, taken from the baseline), and one line per mutant. The report follows on standard output:

```
xcmutate 0.22.0: 2 mutants (scope: all)
  Killed 1, Survived 1
  mutation score: 50.0% (detected / (detected + survived + not reached))
  among reached:  50.0% (detected / (detected + survived))
  time: total 36s, build 18s (1 build), baseline 6.6s, 0.4s per mutant (2 run)
  --shared-process auto: shared processes: the launches they save are expected to outweigh their start (2 mutants × 6.3 s per launch = 13 s ≥ 1 unit × (2 × 0.3 s of tests without mutants + 6.3 s launch) = 7 s)
  time of the mutant phase and the final baseline 1s: the rest 1s (mutants in shared processes, starting processes)
  shared processes: 1; 1 mutant killed there, 1 passed there, 0 runs alone, 1 survivors confirmed in a new process started by the tool
  tests run: all tests
  files not mutated: package-manifest 1, test-code 1
    Package.swift (package-manifest)

Survived / not reached:
  (of 1 Survived, 1 never had a different value in the tests (they need an input), 0 had one that no test checked (they need an assertion))
  Sources/Shop/Price.swift:2:11 [Survived] boundary `>` -> `>=`  (isExpensive(_:))
    No test input changes this value. Try price = 100, where `>` and `>=` differ, and assert on the result.
    key: Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f
```

The tool made two mutants. The test caught one of them, which swaps "premium" and "standard" (Killed). It did not catch the other: with `price > 100` changed to `price >= 100`, both assertions still pass, because neither uses a price of exactly 100 (Survived). The two lines under the gap say what kind of test would detect it and give its key, which names the mutant.

### Closing the gap

Add a test for that boundary to `PriceTests.swift`:

```swift
@Test func exactlyOneHundredIsNotExpensive() {
    #expect(isExpensive(100) == false)
}
```

Then check just that mutant again. Pass the key from the report to `--only`:

```bash
xcmutate run --package . --scheme Shop --destination 'platform=macOS' \
  --only 'Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f'
```

```
xcmutate 0.22.0: 1 mutant (scope: only)
  Killed 1
```

The gap is closed. `run` works on a copy of the repository, so it does not modify your files, and the new test did not have to be committed first: the work copy includes uncommitted changes.

## 2. A larger package: reading the report

This package has more mutants, and some code that no test runs. Its report shows both kinds of gap.

### The package

Create it next to `Shop`, not inside it:

```bash
cd ..
mkdir PriceKit && cd PriceKit
mkdir -p Sources/PriceKit Tests/PriceKitTests
```

`Package.swift`:

```swift
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PriceKit",
    products: [.library(name: "PriceKit", targets: ["PriceKit"])],
    targets: [
        .target(name: "PriceKit"),
        .testTarget(name: "PriceKitTests", dependencies: ["PriceKit"]),
    ]
)
```

`Sources/PriceKit/Cart.swift`:

```swift
public struct Cart {
    public private(set) var prices: [Int] = []
    public private(set) var log: [String] = []

    public init() {}

    public mutating func add(_ price: Int) {
        guard price > 0 else { return }
        prices.append(price)
    }

    /// The sum of the prices, with 10% off from 1,000 upward.
    public func total() -> Int {
        let sum = prices.reduce(0, +)
        if sum >= 1000 {
            return sum - sum / 10
        }
        return sum
    }

    public mutating func checkout() -> Int {
        let amount = total()
        record("checkout \(amount)")
        prices.removeAll()
        return amount
    }

    mutating func record(_ line: String) {
        log.append(line)
    }
}
```

`Tests/PriceKitTests/CartTests.swift`:

```swift
import XCTest
@testable import PriceKit

final class CartTests: XCTestCase {
    func testTotalOfSmallCart() {
        var cart = Cart()
        cart.add(300)
        cart.add(200)
        XCTAssertEqual(cart.total(), 500)
    }

    func testDiscountOnLargeCart() {
        var cart = Cart()
        cart.add(2000)
        XCTAssertEqual(cart.total(), 1800)
    }
}
```

Commit it:

```bash
printf '.build/\n' > .gitignore
git init && git add -A && git commit -m "PriceKit"
```

### The run

```bash
xcmutate run --package . --scheme PriceKit --destination 'platform=macOS'
```

The report:

```
xcmutate 0.22.0: 11 mutants (scope: all)
  Killed 4, Survived 3, NotReached 4
  mutation score: 36.4% (detected / (detected + survived + not reached))
  among reached:  57.1% (detected / (detected + survived))
  time: total 22s, build 10s (1 build), baseline 2.3s, 0.2s per mutant (7 run)
  --shared-process auto: shared processes: the launches they save are expected to outweigh their start (7 mutants × 2.1 s per launch = 15 s ≥ 1 unit × (2 × 0.3 s of tests without mutants + 2.1 s launch) = 3 s)
  time of the mutant phase and the final baseline 1s: the rest 1s (mutants in shared processes, starting processes)
  shared processes: 1; 4 mutants killed there, 3 passed there, 0 runs alone, 3 survivors confirmed in a new process started by the tool
  tests run: all tests
  files not mutated: package-manifest 1, test-code 1
    Package.swift (package-manifest)

Reached, partly detected:
  Sources/PriceKit/Cart.swift:7 Cart.add(_:) (2 survived, 1 detected)
  Sources/PriceKit/Cart.swift:13 Cart.total() (1 survived, 3 detected)
  Only the mutants of this run count, and only the operators that were on: another mutant could still be detected.

Survived / not reached:
  (of 3 Survived, 3 never had a different value in the tests (they need an input), 0 had one that no test checked (they need an assertion))
  Sources/PriceKit/Cart.swift:8:15 [Survived] guard-removal `price > 0` -> `true`  (Cart.add(_:))
    No test input changes this value. Make the guard fail and check the early exit.
    key: Sources/PriceKit/Cart.swift::Cart.add(_:)::guard-removal::ff3c273c99a4d589
  Sources/PriceKit/Cart.swift:8:21 [Survived] boundary `>` -> `>=`  (Cart.add(_:))
    No test input changes this value. Try price = 0, where `>` and `>=` differ, and assert on the result.
    key: Sources/PriceKit/Cart.swift::Cart.add(_:)::boundary::75d7e31db850b6ad
  Sources/PriceKit/Cart.swift:15:16 [Survived] boundary `>=` -> `>`  (Cart.total())
    No test input changes this value. Try sum = 1000, where `>=` and `>` differ, and assert on the result.
    key: Sources/PriceKit/Cart.swift::Cart.total()::boundary::f309fc6b68d464a4
  Sources/PriceKit/Cart.swift:23:9 [NotReached] side-effect-removal remove `record("checkout \(amount)")`  (Cart.checkout())
    Add a test that reaches this code.
    key: Sources/PriceKit/Cart.swift::Cart.checkout()::side-effect-removal::78101b9fd80cd9b2
  …
```

### Reading the report

The tool made 11 mutants. The tests detected 4 of them (Killed). The other 7 went undetected.

The 7 undetected mutants are listed under "Survived / not reached". The first package had only Survived; here there are two kinds, and they call for different work:

| In the report | What happened | What to do |
|---|---|---|
| `[NotReached]` | No test ran this code. The mutant was not run, because no test could have failed | Write a test that calls the code. Here: nothing tests `checkout()` |
| `[Survived]` | Tests ran the mutated code and still passed | Make a test notice the change: a new input, or a stricter assertion |

Each gap has one line with the file, line and column, the operator (the kind of change), the change itself, and the enclosing function. For example:

```
Sources/PriceKit/Cart.swift:15:16 [Survived] boundary `>=` -> `>`  (Cart.total())
```

On line 15, `sum >= 1000` was turned into `sum > 1000`, and both tests still passed. They use sums of 500 and 2,000. Neither tells `>=` from `>`: only a sum of exactly 1,000 does.

As in section 1, the line under each gap says what kind of test would detect it, and the last line is its *stable key*. It names the mutant without line numbers, so it stays valid when you edit other parts of the file. You pass it to `--only` and to `accept`.

Above the list, the report sums up the gaps per function. Here the tests reach `add(_:)` and `total()`, and detect some of their mutants but not all ("partly detected"). A function whose mutants the tests reach and none of them detect would come first, under "Reached, none detected (pseudo-tested)": the tests run it and check nothing that the mutants change, which is usually a missing assertion. `checkout()` is not listed there: no test runs it at all ([reports.md](reports.md#declarations-with-survivors)).

The report has two scores. The *mutation score* counts unreached code as undetected. The score *among reached* leaves it out, so it says how well the assertions work on the code that the tests do run.

When the report has warnings, read them before the score. They say when a result is less complete than it looks ([reports.md](reports.md#warnings)).

### Closing a gap

Add a test for the boundary to `CartTests.swift`:

```swift
    func testDiscountStartsAtExactlyOneThousand() {
        var cart = Cart()
        cart.add(1000)
        XCTAssertEqual(cart.total(), 900)
    }
```

Then run only that mutant again. Copy its key from the report:

```bash
xcmutate run --package . --scheme PriceKit --destination 'platform=macOS' \
  --only 'Sources/PriceKit/Cart.swift::Cart.total()::boundary::f309fc6b68d464a4'
```

```
xcmutate 0.22.0: 1 mutant (scope: only)
  Killed 1
```

The gap is closed.

To see a mutant as code before you write the test, `xcmutate show '<key>'` prints it as a diff of the file. `xcmutate apply '<key>'` writes it into your file, so that you can run the new test against it in Xcode and see it fail; `git restore -- <file>` takes it out again ([usage.md](usage.md#show-and-apply)).

A few rules keep these tests useful:

- Assert behavior that a caller can observe, not internal state.
- Name the test after the behavior, not after the mutant.
- Do not change the code under test to make a mutant go away.

## 3. A mutant that no test can detect

Some mutants are *equivalent*: no input tells them apart from the original. A common example is `>` turned into `>=` where both branches give the same value when the two sides are equal.

Do not write a test that pins an implementation detail to kill such a mutant. Record it with a reason instead:

```bash
xcmutate accept '<key>' --reason "equivalent: both branches return the same value when a and b are equal"
```

This writes the key and the reason to `xcmutate.accepted.json` at the root of the repository. Commit the file and review it like code. In later runs the mutant is reported as Accepted and counts neither in the score nor as a gap ([usage.md](usage.md#accept)).

## 4. Your own app, on a simulator

The loop is the same. Three things are different.

First, mutate only your change. `--since origin/main` keeps the mutants on lines changed since the merge base with `origin/main`. Uncommitted changes count as changed.

To find the names for these options, list the schemes and targets of the workspace (or of the project with `-project App.xcodeproj`). The unit-test target is the one that `--only-testing` names, often `<App>Tests`:

```bash
xcodebuild -list -workspace App.xcworkspace
```

Second, name a simulator. The tool does not choose a simulator for you. Name it by its device name (add `,OS=<version>` when several runtimes have a device of that name):

```bash
xcrun simctl list devices available   # the simulators of this Mac

xcmutate run --since origin/main \
  --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  --only-testing AppTests
```

For an app that you will run often, `xcmutate init --destination 'platform=iOS Simulator,name=iPhone 17 Pro'` tries the faster modes and writes these options into `xcmutate.yml`; then `xcmutate run --profile pr` is the whole command ([usage.md](usage.md#init)).

If the simulator is shut down, `run` boots it once, while the build runs, and shuts it down again when the run ends. Without that, `xcodebuild` would boot it for every mutant and shut it down again, which makes a run several times slower (about 26 s instead of 5 s per mutant in one measurement). A simulator that you boot yourself (`xcrun simctl boot "iPhone 17 Pro"`) stays booted after the run.

Third, leave UI tests out. UI test targets are not supported. `--only-testing AppTests` (your unit-test target) keeps them out of the run.

When tests were selected with `--only-testing`, the list of gaps is headed "Survived / not reached (among the selected tests only)": a test that was not selected might still reach or detect the mutant.

Two more things can stop a first run on an app:

- Files that git ignores (generated sources, local `.xcconfig` files) are not in the work copy. Create them with `--prepare` ([usage.md](usage.md#when-the-build-cannot-find-a-file)).
- A permission dialog on a new simulator blocks the tests. Grant the permissions first ([usage.md](usage.md#run)).

`init` meets the same two. Give it the same `--prepare`: it runs the command in a copy of the project before each of its builds. The config file cannot hold a command, so give later runs the same `--prepare` too. Its trials run on a new simulator made like the booted one, with that simulator's permissions for the app. When `init` stops, the message starts with the phase in brackets (`[build]`, `[trial 1 (one process per mutant): baseline]`) and names the log to read ([usage.md](usage.md#when-init-stops)).

### When the first run is slow

The text report ends its summary with a `next step:` line when most of a run of two minutes or more went into one part. For example, on an app with 40 mutants in shared processes and no test selection:

```
  next step: Mutants run alone against all selected tests took 3m00s of the run's 4m00s (40 mutants). No test selection was requested. Try `--select-tests reach` on this same command, and keep it only when its report has the same mutant keys with the same verdicts as this one and took less time. (docs/speed.md#3-run-only-the-tests-that-matter)
```

Try such an option on the same change, and keep it only when the verdicts are the same and the run was shorter. It is not always shorter: on the fixture app with one process per mutant (`--shared-process off`), 31 mutants took 199 s without a selection and 232 s with `--select-tests reach`, because without shared processes a mutant that only one test reaches is not narrowed. Write a JSON report of each run, and compare their keys and verdicts (`jq` comes with macOS):

```bash
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17 Pro' --only-testing AppTests \
  --report json:before.json
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17 Pro' --only-testing AppTests \
  --select-tests reach --report json:after.json

for f in before after; do jq -r '.results[] | "\(.mutant.key) \(.status)"' $f.json | sort > $f.txt; done
diff before.txt after.txt && echo "same keys, same verdicts"
jq '.durations.totalSeconds' before.json after.json
```

When `diff` prints nothing, both runs judged the same mutants the same way, and the last command shows the two times. When a verdict differs, keep the first command and look at the mutant (`xcmutate show '<key>'`). The line never changes your config file or your command; [speed.md](speed.md#the-next-step-at-the-end-of-a-run) lists what it can say.

### The same run on GitHub Actions

The action boots the simulator that `destination` names and runs the same command on the lines that the pull request changes. Start without a gate: the job reports the undetected mutants as warnings on their lines and in the job summary, and passes.

```yaml
name: Mutation testing
on: pull_request

permissions:
  contents: read

jobs:
  mutation:
    runs-on: macos-latest
    timeout-minutes: 60
    steps:
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0             # the diff against the base branch needs its history
      - uses: RyoHirota68/xcmutate@v0.22.0
        with:
          workspace: App.xcworkspace
          scheme: App
          destination: platform=iOS Simulator,name=iPhone 16   # a simulator that the runner has
          args: |
            --only-testing
            AppTests
```

A runner's simulators differ from those of your Mac; `xcrun simctl list devices available`, as a step of the job, lists them. The [iOS app pull request](https://github.com/RyoHirota68/xcmutate-action-test/pull/9) runs this setup on GitHub: its workflow picks an iPhone of the newest iOS runtime of the runner and grants a permission with `simulator-permissions`. A run there took about 10 minutes. [ci.md](ci.md#github-actions-the-action) lists all inputs of the action.

### From a report to a gate

Once the team reads the warnings, the job can start to fail. Two steps:

1. Report only, as above. Optionally add `pull-request-comment: true` (and `pull-requests: write` in `permissions`) for one comment with the score and the undetected mutants.
2. Fail only for new gaps. A nightly run over whole files on the main branch keeps its JSON report, and the pull-request job passes it as `baseline-report`: the job then fails only for an undetected mutant that main did not already have. [`nightly.yml`](../examples/workflows/nightly.yml) and [`pull-request.yml`](../examples/workflows/pull-request.yml) are the two workflows, and [ci.md](ci.md#no-new-gaps-a-baseline-report) says what counts as new. These two workflows have not been run on GitHub as written.

`fail-on-survived: true` is the stricter gate: it fails for every undetected mutant on the changed lines, including gaps that were already there. The [gate example](https://github.com/RyoHirota68/xcmutate-action-test/pull/7) shows such a failure.

## Where to go next

- If the run is slow: with one process per mutant every mutant costs one launch of the tests (about 5 to 8 s on a simulator). Shared processes run many mutants in one test process; a run uses them by default when the baseline's times say that they save time, and says which it chose (the line `--shared-process auto:` of the report). `--shared-process` uses them always. The run of section 2 took 0.2 s per mutant with them and 3.7 s with `--shared-process off`, with the same result. [speed.md](speed.md) says which options help for short and for long test suites.
- For CI, [ci.md](ci.md) covers gates, exit codes, a GitHub Action and a plain shell script.
- To find the options for a task: [recipes.md](recipes.md).
- Everything else: [usage.md](usage.md) (all options), [reports.md](reports.md) (formats, warnings, exit codes), [configuration.md](configuration.md) (what is mutated), [operators.md](operators.md) (the changes the tool makes).
