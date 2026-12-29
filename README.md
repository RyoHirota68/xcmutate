# xcmutate

[![Latest release](https://img.shields.io/github/v/release/RyoHirota68/xcmutate)](https://github.com/RyoHirota68/xcmutate/releases)
[![CI](https://github.com/RyoHirota68/xcmutate/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/RyoHirota68/xcmutate/actions/workflows/ci.yml)
[![Verified with Xcode 26.6 and 27.2](https://img.shields.io/badge/verified%20with-Xcode%2026.6%20%7C%2027.2-blue)](docs/install.md#what-you-need)
[![Runs tests on macOS, on iOS simulators and with swift test on Linux](https://img.shields.io/badge/tests%20on-macOS%20%7C%20iOS%20Simulator%20%7C%20Linux-blue)](docs/install.md#what-you-need)
[![License: MIT](https://img.shields.io/badge/license-MIT-lightgrey)](LICENSE)

**Find the Swift code that your tests run but do not check.**

English | [日本語](README.ja.md)

xcmutate is a mutation testing tool for Swift and Xcode projects. It changes your code in small ways, runs your tests against each change, and lists the changes that no test noticed. Those are the places where a bug could get past your tests.

- A *mutant* is a copy of your code with one small change, for example `a > b` turned into `a >= b`.
- A mutant is *Killed* when a test fails on it. Your tests check that code.
- A mutant has *Survived* when every test still passes. Your tests run that code but do not check what it does.

[What the results mean and what to do about each](docs/results.md) explains every result of a run and how to close a gap.

It works with XCTest and Swift Testing, on macOS and iOS simulators, and runs a Swift package's tests with `swift test` on macOS and Linux. UI tests are not supported ([What you need](#what-you-need)).

> This is an early version (0.23.0; the first release was 0.13.0). Options and report formats may still change before 1.0.

## What code coverage does not show

Code coverage, as Xcode shows it, tells you which lines ran during the tests. It does not tell you whether any test would fail if one of those lines changed. Take a package with two functions and one test:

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

The test runs every line of `Price.swift`: `swift test --enable-code-coverage` reports 100% of its lines and functions covered. It still passes when `price > 100` is changed to `price >= 100`, because neither assertion uses a price of exactly 100. xcmutate finds changes like this one.

## Installation

```bash
brew install RyoHirota68/tap/xcmutate
```

[docs/install.md](docs/install.md) covers building from source, the release archive and Mint.

### What you need

- macOS with Xcode, the full application. The Command Line Tools alone are not enough. Runs were verified with Xcode 27.2 and Xcode 26.6; older versions have not been tried.
- Or, for a Swift package only: Linux with a Swift 6.3 or 6.4 toolchain. Build the tool from source there or, in the `swift:6.3` or `swift:6.4` Docker image on x86_64, use the release archive of that toolchain ([docs/install.md](docs/install.md#on-linux)). Run with `--runner swiftpm`.
- The project in a git repository.
- An Xcode project, workspace or Swift package whose tests `xcodebuild` can run, or a Swift package whose tests `swift test` can run (`--runner swiftpm`), with XCTest or Swift Testing.
- Tests on macOS or on an iOS simulator. UI tests are not supported. Physical devices, watchOS, tvOS and visionOS have not been tried.

[docs/install.md](docs/install.md#what-you-need) has the tested combinations, and [docs/limitations.md](docs/limitations.md) lists everything that is not supported or not verified.

## Quick start

### Set up a project with init

`xcmutate init` tries the project and writes the options for later runs into a config file. For an app, boot a simulator first and leave it running; for a Swift package, run `xcmutate init` alone in the package directory (on Linux it tests the package with SwiftPM). Add `--scheme <name>` when the project has more than one scheme.

```bash
xcrun simctl boot "iPhone 17 Pro"    # a simulator from xcrun simctl list devices available
xcmutate init --destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

`init` finds the workspace, project or package, its scheme and its unit-test targets. It runs a sample of mutants (10 by default) with one test process per mutant and in the faster modes, and writes `xcmutate.yml` with a `run` object and the profiles `pr` and `nightly`. A faster mode goes into a profile only when it gave the same result for every mutant of the sample as one process per mutant and took less time per mutant. Otherwise the file turns shared processes off (`sharedProcess: false`), and the profiles keep `selectTests: reach` only when a third trial of that selection alone passed the same test; else every mutant runs all tests. On a large app this takes several minutes or more. [docs/usage.md](docs/usage.md#init) says what it writes, what to change for CI, and what its messages mean when it stops.

A coding agent can do this setup with you: ask it once to set up xcmutate for the repository, then ask "Are this PR's tests sufficient?" for each pull request ([below](#let-a-coding-agent-close-the-gaps), [docs/agent-integration.md](docs/agent-integration.md#set-up-once-then-review-pull-requests)).

Then, on a branch:

```bash
xcmutate run --profile pr
```

The `pr` profile mutates the lines changed since the default branch (`origin/main`, for example, when `init` found one). For a pull request into another branch, add `--since <base>`, which wins over the profile. When `init` found no default branch, the profile has `since: null`, and `run --profile pr` stops and asks for the branch that the change merges into instead of mutating every file; write the branch into the profile to keep it. `xcmutate plan --profile pr` shows the files and the mutants that the run would select, without building anything (with `--since <branch>` when the profile asks for one). On a branch that added the package above, the report ends like this:

```
xcmutate 0.23.0: 2 mutants (scope: diff)
  Killed 1, Survived 1
  …
Survived / not reached:
  (of 1 Survived, 1 never had a different value in the tests (they need an input), 0 had one that no test checked (they need an assertion))
  Sources/Shop/Price.swift:2:11 [Survived] boundary `>` -> `>=`  (isExpensive(_:))
    No test input changes this value. Try price = 100, where `>` and `>=` differ, and assert on the result.
    key: Sources/Shop/Price.swift::isExpensive(_:)::boundary::3cdaf5b521d8a78f
```

The Survived mutant is a gap: with `>` changed to `>=`, every test still passed. Add a test for a price of 100, then pass the `key` to `--only` to run that mutant again. [docs/results.md](docs/results.md) says what to do for each result and each kind of change. `run` works on a copy of the repository and does not modify your files.

The same kind of gap can be seen on GitHub without installing anything. In the [boundary-gap pull request](https://github.com/RyoHirota68/xcmutate-action-test/pull/3), the test checks orders well above and below the free-shipping threshold but not the threshold itself; the action leaves a warning on that line and a comment on the pull request. The [iOS app pull request](https://github.com/RyoHirota68/xcmutate-action-test/pull/9) runs an app's unit tests on a simulator. [docs/examples.md](docs/examples.md) lists the example pull requests.

### Run without a config file

All options can also be given on the command line. For a Swift package, in the package directory (`xcodebuild -list` shows the scheme name):

```bash
xcmutate run --package . --scheme <scheme> --destination 'platform=macOS'
```

For an app on an iOS simulator, name the simulator. When it is shut down, the run boots it once and shuts it down again at the end; otherwise `xcodebuild` would boot it for every mutant, which is several times slower. `--since origin/main` mutates only the lines you changed:

```bash
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'platform=iOS Simulator,name=iPhone 17 Pro' --only-testing AppTests
```

[docs/recipes.md](docs/recipes.md) names the options for other tasks, such as a build that needs files git ignores, a faster run or a gate in CI.

[docs/getting-started.md](docs/getting-started.md) goes through the package example step by step, then a larger package and an app on a simulator.

## Let a coding agent close the gaps

The loop above (run, read the gaps, write a test, check again) is one that a coding agent can do. The tool prints the procedure for the agent itself, so a prompt like this is enough for any agent:

```
Run "xcmutate agent-guide" and follow it to find and close the gaps in the tests
for the changes on this branch. Ask me before you change production code, accept
a mutant as equivalent, or start a run that takes more than 15 minutes.
```

If you do not want to paste it every time, run this once in the repository:

```bash
xcmutate agent-guide --install
```

It writes a Claude Code skill into `.claude/`, a Codex skill into `.agents/` and a short section into `AGENTS.md`, for whichever of them the project has; with none of them, it creates `AGENTS.md`. After that, asking the agent to check the tests with mutation testing is enough ([docs/agent-integration.md](docs/agent-integration.md)). The skill and the section tell the agent which procedure fits the request: a question such as "are this PR's tests sufficient?" gets a report that edits no file (`xcmutate agent-guide --task review`), and a request to add tests gets the loop above (`--task repair`). A request to set up xcmutate gets `--task setup`: the agent previews the run with `xcmutate plan`, runs `init` once with your agreement, and checks that the profile `pr` selects the diff of your pull requests.

The guide tells the agent not to change production code, not to delete, skip or weaken tests, and to ask before it accepts a mutant or starts a run over 15 minutes. These are instructions to the agent; the tool does not enforce them. In a trial on a small package, an agent given only the prompt closed 4 of the 6 gaps of the first run with new tests, reported the other two and asked before it changed code ([the trial](docs/agent-integration.md#4-an-example-from-a-trial)).

## What else it does

- Reports: text, Markdown, HTML and JSON, warnings on source lines in Xcode and GitHub Actions, and the functions that the tests run without detecting any change in them ([recipes](docs/recipes.md#reading-and-acting-on-the-results), [docs/reports.md](docs/reports.md)).
- CI gates: exit codes for a score below a threshold or for new gaps only, a GitHub Action, and long runs split across jobs ([recipes](docs/recipes.md#ci), [docs/ci.md](docs/ci.md)).
- The agent loop: a guide for coding agents and a report they can parse ([above](#let-a-coding-agent-close-the-gaps), [recipes](docs/recipes.md#coding-agents)).
- Swift packages and Linux: the tests of a package run with `swift test` instead of `xcodebuild`, also on Linux ([recipes](docs/recipes.md#swift-packages-and-linux)).

![A survived mutant shown as a warning on line 2 of Price.swift in the Xcode editor](docs/images/xcode-warnings.png)

`--reporter xcode`, called from a Run Script build phase, shows survived mutants as warnings on their lines in Xcode ([docs/reports.md](docs/reports.md#report-formats), [docs/ci.md](docs/ci.md#practical-notes)).

## How it checks its own verdicts

A mutation testing tool can be wrong without anyone noticing. It can report a mutant as Survived that was never really tested, or as Killed when the test failed for another reason, such as a file left by the previous run. The score looks the same.

xcmutate therefore gives a verdict only with evidence. For a Survived it needs a record that the mutant was switched on while the tests ran, and a full test count. For a Killed it needs the same tests to have passed without mutants beforehand. Where a faster mode could give a different answer, it runs the mutant again in the slower way before it reports it. A mutant that it could not judge is reported as such and is not counted, and the run then ends with exit code 7.

[docs/verification.md](docs/verification.md#what-each-verdict-needs) lists the exact conditions and the options that change them. The same page says what the verdicts are checked against (a fixture app with more than 500 expected results, among other things).

## How fast it is

The time per mutant is mostly one run of the tests that can detect it, plus the launch of the test process. With version 0.13.0 that was 2.0 s for the package above, 11.0 s for a small iOS app on a simulator, and 22 to 24 s for a large app with about 1,200 tests. Shared processes run many mutants in one test process and brought the first two down to 0.3 s and 1.4 s; they need tests that pass twice in a row in one process. A run uses them by default when the baseline's times say that they save time (`--shared-process auto`); `--shared-process off` gives one process per mutant. Mutating a whole large app in one go is not practical: use `--since` on pull requests, a nightly run, or a sample with `--max-mutants`. [docs/speed.md](docs/speed.md) has the measurements and every option that makes a run faster, with what each costs.

## How it differs from Muter

[Muter](https://github.com/muter-mutation-testing/muter) is the established mutation testing tool for Swift, and xcmutate learned from its design, its issue tracker and its test data. Compared with what Muter's README and the notes of its release 17 describe, xcmutate:

- mutates the lines of a diff (`--since`). Muter selects whole files.
- reports code that no test runs (NotReached) separately from code whose change the tests miss (Survived), and checks its own verdicts.
- has a CI gate for "no new gaps" (`--baseline-report`), a file of accepted equivalent mutants and a report for coding agents.
- removes mutants that do not compile and builds again, and runs mutants of app-hosted tests on several iOS simulators at the same time (`--workers`). Muter 17 runs mutants in parallel for Swift Package Manager projects only.

Muter is the better choice if you want a tool with a longer history, need UI tests, tvOS or watchOS, or start your tests with something other than `xcodebuild` or `swift test`. On one iOS app on GitHub-hosted runners, the two tools made the same 49 mutants with the same verdicts; the median run took 1,856 s with Muter and 835 s with xcmutate ([measurements](docs/comparison.md#measured-against-muter)). [docs/comparison.md](docs/comparison.md) has the details and their sources.

## Documentation

| Page | Content |
|---|---|
| [Getting started](docs/getting-started.md) | A first run, reading the report, closing a gap |
| [Results](docs/results.md) | What each result means and what to do about it |
| [Recipes](docs/recipes.md) | Which options to use for which task |
| [Usage reference](docs/usage.md) | Every subcommand (`run`, `plan`, `merge`, `init`, `accept`, `clean`, `list`, `show`, `apply`, `agent-guide`, `instrument`, and the experimental `test-scope` and `compare`) and all options, with a glossary; the keys of the config file |
| [Limitations](docs/limitations.md) | What is not supported, what has not been verified yet, and known issues |
| [Reports](docs/reports.md) | Result kinds, scores, report formats, warnings, gates and exit codes |
| [Configuration](docs/configuration.md) | The config file (`xcmutate.yml`), which files are mutated, disable comments |
| [Operators](docs/operators.md) | The 34 mutation operators (19 on by default) and the rule behind the defaults |
| [Speed](docs/speed.md) | Measurements, and what makes a run faster |
| [Examples](docs/examples.md) | Pull requests on GitHub that show what the action gives: warnings, the pull-request comment, gates, an iOS app, Linux, shards |
| [CI](docs/ci.md) | The GitHub Action, example workflows, a shell script, time budgets |
| [How it works](docs/how-it-works.md) | Design goals, the instrumentation, the self-checks |
| [Verification](docs/verification.md) | What each verdict needs, and what the verdicts are checked against |
| [Comparison](docs/comparison.md) | How the tool differs from Muter and swift-mutation-testing, with sources |
| [Agents](docs/agent-integration.md) | The prompt, the guide (`agent-guide`), the files that `agent-guide --install` writes, and the report for coding agents |
| [Contributing](CONTRIBUTING.md), [Changelog](CHANGELOG.md) | Building, the checks to run for a change; changes per version |

## License and acknowledgements

[MIT](LICENSE). Third-party licenses and sources are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

- [mizchi/mutator](https://github.com/mizchi/mutator): the diff-driven design, stable mutant keys, the agent report and the original of the agent skill.
- [Muter](https://github.com/muter-mutation-testing/muter): the mutant schemata approach for Swift, and the test data this tool is checked against.
- [ericodx/swift-mutation-testing](https://github.com/ericodx/swift-mutation-testing): the idea behind recording reach per test.
- [debugholic/litmus](https://github.com/debugholic/litmus): the idea of running many mutants in one test process with a driver that repeats the tests.
- [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements) (Stryker): the report schema and the HTML viewer.
