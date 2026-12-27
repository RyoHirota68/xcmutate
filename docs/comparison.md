# How xcmutate differs from Muter and swift-mutation-testing

[Muter](https://github.com/muter-mutation-testing/muter) is the established mutation testing tool for Swift, and xcmutate learned from its design, its issue tracker and its test data. Both embed all mutants in one build as switches, and both work on a copy of the project. The comparison rests on Muter's README, its operator page and the notes of its release 17 (2026-11-25), and on runs of both tools on one iOS app ([Measured against Muter](#measured-against-muter)). [swift-mutation-testing](#swift-mutation-testing) is compared from its documentation and from runs of xcmutate alone.

What xcmutate does:

- It mutates the lines of a diff (`--since <ref>`). Muter selects whole files (`--files-to-mutate`, which takes glob expressions) and can leave out files whose coverage is below `coverageThreshold`.
- It reports code that no test runs (NotReached) separately from code whose change the tests miss (Survived). The baseline records which mutants the tests evaluate. Muter uses the code coverage of a test run to leave out code that no test runs (`--skip-coverage` skips that step).
- It checks its own verdicts, as described in [verification.md](verification.md#what-each-verdict-needs), and warns when a run left state behind.
- It has a CI gate for "no new gaps" (`--baseline-report`), a file of accepted equivalent mutants, a report for coding agents and the mutation-testing-elements schema. Muter's README lists plain, JSON, HTML and Xcode reports.
- It has 34 operators, 19 of them on by default. Muter's operator page at release 17 describes four. Muter's `master` branch has added operators since that release; its operator page there listed six on 2026-12-01.
- It removes mutants that do not compile and builds again ([usage.md](usage.md#mutants-that-do-not-compile)). Muter's README recommends a split run for this case: `muter mutate-without-running` applies the mutants and saves the plan as `muter-mappings.json`, you fix what does not compile, and `muter run-without-mutating` runs the plan.
- It runs mutants on several iOS simulators at the same time (`--workers`, for app-hosted tests too) or several mutants in one test process (`--shared-process`). Muter 17 runs mutants in parallel with `mutationTestWorkers`, for Swift Package Manager projects (`executable: swift`) only.
- Its verdicts are compared with Muter's test data: for 54 of the 57 mutants of Muter's regression snapshots that both tools make, the result is the same ([verification.md](verification.md#muters-verification-data)).

Both tools, as of Muter 17: take Xcode test plans, detect Swift Testing failures, read a configuration file from a path given on the command line (`--configuration` in Muter, `--config` here), and stop a mutant's test run after a time limit taken from the baseline (Muter: 3 times the baseline, at least 10 seconds, or `mutationTestTimeout`; xcmutate: [Timeouts](usage.md#timeouts)).

When Muter is the better choice:

- You want a tool with a history. Muter has been developed since 2018, and the first release of xcmutate, 0.13.0, was published in November 2026.
- You need UI test suites, tvOS or watchOS. Muter's README says it supports them; xcmutate does not support UI tests and was not tried on those platforms.
- Your tests are started by something other than `xcodebuild` or `swift test`. Muter's configuration takes any executable (`swift`, `fastlane`, `make`); xcmutate drives `xcodebuild`, or `swift test` for a Swift package (`--runner swiftpm`, also on Linux).

## Measured against Muter

Both tools were run on the same iOS app on GitHub-hosted runners on 2026-12-11. The setup is fixed in [`scripts/benchmark-muter.sh`](../scripts/benchmark-muter.sh), and the raw reports are linked [below](#raw-reports-and-how-to-run-it-again). One small app on one kind of runner says little about large projects; read the numbers as one data point.

### What ran where

| | |
|---|---|
| Muter | 17, commit `9e46bd6`, built from source with `swift build -c release --product muter` (a plain `swift build -c release` stops in a test target on Xcode 27.2) |
| xcmutate | 0.18.0, the release archive. One test process per mutant was its default; since 0.21.0 a run uses shared processes by itself when they save time (`--shared-process auto`), so the rows without `--shared-process` correspond to `--shared-process off` today |
| Workload | The `Bench` app of [xcmutate-action-test](https://github.com/RyoHirota68/xcmutate-action-test/tree/abcad5c796f3b351a7204d8e36c40f6fac963316/Bench), with app-hosted XCTest (29 tests at `abcad5c`, 30 at `264968f`), and the iOS app of [sample pull request 7](examples.md) at `6e04adb` (3 tests) |
| Runner | GitHub-hosted `macos-26`, Apple M1 (Virtual), 3 cores, 7 GB; macOS 26.7.3 (image 20261207) for the first two parts below, 26.7.2 (image 20261130) for the pull request |
| Xcode and simulator | Xcode 26.6 (17F113); an iPhone 17 simulator with iOS 26.5, created and booted by the workflow before the first run |

Each part ran in its own job, on its own runner. Every configuration ran three times, and the order alternated between rounds (A B C, C B A, A B C). Before each run the script made a new clone with nothing built and removed the apps from the simulator; the simulator stayed booted. Both tools build in a copy of the project, and Muter cleans before it builds, so every run started with a cold build cache. Runs with a warm cache were not measured.

The times are wall times from the start of the tool to its exit. They do not include building Muter (690 to 943 s on the runners), downloading xcmutate (1 s) or creating and booting the simulator (98 to 164 s). Phases come from xcmutate's progress file, and for Muter from a wrapper around `xcodebuild` ([`scripts/muter/xcodebuild`](../scripts/muter/xcodebuild)) that Muter's configuration names as its executable. The wrapper also keeps Muter's derived data in the run's folder.

The third round was faster than the first two for every configuration in two of the three jobs. The runners are virtual machines that share hardware, so a single run can be off by half; the tables give every run.

### Matched workload: the same 49 mutants

This part compares the tools on one set of mutants. Muter ran with `--operators RelationalOperatorReplacement ChangeLogicalConnector`, and xcmutate with a [configuration](https://github.com/RyoHirota68/xcmutate-action-test/blob/abcad5c796f3b351a7204d8e36c40f6fac963316/Bench/matched.xcmutate.yml) that turns off every operator except `equality-flip` and `logical-connector`. The app uses only `==`, `!=`, `&&` and `||` in its conditions, and no chain of three operands joined by the same `&&` or `||` ([below](#where-the-tools-write-a-mutant-differently)). Both tools ran all tests of `BenchTests`, and xcmutate kept its default checks of each verdict.

| Configuration | Runs, in order (s) | Median (s) | Phases, median (s) | Verdicts |
|---|---|---:|---|---|
| Muter | 1899, 1856, 1735 | 1856 | coverage run 35, build 31, baseline 27, mutants 1749, other 10 | 46 Killed, 3 Survived |
| xcmutate | 835, 970, 458 | 835 | build 19, baseline 10, mutants 789, other 3 | 46 Killed, 3 Survived |
| xcmutate `--shared-process` | 83, 81, 35 | 81 | build 24, baseline 30, mutants 19, other 3 | 46 Killed, 3 Survived |

Mutants were matched by file, line, column, original text and replacement. Both tools made all 49, and every verdict was the same in all nine runs.

Most of the difference is in the runs where a test fails. A run of a killed mutant took Muter 34 to 37 s (median per run) and a run of a surviving one 9 to 13 s, while the tests themselves finish in under a second. After a failing test run, `xcodebuild` collects diagnostics unless it is told not to; xcmutate passes `-collect-test-diagnostics never`, and Muter does not. On a local Mac, one failing `test-without-building` of the sample app took 15.0 and 11.7 s without that option and 2.1 s with it. Whether adding it to Muter's `arguments` would work was not tried.

xcmutate's runs of a mutant took 4 to 8 s, killed or not. By default it also runs the tests once with all mutants off after each failing run ([verification.md](verification.md#what-each-verdict-needs)): 46 or 47 such runs, 202 to 477 s of its mutant phase. Muter makes no such runs. With `--shared-process`, the 49 mutants ran in one test process, and the three survivors were confirmed in a new one.

Muter stops a mutant's run at three times the baseline, and at least 10 seconds. In one of its three runs here, 6 runs reached that limit; they were still reported as Killed, from the log. On a local Mac with Xcode 27.2, where a failing run took about 12 seconds, Muter stopped 46 of 49 runs at its limit of about 11 seconds, with the same verdicts. That Mac was running other builds, so its times are not given here.

### Pull request: the same base and head

This part compares what each tool does with one pull request: commit `264968f` on `abcad5c`, which changes two files ([diff](https://github.com/RyoHirota68/xcmutate-action-test/blob/a7eea5ed70ff20eb36d36cce06f94c018bf69f0e/2026-12-11/pr/pr.diff)). Muter ran on the changed files (one `--files-to-mutate` per file) with its default operators. xcmutate ran with `--since abcad5c` and its defaults, and once more with the settings that [usage.md](usage.md#--select-tests-reach) suggests for pull requests, `--select-tests reach --shared-process`. That last line is a different setting, not the same work done faster.

| Configuration | Runs, in order (s) | Median (s) | Phases, median (s) | Mutants | Verdicts |
|---|---|---:|---|---:|---|
| Muter, changed files | 1076, 1077, 824 | 1076 | coverage run 60, build 22, baseline 22, mutants 932, other 13 | 25 | 24 Killed, 1 Survived |
| xcmutate `--since` | 255, 238, 145 | 238 | build 21, baseline 16, mutants 181, final baseline 9, other 5 | 12 | 8 Killed, 4 Survived |
| xcmutate `--since --select-tests reach --shared-process` | 98, 81, 42 | 81 | build 28, baseline 33, mutants 14, other 5 | 12 | 8 Killed, 4 Survived |

| | Muter | xcmutate |
|---|---:|---:|
| Mutants on changed lines | 6 | 12 |
| Undetected on changed lines | 0 | 4 |
| Mutants elsewhere in the changed files | 19 | 0 |
| Undetected elsewhere | 1 | 0 |

Four mutants were made by both tools, with the same verdicts. Muter's six mutants on changed lines were all killed. xcmutate's four survivors on changed lines come from operators that Muter 17 does not have: `>=` to `>` and `<=` to `<` at the two new limits, and removing one operand of a condition (`|| order.isBusinessCustomer`, `&& quantity <= 20`). Muter's survivor, `&&` to `||` in `needsCustomsForm`, is in a line that the pull request did not touch. No mutant was skipped or left unjudged, and the verdicts were the same in every run.

### Sample pull request 7

`App/Cart.swift` of the iOS app of [sample pull request 7](examples.md), with each tool's default operators: Muter with `--files-to-mutate App/Cart.swift`, xcmutate with the file as argument, alone and with `--shared-process`.

| Configuration | Runs, in order (s) | Median (s) | Phases, median (s) | Mutants | Verdicts |
|---|---|---:|---|---:|---|
| Muter | 228, 203, 254 | 228 | coverage run 47, build 16, baseline 26, mutants 116, other 11 | 4 | 3 Killed, 1 Survived |
| xcmutate | 143, 155, 202 | 155 | build 18, baseline 22, mutants 112, final baseline 10, other 3 | 7 | 4 Killed, 3 Survived |
| xcmutate `--shared-process` | 93, 76, 95 | 93 | build 14, baseline 34, mutants 29, final baseline 9, other 3 | 7 | 4 Killed, 3 Survived |

No mutant has the same position and text in both reports. Both tools swap the branches of the two ternaries, with the same verdicts (one Killed, one Survived), but record them at different columns. On the two `>=` comparisons, Muter writes `<=` and the tests catch it; xcmutate writes `>` and the tests miss it both times. xcmutate also replaces a condition with `false` and two return values with `0`, all killed.

### Where the tools write a mutant differently

- For `>=`, Muter writes `<=` and xcmutate's `boundary` writes `>`. Muter's change usually breaks a test; xcmutate's finds a missing test at the boundary.
- In `a && b && c`, swapping the first operator token gives Muter `a || b && c`, which Swift reads as `a || (b && c)`. xcmutate writes `(a || b) && c`. The two tools then test different code at the same position, which is why the matched workload has no such chains.
- Muter runs every test target in the `.xctestrun` file for each mutant, with no `-only-testing`. The schemes here have one test target, so both tools ran the same tests.

### Raw reports and how to run it again

The reports, logs and summaries of all runs above are in [xcmutate-action-test](https://github.com/RyoHirota68/xcmutate-action-test/tree/a7eea5ed70ff20eb36d36cce06f94c018bf69f0e/2026-12-11), from workflow run [48866970158](https://github.com/RyoHirota68/xcmutate-action-test/actions/runs/48866970158). Each run has its exact command (`command.txt`), the tool's log and JSON report, and its times; `environment.txt` records versions, machine and simulator.

To run it on a Mac, boot a simulator and run:

```bash
scripts/benchmark-muter.sh <SIMULATOR-UDID> <output-dir> --rounds 3 --parts smoke,matched,pr
```

The script builds Muter and downloads xcmutate into `<output-dir>/tools`, clones the workload, and writes `summary.md` and `summary.json`. It needs Xcode, Python 3 and network access to GitHub. The [workflow](https://github.com/RyoHirota68/xcmutate-action-test/blob/b8aceedec7fad1c55f34d4543510b00fe4800212/.github/workflows/benchmark.yml) that produced the numbers above runs the same script.

## Reusing earlier runs

Other mutation testing tools reuse the results of earlier runs. As their documentation describes it: [PIT's incremental analysis](https://pitest.org/quickstart/incremental_analysis/) (experimental) keeps a history file and takes over a Killed when neither the class nor the killing test changed, and a Survived when no new test covers it and the covering tests did not change; it says that all but one of its optimisations "introduce a degree of potential error". [StrykerJS's incremental mode](https://stryker-mutator.io/docs/stryker-js/incremental/) matches mutants and tests to the previous report with a diff and reuses their results; it runs its dry run (test discovery and per-mutant coverage) every time, and lists changes it cannot detect, such as updated dependencies, environment variables and snapshot files. [Stryker.NET](https://stryker-mutator.io/docs/stryker-net/configuration/) (`since` and baseline, experimental) resets the mutants affected by changed sources or tests and says that false positives and negatives are possible. (Read on 2026-11-27.)

xcmutate's `--reuse` takes over only a Killed, and only while no product file changed at all. `--select-tests impact` reuses no verdict: it takes from an earlier run only which suites ran which file, to choose the tests, and runs everything it reports. That is slower than reusing results, and its results hold among the chosen suites.

## swift-mutation-testing

[swift-mutation-testing](https://github.com/ericodx/swift-mutation-testing) is another mutation testing tool for Swift packages and Xcode projects. This project does not run it. What follows rests on its documentation at release `v1.7.1` (2026-11-06, commit `603509a`), read on 2026-12-27, and on runs of xcmutate alone ([below](#xcmutate-on-the-benchmark-fixture)). Its `main` branch was 38 commits ahead of the release on that day; the table of measurements quoted here is the same there.

What its documentation describes, beside xcmutate:

- Both build once with every mutant behind a runtime switch. swift-mutation-testing builds each mutant that it cannot put behind a switch ("incompatible") on its own; xcmutate removes mutants that do not compile and builds again ([usage.md](usage.md#mutants-that-do-not-compile)).
- Which tests a mutant runs. Its unmutated run records a coverage map, and a mutant runs only the tests that reached its function; a mutant that no test reaches is reported as "no coverage" without a run. xcmutate's baseline records which switches the tests evaluate (NotReached), and `--select-tests reach` narrows a mutant's tests to the suites that reach it.
- Reusing earlier runs. It keeps a result cache keyed by the SHA-256 of the source and test files, with the coverage map, and keeps built sandboxes between runs so that the next build is incremental; `--no-cache` turns the cache off. xcmutate's `--reuse` takes over only a Killed, and only while no product file changed ([Reusing earlier runs](#reusing-earlier-runs)); its work directory keeps DerivedData.
- Operators. It has seven, in tiers; its default tier runs three (`LogicalOperatorReplacement`, `NegateConditional`, `SwapTernary`). `RelationalOperatorReplacement`, which negates `==` and `!=`, is in the `experimental` tier. xcmutate's `equality-flip` makes the same edit and is on by default.
- Pull requests. Its usage guide describes no option that limits a run to the lines of a diff; its GitHub Actions example runs over the sources with the result cache restored, with gates against a committed baseline (`--max-new-survivors`, `--max-score-drop`). xcmutate mutates the lines of a diff (`--since`).

### What swift-mutation-testing has published

The only measured times in its documentation are those of its operator campaign ([`Docs/OPERATORS.md`](https://github.com/ericodx/swift-mutation-testing/blob/603509a9345c419e85d5ec48f3f558fd8aee1741/Docs/OPERATORS.md#projects)): five Swift packages, run on 2026-10-04 and 05 with a development build, Swift 6.4 and macOS 26.6.2 on an Apple M4 Max, with `--no-cache --operator-tier experimental` (all seven operators) and fifteen parallel runs.

| Project | Mutants | Killed / survived / timeouts / no coverage / unviable | Wall time |
|---|---|---|---|
| swift-algorithms | 1112 | 857 / 121 / 30 / 7 / 97 | 16 min |
| swift-argument-parser | 822 | 474 / 221 / 3 / 33 / 91 | 18 min |
| swift-log | 209 | 156 / 36 / 2 / 9 / 6 | 1 min |
| swift-cpd | 987 | 880 / 76 / 21 / 0 / 10 | 15 min |
| swift-mutation-testing | 1275 | 1001 / 239 / 12 / 0 / 23 | 146 min |

The page says: "There is no Xcode app in this campaign." The README and the usage guide show an example output of an app (147 mutants, "Total duration: 5m 12s") and an example table of phases; they do not say what they were measured on, so they are not used here.

### xcmutate on the benchmark fixture

`Fixtures/Benchmark` is a small iOS app with one app-hosted test target that holds an XCTest case and Swift Testing suites. Its `Bench/Checkout.swift` has five functions with one `==` or `!=` each, and one of them has a test that calls it without an assertion that tells `==` from `!=`. [`scripts/benchmark-xcmutate.sh`](../scripts/benchmark-xcmutate.sh) runs xcmutate on it in two parts:

- **matched**: the base commit with `equality-flip` only. These are the five edits that `RelationalOperatorReplacement` documents for `==` and `!=`.
- **pr**: a change on top of the base (`Fixtures/Benchmark/pr.patch`: a new function and its test, without a test at the limit), with `--since` the base and the default operators.

Each configuration of each round starts in a new copy of the fixture with a new work directory and runs three times: cold (nothing built, nothing kept), an unchanged repeat, and a repeat after the missing assertion is added. All three pass `--reuse`, and the work directory keeps DerivedData, so the repeats build incrementally and take over the Killed results. [`scripts/benchmark/report.py`](../scripts/benchmark/report.py) checks every run against `Fixtures/Benchmark/expected.json`: a run that fails, an edit that is missing, extra or made twice, or a verdict other than the expected one fails the benchmark, and a group with a failed run gets no median.

Measured on 2026-12-27 with xcmutate 0.22.0 (built from commit `91119d5`), Xcode 27.2 and an iPhone 18 Pro simulator with iOS 27.2, on a Mac with an Apple M4 Pro and 48 GB that other work was using at the same time (load averages of 126 to 360 during the runs). Three rounds, every second one in the opposite order of configurations. Times are wall times of the tool from start to exit, in seconds; building xcmutate, creating the simulator and generating the project are not included.

| Part | Configuration | Run | Times by round | Median | Verdicts | Results taken over by `--reuse` |
|---|---|---|---|---|---|---|
| matched | one process per mutant (`--shared-process off`) | cold | 100, 33, 32 | 33 | 4 Killed, 1 Survived | 0 |
| | | repeat | 17, 11, 12 | 12 | 4 Killed, 1 Survived | 4 |
| | | after the assertion | 14, 13, 11 | 13 | 5 Killed | 4 |
| matched | `--shared-process` | cold | 15, 19, 14 | 15 | 4 Killed, 1 Survived | 0 |
| | | repeat | 12, 12, 12 | 12 | 4 Killed, 1 Survived | 4 |
| | | after the assertion | 8, 8, 12 | 8 | 5 Killed | 4 |
| pr | `--since` | cold | 17, 17, 19 | 17 | 3 Killed, 1 Survived | 0 |
| | | repeat | 14, 14, 16 | 14 | 3 Killed, 1 Survived | 3 |
| | | after the assertion | 10, 9, 10 | 10 | 4 Killed | 0 |
| pr | `--since --select-tests reach --shared-process` | cold | 18, 17, 17 | 17 | 3 Killed, 1 Survived | 0 |
| | | repeat | 24, 15, 15 | 15 | 3 Killed, 1 Survived | 3 |
| | | after the assertion | 26, 10, 9 | 10 | 4 Killed | 0 |

- Every run made the edits of `expected.json`, none missing, extra or twice, with the expected verdicts. In the matched part the survivor is `==` to `!=` in `isSingleItem`; in the pr part it is `>=` to `>` at the new limit. The added assertion killed it in every round.
- The first cold run (100 s) was the first run on a simulator created with `scripts/temp-simulator.sh` just before the script started: its build took 29 s and its mutant phase 47 s, against 5 to 6 s and 20 to 21 s in the other two rounds. Why was not looked into. In the cold runs of one process per mutant, the mutant phase took 21 s (median) for five mutants; with `--shared-process` it took 2 s.
- After the assertion, the pr part takes over nothing: the edited test file is the one whose test killed the other three mutants, and `--reuse` runs a mutant again when a file that declares its killing test changed. In the matched part the assertion is in a file of its own, and the four Killed results are taken over.
- The medians of the repeats are 8 to 15 s (single runs up to 26 s), mostly the incremental build (3 s), the baseline (3 s) and the final baseline. On five mutants those fixed costs are most of a run.

The summaries and the exact commands of these runs are in [a comment on #486](https://github.com/RyoHirota68/xcmutate/issues/486). To run it again, boot a simulator and run:

```bash
scripts/benchmark-xcmutate.sh <SIMULATOR-UDID> <output-dir> --rounds 3
```

These numbers and those of swift-mutation-testing do not describe equal workloads: one is a five-mutant iOS app with app-hosted tests and a simulator, the others are Swift packages of hundreds of mutants with all seven operators on fifteen workers, on another machine. That the matched edits are the same rests on swift-mutation-testing's documentation of its operator, not on a run of it. Larger apps, other machines and GitHub-hosted runners were not measured.

## What was not compared

- Muter's speed on more than one app. The measurements against Muter are of one small iOS app with app-hosted XCTest, on one kind of runner, with a cold build cache. Muter's parallel workers (Swift Package Manager only), UI tests and Swift packages were not measured. [speed.md](speed.md) has measurements of xcmutate alone on two of the sample projects that ship with Muter.
- swift-mutation-testing in a run of its own: this project does not run it, and its times above are those it published ([swift-mutation-testing](#swift-mutation-testing)).
- Whether Muter has an equivalent of the checks, gates and files named above. Its README does not describe one; its source was not read again for this page.

## Where the facts about Muter come from

They were read on 2026-12-01 at release tag `17` (2026-11-25, commit `9e46bd6`). Earlier versions of this page rested on commit `5c85409` (2026-10-23) of Muter's `master` branch; the release before 17 was `16` (2023-09-16). After the tag, `master` has moved on (41 commits on 2026-12-01); this page does not describe those changes beyond the number of operators.

| Statement | Source |
|---|---|
| All mutants are embedded in one build as switches | README, "Mutant Schemata" |
| Muter works on a copy of the project | README, "How Does It Work?" |
| Files are selected with `--files-to-mutate`, which takes glob expressions | README, "Available Flags", and the CI example at the top |
| Files below a coverage value are left out | README, "Configuration Options", `coverageThreshold`; release notes, #252 |
| Code without coverage is left out | README, "Available Flags", `--skip-coverage`; release notes, #324 |
| The reports are plain, JSON, HTML and Xcode | README, "Available Report Formats" |
| Four operators are described at the release; six on `master` on 2026-12-01 | `Docs/mutation_operators.md` at tag `17` and on `master`; the README names the same four for `--operators` |
| The split run for a mutated project that does not compile | README, "Using Muter's test plan"; release notes, #273 |
| Parallel workers for Swift Package Manager projects only | README, "Configuration Options", `mutationTestWorkers`; release notes, #312 |
| Test plans, Swift Testing, `--configuration` | Release notes, #268, #306 and #256; README, "Available Flags", for `--configuration` |
| The default time limit per mutant | README, "Configuration Options", `mutationTestTimeout`; release notes, #294 and #312 |
| Developed since 2018 | The creation date of the repository |
| UI test suites, tvOS and watchOS | README, "FAQs" |
| Any executable can start the tests | README, "Configuration Options", `executable` |

[how-it-works.md](how-it-works.md#design-goals) has the design goals of xcmutate.
