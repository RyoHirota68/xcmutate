# How the tool is verified

A wrong verdict of a mutation testing tool does not show in the score, so the verdicts have to be checked some other way. This page lists what the verdicts of xcmutate are checked against, what kinds of wrong results were found on the way, and what has not been verified. The mechanisms themselves are described in [how-it-works.md](how-it-works.md#self-checks).

Each section says which version or date its results come from. The checks ran with Xcode 27.2 on an iOS 27.2 simulator and on macOS 27.0 unless a section says otherwise.

## What each verdict needs

A mutation testing tool can report *Survived* for a mutant that was never really tested: the switch did not reach the test process, fewer tests ran, or the tests that would have failed were not selected. It can report *Killed* for a mutant whose tests failed for another reason, such as a file left behind by the previous mutant. Either mistake makes the report useless, and the score does not show it. So the tool gives no verdict without evidence for it.

| Verdict or mode | What is required | What changes it |
|---|---|---|
| Survived | A record that the mutant was switched on while the tests ran, and a run that executed as many tests as the baseline. Without them the result is an error | Nothing |
| Killed | The same tests have passed with every mutant off since the last failing run on that destination | `--confirm-kills` (below) |
| Killed with `--confirm-kills restore` (not the default) | Instead of a run without mutants after a failing run, the app's containers and the simulator's keychain are put back to a copy taken right before the baseline, and what the copy does not cover (keychain by access group, pasteboard unless all of it came from the Mac's, privacy permissions, the app's notifications, the App Groups of other apps except those only of the apps that come with the simulator, the records of Photos and Contacts, Calendar's items outside subscribed calendars and its subscribed calendars, with a calendar of holidays that the system added after the copy taken into it after a run of all the tests without mutants passed with it) must equal the copy's; otherwise the tests are run as with `auto`. It rests on two assumptions that are not checked: the tests depend on nothing outside the simulator, and give the same result from the same state | Use `auto` when either assumption does not hold |
| Survived with `--select-tests reach` | A mutant that passes the suites that execute it is run against all selected tests before it is reported as Survived. When only tests of suites that do not reach the mutant fail in that run (with `--runner swiftpm`, also when the failed tests that are named are all outside them and others are not named, `killedByIncomplete`), it is run once more right after the tests passed without mutants, and it is Killed only if that run fails too | `--no-recheck-survivors` skips that run; such survivors are marked in every report and can be false. With `--confirm-kills none` a failure of that run counts as it is |
| Killed with `--select-tests reach`, by a run against all selected tests | A mutant can be run against all selected tests without a recheck: its code was evaluated unequally often in two runs without mutants, or its tests could not be narrowed. When only tests of suites that do not reach the mutant fail in that run (with `--runner swiftpm`, also when the failed tests that are named are all outside them and others are not named, `killedByIncomplete`), it is run once more right after the tests passed without mutants, and it is Killed only if that run fails too. A test outside the reach that detects the mutant through state kept in the process fails again. Not repeated: a mutant whose code the baseline also saw evaluated outside every test (what it sets is there for every suite), a run whose reach cannot narrow (tests overlapped in the trace, or the suites of the result bundle do not add up to the tests that ran), and the run of `--confirm-kills full` after a detection by narrowed tests | With `--confirm-kills none` a failure of that run counts as it is |
| Killed with `--select-tests reach` | The suites that reach the mutant detect it. For a mutant that is run against all selected tests, the suites that detected other mutants of its declaration can detect it first, run by themselves ([usage.md](usage.md#--select-tests-reach)). The report marks such results (`narrowedOnly`), because state of another suite can hide a mutant in a run of all tests | `--confirm-kills full` also runs them against all selected tests, and that run decides |
| Any result with `--only-testing` or `--select-tests auto` | The result holds among the selected tests only: a test that was not selected might still reach or detect the mutant. The report states that | Nothing |
| Survived with `--shared-process` | A mutant whose tests pass in a process that ran several mutants is confirmed in a new process | `--trust-shared-survivors` skips the confirmation |
| A mutant that could not be judged | It is reported as RunnerError or NotActivated and is not counted. Every report shows the number, and the run ends with exit code 7, with or without a gate | Nothing |

`--confirm-kills` has five levels:

- `auto` (the default): after a run that did not pass, the next mutant's tests are run once with all mutants off before the mutant. This does not cover state that a *passing* run leaves behind.
- `all`: as `auto`, and a failure that follows another mutant's passing run is repeated after a run without mutants. It must fail again. This covers state left by a passing run.
- `full`: as `auto`, and with `--select-tests reach` every mutant that its narrowed tests detect is run once more against all selected tests.
- `restore`: as `auto`, but on an iOS simulator with app-hosted tests the run without mutants after a failing run is replaced by putting back a copy of the destination (the table above). The final baseline and the run of all tests that rechecks a survivor are still made.
- `none`: a failing run counts as it is. State left by one mutant can then be reported as a detection of the next.

A run that is stopped and continued with `--resume` runs each detection of the earlier run again, so that it gets these checks in the resumed run, whatever the level; only Survived, NotReached and CompileError are taken over ([usage.md](usage.md#interrupting-and-resuming)).

[usage.md](usage.md#failures-caused-by-state-left-behind) describes the levels for each mode of running, and [usage.md](usage.md#selecting-tests) the test selection.

Whether tests passed or failed is taken from the exit code of `xcodebuild`, the result bundle and the activation record. It is not read from log text. The log is read only to decide when to stop a run early and which test was running then ([reports.md](reports.md#how-a-verdict-is-reached)). With `--runner swiftpm` there is no result bundle: Swift Testing's results come from SwiftPM's result file, and XCTest's on Linux from SwiftPM's result file of `--parallel`, on macOS from XCTest's own lines in the log of its one process, read strictly; a mutant's run whose lines do not tell what ran gets no verdict ([usage.md](usage.md#running-the-tests-with-swift-test)).

## A fixture app with an expected result for every mutant

`Fixtures/SampleApp` is an iOS app made of small cases. Each case was written to produce a known result, and `expected.json` records that result before the tool runs. There are 537 expectations:

| Expectation | Count |
|---|---:|
| Mutants with an expected verdict | 468 |
| …Killed (crashes included) | 369 |
| …Survived | 56 |
| …NotReached | 36 |
| …Timeout | 4 |
| …CompileError | 3 |
| Candidates that must be ignored, each with its reason | 69 |

`scripts/verify-fixture.sh` runs every mutant and compares each result with its expectation. It also compares the number of builds, the excluded files and the kinds of warnings. A result without an expectation fails the check.

The check passed in each of these modes when the fixture had 464 expectations (464 of 464). The cases added since then were checked with `--select-tests reach --shared-process` (516 of 516 on a GitHub runner on 2026-12-21, before the 10 expectations of the argument-removal operator were added):

- one process per mutant (`--shared-process off`);
- `--shared-process`;
- `--select-tests reach`;
- `--select-tests reach --shared-process`;
- `--shared-process --workers 2`.

A second fixture covers two unit-test targets in a test plan with two configurations (15 expectations, with one process per mutant and with `--shared-process`).

## The faster modes are compared with one process per mutant, mutant by mutant

One process per mutant (`--shared-process off`, the default up to 0.20.0) gives every mutant a clean process. It is the reference. `scripts/compare-reports.py` compares the report of each faster mode with it, one mutant at a time. For the fixture, all 403 mutants it had then have the same verdict in all four comparisons.

The same comparison was made on the sample projects that ship with [Muter](https://github.com/muter-mutation-testing/muter) and on a large production iOS app (below).

## Reproductions of the wrong results that were found

Reviews and adversarial tests of the tool found wrong results of the following kinds. Each one is now a small Swift package in `Fixtures/Regression` with its own expected verdicts, and `scripts/verify-regressions.sh` runs them all (one process per mutant, `--shared-process`, `--workers`).

| Kind of problem | What went wrong before the fix | Reproduction |
|---|---|---|
| State left behind by a failing run | A file that one mutant's run left behind failed the next mutant's tests, which was reported as Killed | `StateLeak`, `LeftoverElsewhere` |
| State left behind by the mutant's own passing run | With `--select-tests reach`, the narrowed tests of a mutant passed and left a file; the recheck against all tests failed on it in a test that runs before them, which was reported as Killed | `OwnLeftover` |
| State left behind by the mutant's passing run of the suites run first | With `--select-tests reach`, a mutant passed the suite that detected another mutant of its declaration, run first by itself, and left a file; the run against all tests that followed failed on it in a test that runs before that suite, which was reported as Killed | `LeftoverAfterSuitesFirst` |
| A file that a crashed test left in the work copy | Every run without mutants after it failed, the destination was dropped and the remaining mutants were RunnerError | `WorkCopyLeftover` |
| State left inside a shared process | A singleton that one mutant no longer emptied failed the next mutant's tests | `SharedState` |
| Workers on one Mac | Two test processes that ran side by side failed each other | `SharedState` with `--workers` |
| Narrowed tests miss the detecting test | A mutant passed the suites that run its code, while a test of another suite would have failed on state left in the process: a false Survived | `StateAcrossSuites` |
| A test outside the reach that does not always pass | In the recheck of a survivor, one failure of a timing-sensitive test that never runs the mutated code was reported as Killed | `FlakyOutsideReach` |
| A test outside the reach that does not always pass, for a mutant run against all tests | A mutant whose code runs once per process was run against all tests without a recheck, and one failure of a timing-sensitive test that never runs the mutated code was reported as Killed. Mutants that a test outside the reach detects through a value kept in the process stay Killed | `FlakyOutsideUneven` |
| State of another suite hides a mutant | Narrowed tests detect a mutant that a run of all tests does not | `HiddenByOtherSuite` |
| A suite that needs another suite | A suite that only passes after another suite failed with or without the mutant when run by itself: a false Killed | `DependentSuites` |
| Code dropped from the run | Shapes of Swift code that did not compile once instrumented, or that were taken for test code, were silently left out | `Shapes` |

`scripts/verify-fixture-guards.sh` puts the same shapes on an iOS simulator, together with mutants that crash the host several times in a row and a loop that never ends. All 26 expected verdicts match in each of ten modes. Two of them depend on the mode: a mutant that fails an XCTest test before it crashes the host in a later test is Crash in a run to the end, and Killed with `--shared-process` against all tests, where it is run alone in a run that stops right after its first failing XCTest test. Both are detections. Such a run stops a Swift Testing test only when its outermost suite has ended, so a crash later in the same suite is still reached and the mutant stays Crash.

Not every finding led to a change in behavior. One is a documented limit instead: a file that the parser rejects is named and fails a gate but is not mutated ([operators.md](operators.md#positions-that-are-never-mutated)). A crash is recognized only by the runner's record of one ([reports.md](reports.md#how-a-verdict-is-reached)): with Xcode 27.2 and 26.2, a package whose tests crash, call `exit(1)`, and quote "Crash: xctest", "Test crashed with signal" and "crash count exited with signal 11" in their assertions gave a crash only for the tests whose process crashed (`Crash: xctest` with 27.2, `Test crashed with signal abrt.` with 26.2). The test that called `exit` got "The test runner exited with code 1 before finishing running tests" from both versions, which is not a crash (`DefectRegressionTests`).

## Mechanical checks of the instrumentation

Embedding mutants must not change what the program does while every mutant is off.

- Unit tests compile and run small programs with `swiftc`. With all mutants off, the output must equal the original's. With one mutant on, it must equal the output of the source with that change written in.
- `scripts/verify-generated-programs.sh` does the same for 30 generated programs. It also runs each program while it records infection, when the mutated values are computed as well, and requires the original output; and a mutant recorded as never infected must give the original output with its change written into the source.
- `scripts/verify-public-corpus.sh` instruments about 500 files from four public repositories at fixed commits and type-checks two of them as whole modules.

## Muter's verification data

`scripts/verify-muter-fixtures.sh` fetches Muter at its release 17 (2026-11-25) and runs its mutation examples and sample projects through xcmutate.

- Of the 56 mutants that Muter's unit tests expect, xcmutate makes 50 at the same position. The other 6 are intended differences of three shapes: xcmutate removes neither a declaration `let x = call()` or `var x = call()` nor a call that ends the body of a function that returns a value.
- Muter's regression snapshots hold 85 mutants. xcmutate makes 57 of them, and for 54 the result (detected or not) is the same. The 3 that differ are rewritten differently by the two tools (`>` becomes `<` in Muter and `>=` here).
- Of the 28 that xcmutate does not make, 26 are in branches of `#if` that are not compiled for macOS, where the run takes place. xcmutate leaves them out with the reason `inactive-if-config`; Muter reports all 26 as survived. One is a statement in a closure, which only `closure-statement-removal` (off by default) mutates; with that operator on, xcmutate detects it, as Muter does. One has no position in Muter's snapshot (line 0).
- Before release 17, this page gave 102 of 105 mutants made and 99 with the same result, measured with an earlier development version. The current version makes 77 of those 105; the cause of the difference was not looked into.

## The tool on its own source

`scripts/self-mutation.sh` runs xcmutate on its own source, against its own unit tests. Each pull request that changes code under `Sources/` runs it on the lines it changes ([CONTRIBUTING.md](../CONTRIBUTING.md#the-tool-on-itself)); the runs below were made on whole files and on the changes of a release. The last full run was made with a development version shortly before 0.13.0: 256 mutants were judged and 235 detected (91.8%). No survivor was left in the files that turn an observation into a verdict, read the config file, or decide which tests must pass before a mutant runs. For version 0.13.0 the run covered the lines changed since: 105 mutants, 81 detected. Tests were added for four of the nine survivors; the other five are equivalent or change nothing a reader of the report can see.

A run over the changes of #168 and #178 (the warnings about state that a mutant left behind, and the messages of a failed build) detected 24 of 47 reached mutants. Tests were added for those declarations, and the 34 mutants that are on their lines now were run again (`--only`): 31 detected (one of them a Timeout), 3 survived. Two of the survivors change the operand `!first.failed.isEmpty` in `MutantExecutor.standsAlone`; it decides only when the tests run through xcodebuild, since with the test runner of the unit tests the other operand is always true. The third removes a progress line whose text the report's `stateLeak` warning also holds.

The run leaves out the tests that compile programs or run the built `xcmutate` executable: they take most of the time, and the executable's messages are not seen while its own source is mutated. The test target `CommandTests` reaches the part of `Sources/xcmutate` that decides what a command line may say: it imports the executable's module and parses command lines in the test process, so a mutant of a command's `validate()` is detected there (#438). The rest of `Sources/xcmutate`, which only the executable reaches, is NotReached in this run. The decisions that end a run (its exit code, the end of the progress file) and those of `RunSession.run()` are therefore functions of `MutatorRunner` that the unit tests call. What only a whole run reaches is left to the fixture runs and the regression fixtures: the rest of `Sources/xcmutate`, the lines of `RunSession.run()` that call those functions, and the parts of `MutantExecutor` that run only on a real destination (the first run of a worker's tests, and the warning about a process that ended without a result after a mutant's run).

## A large production iOS app

The tool was run repeatedly on a large production iOS app while it was developed: first on two files, later on eight files with about 200 mutants and about 1,200 tests in the selection.

- With an earlier development version, `--shared-process` was compared with one process per mutant on those eight files. Every mutant was detected, or not, in both. A few detections had different names (Crash in one, Killed in the other).
- With version 0.13.0 the eight files were run four times with `--select-tests reach --shared-process`. Every mutant was detected, or not, exactly as in that earlier run, in all four. Once, a mutant was a Timeout where it had been a Crash.
- None of the mutants that passed their narrowed tests was detected by the run against all tests that follows.

The times of these runs are in [speed.md](speed.md#a-large-production-app).

## Pull requests that change only tests, on an iOS app

`scripts/verify-ios-test-scope.sh <UDID>` checks `test-scope`, `compare` and the action's [`test-only-pull-requests: compare`](ci.md#pull-requests-that-change-only-tests) on an iOS app that hosts its tests, on a simulator of its own. It was run with Xcode 27.2 on an iPhone simulator with iOS 27.2. The app is a disposable git repository made from the settings of `Fixtures/SampleApp`: an app target, a local Swift package and two unit-test targets, `SampleAppUnitATests` with XCTest and `SampleAppUnitBTests` with Swift Testing, each with a suite named `PricingTests`. There are no UI tests. It has three production files: free shipping above 50 in the app, a discount from 512 in the package, and a receipt label that only another suite, `ReceiptTests`, reaches. The XCTest suite checks free shipping on both sides of 50 and only calls the discount at 512; the Swift Testing suite checks the discount on both sides of 512 with parameterized tests and only calls free shipping at 50.

The commits: `main`; `boundary`, which changes only the tests (the XCTest suite asserts free shipping at 50, and the parameterized test gets the argument 512); `weakened`, which changes only the tests after `boundary` (the assertion at 50 becomes a call and the argument 512 is removed, while the other target's suite still reaches both values); and `changed`, which adds a function to the app's production file after `boundary`.

| Case | Result |
|------|--------|
| A run of whole files with `--select-tests reach --write-impact-map` on `main` | The map records the receipt for `ReceiptTests`, and the two other files as reached by an unknown suite (`*`): both targets have a suite named `PricingTests`, and the names of the tests in the trace carry no target ([#519](https://github.com/RyoHirota68/xcmutate/issues/519)) |
| `test-scope --since` with the map, on `boundary` and on `weakened` | Both `PricingTests` suites, and the shipping and discount files only; the receipt is left out |
| On each of the three commits, a run scoped as `test-scope` says (`--only-testing` both suites) and a run of every test, on the same two files and options | Both baselines pass; each of the 4 mutants gets the same verdict in both |
| `compare` of `main` and `boundary` | added 2: the two boundary mutants, each by a selected test; kept 2, among them the ternary of the shipping fee |
| `compare` of `boundary` and `weakened` | lost 2: the same two keys; kept 2 |
| `compare` of the runs of every test | The same added and lost keys |
| `compare --test` with the suite of one target | That target's boundary mutant is by a selected test. The boundary mutant that the other target's suite detects is counted as by a selected test as well, which is wrong ([#519](https://github.com/RyoHirota68/xcmutate/issues/519)); the script reports it as a known issue |
| `compare` of `main` and `changed` | The mutants of the changed file are unavailable because its source differs; the discount's boundary mutant is still added |
| `compare` of a run of every test on `main` and the scoped run on `boundary` | Nothing added; every mutant unavailable because the runs selected tests differently |
| The action, `boundary` into `main`, with the map | Two runs; `comparison-scope` `partial`, 2 of 3 files; the two boundary mutants added, and the comment says that the comparison is partial; the last step passes |
| The action, `weakened` into `boundary`, with the map and `fail-on-lost` | The map is not used, with that reason: every file, `comparison-scope` `full`. Two runs; `comparison-status` `lost`, `comparison-lost` 2 (the two boundary mutants), the tool's exit code 0; the last step fails with the error of `fail-on-lost` |
| The action, a malformed `xcmutate.accepted.json` with a test, with `fail-on-lost` | One run as usual, which cannot read the file either and ends with exit code 1; `comparison-status` `incomplete`, with the reason; the last step fails, the job summary says that the comparison is incomplete, and nothing says passed. A comparison that is incomplete after runs that passed was not produced here (`scripts/verify-action-gate.py` checks that decision without runs) |

In the run that passed, each run of the two files took 36 to 48 s with the build, which the runs share in one work directory, the map's run of three files 117 s, and each case of the action with two runs 79 to 86 s. The whole check took 578 s on a loaded Mac (a load average around 100). The action was run on this Mac through its scripts (`action/run.sh`, `action/result.sh`) with the environment of a `pull_request` event, not in a workflow on GitHub.

## What has not been verified

[limitations.md](limitations.md#not-yet-verified) lists what has not been tried (toolchains, platforms, parts of the GitHub Action, some options) and the [known issues](limitations.md#known-issues).
