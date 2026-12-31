# Making a run faster

A run costs one build, plus an amount per mutant. That amount depends on two things, and this page keeps them apart:

- How many test processes are started. Each launch has a fixed cost that has little to do with your tests.
- How long the tests are that each step runs. No option removes this cost; options can only narrow the tests.

In a project with a short test run the first dominates, and in a project with a long one the second does. The advice for the two differs.

## How the numbers were measured

- Machine: one 12-core Apple silicon Mac with 48 GB, Xcode 27.2, an iOS 27.2 simulator. The Mac was running other builds at the same time, so read the times with a margin.
- Version: 0.13.0 unless a table or sentence says "earlier development version". Those versions were never published. Their numbers are kept where the measurement was not repeated.
- Repetitions: most numbers are from a single run. Repeated runs are noted.
- What is counted: "mutant phase" is the time from the first mutant to the last. It does not include the build or the baseline.

The projects that appear below:

- The fixture: `Fixtures/SampleApp`, an iOS app with an app-hosted unit-test target. In 0.13.0, whose numbers are used below, its 105 tests took 0.2 s, and the tests reached 377 of its mutants; it has grown since.
- The load fixture: the same app with 1,000 added tests that only take time (`scripts/make-load-fixture.sh`). One run of its 1,105 tests takes 31 s inside a process and 44 s under `xcodebuild`. The measurements use five files with 75 mutants.
- LogicKit: `Fixtures/LogicKit`, a Swift package without a host app (6 tests, 23 mutants).
- The app: a large production iOS app with about 7,000 tests that take 90 to 100 s.

## Where the time goes

With one process per mutant (`--shared-process off`, or the default `--shared-process auto` when it decides against shared processes), every mutant gets one `xcodebuild test-without-building`, which launches the test host from scratch:

| One mutant, one process | Fixture (app-hosted) | The app, about 25 tests selected | LogicKit on a simulator (no host app) | LogicKit on macOS |
|---|---:|---:|---:|---:|
| Whole invocation | 5.0 to 5.4 s | 7.8 s | 2.0 s | 2.2 s |
| …of which the tests | 0.2 s | 0.3 s | under 0.1 s | under 0.1 s |

With short tests, almost all of the time is spent outside the tests: starting `xcodebuild`, installing and launching the host app, connecting the test runner. That cost is paid again for each mutant, so the number of launches decides the time.

With long tests the opposite is true. On the app, a run of all tests takes 88 s per mutant. And the tests are not run only once per mutant:

- a detection is followed by a run without mutants, so that state left behind is not counted as a detection of the next mutant;
- a shared process starts with two runs without mutants (with `--select-tests reach`, the second runs only the suites of its mutants);
- a mutant that never ends is waited for during a multiple of the tests' time.

Each of these steps is as long as the tests it runs. The second half of this page is about them.

## What the tool can do

In the order in which the steps usually help.

### 1. Run fewer mutants: `--since`

`--since origin/main` keeps the mutants on changed lines. This saves more than any other step: the fixture has 377 reached mutants, and a typical diff has a few dozen.

### 2. A booted simulator

A simulator that `xcodebuild` has to boot is shut down after every invocation: about 26 s per mutant instead of 5 s on the fixture. `run` therefore boots a destination that is shut down once, while the build runs, and shuts it down again at the end ([usage.md](usage.md#run)); it warns when the boot fails. Booting it yourself and leaving it running (`xcrun simctl boot <UDID>`) also saves that one boot per run.

### 3. Run only the tests that matter

All tests run for every mutant unless you say otherwise.

- `--only-testing <Target>/<Class>`: name them.
- `--select-tests auto`: the tests named after the mutated files.
- `--select-tests reach`: for each mutant, the suites that actually executed it.
- Leave UI test targets out. They are not supported and would only cost time.

On the app, a mutant took 7.6 to 7.8 s with either kind of selection instead of 88 s (earlier development versions). By default, a mutant that passes its narrowed suites is then run against all selected tests; see [what the recheck of survivors costs](#what-the-recheck-of-survivors-costs).

Narrowing the tests of a mutant narrows every step that runs "its tests": its own run, the run without mutants before it, and its timeout. With a test run longer than a few seconds, `--select-tests reach` is the first option to add, and it needs `--shared-process` to work fully. Without `--shared-process`, a mutant that exactly one test reaches is not narrowed ([usage.md](usage.md#selecting-tests) explains why).

### 4. One test-plan configuration: `--only-test-configuration`

A test plan with two configurations runs the tests twice per mutant and relaunches the host each time. In one measurement, picking one of two configurations took a mutant from 12.3 s to 7.8 s. `run` prints a note when a plan has more than one configuration.

Whether one configuration is enough is your decision. It is enough when the code under test does not depend on what the configurations vary (language, region).

### 5. Several mutants per process: `--shared-process`

This is on by default where it is expected to save time ([`--shared-process auto`](#letting-the-tool-decide---shared-process-auto)); `--shared-process` makes it always on, and `--shared-process off` turns it off. The test host is launched once, and a driver inside it runs the mutants one after another.

- A mutant whose tests fail there, and pass again without it, is Killed.
- A mutant whose tests pass there is run once more in a new process, with the mutant on from the start.
- A mutant that cannot be judged in a process that has already run the tests also gets a new process ([usage.md](usage.md#running-faster)).

The tool starts these processes itself, without `xcodebuild`, which keeps the second run cheap.

With short tests:

| | Version | One process per mutant | `--shared-process` | Same verdicts |
|---|---|---:|---:|---|
| Fixture, all 377 reached mutants | 0.13.0 | 4,150 s (11.0 s per mutant) | 536 s (1.4 s) | 403 of 403 |
| Fixture with `--select-tests reach` | 0.13.0 | 4,175 s | 467 s (1.2 s) | 403 of 403 |
| Fixture, two test-plan configurations × two unit-test targets, 13 mutants | 0.13.0 | 447 s (34.4 s) | 153 s (11.8 s) | 15 of 15 |
| LogicKit on macOS, 23 mutants | earlier | 54 s (2.3 s) | about 1 s (under 0.1 s) | 23 of 23 |
| BonMot (a library among Muter's sample projects, macOS), 183 mutants | earlier | 1,080 s (5.9 s) | 534 s (2.9 s) | 269 of 269 |
| FFCParserCombinator (same origin, macOS), 18 mutants, 10 of which crash | earlier | 207 s (11.5 s) | 172 s (9.6 s) | 19 of 19 |

What the option saves depends on what your mutants do:

- Killed in the shared process: about one run of the mutant's tests plus one check run of the same tests.
- Tests pass (a survivor, most of the time): one run in the shared process plus one new process. What the new process costs, apart from the tests (measured with an earlier development version):

  | Test host | Under `xcodebuild` | Started by the tool |
  |---|---:|---:|
  | No host app, macOS | 2.2 s | 0.1 s |
  | App on a simulator that the tool created for `--workers` | 5.2 s | 1.2 s |
  | App on a long-lived simulator shared with other work | 5.2 s | 3.0 to 3.4 s |

  The difference between the last two rows is the time the app itself takes to start on that simulator. The tool can remove `xcodebuild`'s share of a launch, not the app's.
- A mutant that never ends: the limit of one run of its tests, in the shared process, when the same tests had just passed there without mutants (11.5 s on the fixture, 22 s on the load fixture). The shared process is lost and a new one is started.
- A crash: the shared process is lost, and the mutant is run under `xcodebuild`, twice (a Crash must repeat). When crashes and hangs come more often than kills in a test target, the tool stops sharing there for a while; the other targets go on, and mutants that only that target can judge run one at a time. Such code costs about what it costs without the option (FFCParserCombinator above).
- Code that runs at app launch or once per process: always a run under `xcodebuild` against all selected tests (21 of 377 mutants on the fixture).

`--trust-shared-survivors` reports a mutant whose tests passed in the shared process as Survived without the second run. The second run exists because a process that has already run the tests can hide a failure. Without it, a survivor in the report may be a mutant that a clean process would have killed ([usage.md](usage.md#running-faster) has the example). Since the second run is cheap, there is little to gain from skipping it.

`--no-direct-launch` lets `xcodebuild` start every process. The tool does this by itself, with a warning, when your tests do not pass in a host that it started.

Shared processes need tests that pass twice in a row in one process and no UI test target in the selection. When they cannot be used, the run says why (`sharedProcessUnavailable`) and runs every mutant in a process of its own, with the same verdicts.

### When `--shared-process` helps, and when it does not

The numbers above come from projects whose tests take a fraction of a second. With a long selection the option can cost time. On the app, with about 1,200 tests in the selection (about 45 s for one run), **an earlier development version was slower with the option than without it**: 8,039 s against 4,676 s for the same mutants (the second number with two workers and `--confirm-kills none`).

The time went into steps that are as long as a run of the selection: the runs without mutants between mutants, the two runs at each start of a shared process, and the waits for mutants that never end. Later changes shortened each of those steps. On the load fixture, which reproduces them:

| Load fixture, `--select-tests reach --shared-process --no-recheck-survivors`, 75 mutants | That earlier version | 0.13.0 |
|---|---:|---:|
| Mutant phase | 1,903 s (25.4 s per mutant) | 495 s (6.6 s) |

With the default recheck of survivors, the 0.13.0 run takes 954 s ([below](#what-the-recheck-of-survivors-costs)).

`--shared-process` helps when

- most mutants are killed or survive without crashing or hanging the process. Each of them saves a launch (4 to 8 s with a host app, 2 s without);
- the tests that a mutant runs are short, because they are few or because `--select-tests reach` narrows them. Inside a shared process a killed mutant costs two runs of its tests, and four when it follows a survivor;
- the tool can start your test host itself (no `directLaunchUnavailable` warning). Otherwise every survivor costs a full `xcodebuild` launch, as without the option.

It helps little, or costs time, when

- every mutant runs a long selection (no narrowing). A killed mutant then costs two to four runs of the selection inside the process. With 45 s per run, saving a 5 s launch gains nothing. Narrow first (item 3);
- most mutants crash the test host. Each costs the shared process, a new one, and two runs under `xcodebuild`;
- much of the mutated code runs once per process (`static let`, lazily built caches, app start-up). Each such mutant needs a run of all selected tests in a separate process, and another without mutants before the next mutant;
- the tests are slow and the mutants few. The two runs at the start of the first shared process (62 s on the load fixture) are needed once per unit-test target and configuration, and a handful of mutants does not earn them back.

### Letting the tool decide: `--shared-process auto`

This is the default. With `--shared-process auto` the tool weighs, after the baseline, what shared processes save against what they cost ([usage.md](usage.md#--shared-process-auto)):

```
mutants × launch  ≥  units × launch + first runs + second runs
```

The left side counts one saved launch per mutant. The measurements above saved more than that: on the fixture 9.6 s per mutant (11.0 s against 1.4 s) with a launch of about 5 s, and on the load fixture about 9 s per mutant (75 mutants with `--select-tests reach`: 1,617 s with one process per mutant, measured on its variant in which two suites reach every mutant, and 946 s with `--shared-process`). That is close to two launches per mutant: one for the mutant and one for the run without mutants after a detection. The rule asks for one, so it still holds where crashes and hangs take about half of that saving away (FFCParserCombinator above saved 1.9 s per mutant). The right side is the start of a shared process in each unit: a launch and the two runs of the tests without mutants. A unit's process runs only the tests of its own target, so each unit is charged the baseline's time of that target, and with `--select-tests reach` the second run the time of that target's suites that reach the mutants. Without times per suite, several units are charged the tests of all of them once for each of the two runs. Every project in the table below has one unit, where both runs are the whole selection.

With `--baseline-report`, the rule weighs each mutant by its chance of detection in the earlier report ([usage.md](usage.md#--shared-process-auto)). On the load fixture with 4 units (#539), a surviving mutant cost more in shared processes, because it is run again in a process of its own: 4 survivors took 107 s with one process per mutant and 201 s with `--shared-process`. A detected mutant cost less: all 15 reached mutants, 11 of them detected, took 737 s and 306 s with `--select-tests reach`, where only a shared process could narrow 12 of them to their suites. With `--select-tests none`, the same 15 took 700 s and 642 s, within the noise of that Mac; the rule chooses one process per mutant there, because it charges the runs without mutants after a detection the same in both modes, although shared processes needed 6 of them where one process per mutant needed 12.

What the rule gives for the projects on this page:

| | Launch | Tests of one run | Shared processes from |
|---|---:|---:|---:|
| Fixture | about 5 s | 0.2 s | 2 mutants |
| Load fixture | about 5 s | 31 s | 14 mutants |
| LogicKit on macOS (measured with `auto`) | 1.3 to 1.9 s | 0.3 to 0.4 s | 2 mutants |
| The app, all tests selected, without narrowed tests | about 9 s | about 87 s | 21 mutants |
| The app, `--select-tests reach`, one file whose mutants about 45 tests reach | about 9 s | about 87 s, then under 1 s | 11 mutants |

The rule does not see crashes and hangs in advance, or the share of mutants that survive. It errs towards one process per mutant only for small numbers of mutants, where the difference is a minute or two.

One more project was compared: a small SwiftUI app with an app-hosted test target and three local Swift packages, with XCTest and Swift Testing (`bench/Transit` of another Swift mutation tool). Measurements were taken with a development version after 0.20.0 on an Apple M4 Pro Mac that was running other builds at the same time (load average 140 to 970), so the times carry a wide margin. In every row, every mutant got the same verdict as with one process per mutant.

| Run | One process per mutant | `--shared-process auto` | `--shared-process` | What `auto` chose |
|---|---:|---:|---:|---|
| One of the packages on macOS, 37 mutants | 171 s | 19 s | 21 s | shared processes (37 × 2.1 s ≥ 1 × (2 × 0.4 s + 2.1 s)) |
| The app on an iOS simulator, 30 mutants (`--max-mutants 30`) | 542 s | 127 s | 161 s | shared processes (30 × 2.3 s ≥ 4 × (2 × 3.6 s + 2.3 s)) |

All 135 mutants of the app took 658 s with `--shared-process --select-tests reach`, against 1,799 s with one process per mutant earlier the same day, with the same verdict for every mutant.

`--shared-process off` (in a config file `sharedProcess: false`) gives one process per mutant; it is the reference that the faster modes are compared with ([verification.md](verification.md)).

### One process per mutant, started by the tool: `--launch-directly`

`--launch-directly` (experimental, [usage.md](usage.md#--launch-directly-experimental)) keeps one process per mutant, but the tool starts it instead of `xcodebuild`, and a failing run stops at its first failing test. It was measured against one process per mutant under `xcodebuild` (then the default) and `--shared-process` on GitHub-hosted runners (`macos-26`, Apple M1 (Virtual) with 3 cores, Xcode 26.6, an iPhone 17 simulator with iOS 26.5). Each workload ran in its own job, every mode three times with the order of the modes alternated, each run with a new build in a new work directory. The times are of the whole run, build and baseline included; building the tool, booting the simulator and one warm-up run of the tests were not counted. Every mutant had the same verdict in every run, and no run with `--launch-directly` fell back to `xcodebuild`. The [workflow and the raw reports](https://github.com/RyoHirota68/xcmutate-action-test/actions/runs/49190518641) are in the test repository.

| Workload | Default | `--launch-directly` | `--shared-process` |
|---|---|---|---|
| An app with 29 app-hosted tests, 49 mutants (46 Killed, 3 Survived) | 553 s (811, 553, 519) | 151 s (181, 151, 149) | 54 s (54, 51, 59) |
| An app with 3 tests, one killed mutant | 99 s (143, 73, 99) | 86 s (163, 73, 86) | 82 s (96, 80, 82) |
| The same app, one surviving mutant | 61 s (171, 61, 57) | 81 s (142, 81, 71) | 106 s (139, 106, 68) |
| The same app, two killed mutants and a test that sleeps 30 s | 251 s (324, 231, 251) | 253 s (467, 253, 245) | 331 s (317, 331, 347) |

Medians, with the three runs in the order they were made. With 49 mutants, the mutant phase went from 516 s to 119 s: each mutant's run and each run without mutants after a detection lost the launch by `xcodebuild` (the runs without mutants took 243 s and 58 s). With one mutant, what is saved (8.5 s for the surviving mutant) is about what the option costs: compiling the driver (9 s on that runner, and 16 to 180 s for the first compile on a new runner) and one run of the tests to check the tool's process. The one-survivor run with `--launch-directly` was 20 s slower in the median; 18 s of that was in the build and the baseline, which are the same `xcodebuild` steps in both modes and varied more than that between runs of one mode. With a 30 s test in every run, the tests dominate and the launch does not matter.

On a Mac (Apple M4 Pro, Xcode 27.2, iOS 27.2, other builds running), the full fixture check took 2,048 s with one process per mutant under `xcodebuild` and 1,052 s with `--launch-directly`, with 464 of 464 expectations met both times. 8 of its 377 mutants were run again under `xcodebuild`: 4 whose process ended without a result (crashes) and 4 that hung. The app with 49 mutants took 272 s and 105 s.

So the option pays for itself from a few mutants on, and it is meant for projects where `--shared-process` cannot be used, such as tests that do not pass twice in one process. Where shared processes can be used, they were faster. For a pull request with one or two mutants, one process per mutant under `xcodebuild` is as fast or faster.

### Where the time of your run went

The run ends with one line that splits the mutant phase and the final baseline into the parts above (also in the text report, and as `durations.breakdown` in the JSON report; [reports.md](reports.md#the-json-report)):

```
time of the mutant phase and the final baseline 3h32m: mutants run alone against all tests 1h58m (7: 4 evaluated before the tests, 3 evaluated unequally often); runs without mutants at the start of shared processes 31m00s (1); …
```

What helps depends on the largest part. Mutants run alone against all tests are code that runs at launch or once per process; each costs a run of the whole selection when it survives, and until its first failing test when it is detected (with `--shared-process`, unless the tests run in random order; the line says how many were stopped there). A smaller selection (`--only-testing`, one test-plan configuration) shortens both. The runs at the start of shared processes are a run of the whole selection and one of the mutants' suites. Runs of mutants against their own tests after a crash or a hang are as long as those tests.

### The next step at the end of a run

The text report and the job summary (`--report markdown:…`) add at most one line, `next step:`, that reads these parts for you. It says where most of the run's time went, measured, and one thing to try on the same command or why no option makes that part shorter. It is also `nextStep` in the JSON report. The pull-request comment does not show it.

The times are wall-clock times: the whole run from its start (the build and both baselines included) and the parts of the line above, which with several workers are already shares of the elapsed time. A part counts only when it took at least half of a run of at least two minutes; shorter runs get no line. The first rule that applies decides:

| What the run shows | The line says |
|---|---|
| It was cut short by `--time-limit` or an interrupt | Its times are of part of the run; `--resume` continues it. Nothing when `--stop-when-gate-decided` ended it |
| Mutants without a verdict (RunnerError, NotActivated) | Settle those first: a faster mode is kept only when it gives the same verdicts |
| The copy and the builds | How many builds were rebuilds after mutants that did not compile, and that the work directory keeps the build ([below](#7-reuse-the-work-directory)) |
| Mutants run alone against all selected tests, without narrowing | Try `--select-tests reach` on the same command (with one process per mutant, it says that the run may not be shorter), unless `--select-tests` was given, the config file sets `selectTests`, or the run used a profile (a profile that `init` wrote without `selectTests` left it out on purpose). On Linux, and after the warning `reachSelectionUnavailable`, it says that reach is not available |
| The same, for mutants that every suite reaches, code that runs before the tests, code evaluated unequally often, or tests not known for certain | Why those mutants run all selected tests; no option is proposed |
| Rechecks of survivors against all selected tests | That the recheck is what makes Survived hold for the whole selection, and that a test that detects a survivor removes its recheck |
| One process per mutant | The warning `sharedProcessUnavailable` when shared processes could not start, or the reason of `--shared-process auto` when it chose one process per mutant |

Nothing else gives a line: no more workers, no `--no-recheck-survivors`, no weaker `--confirm-kills`, no smaller selection of tests or mutants, and no saving in seconds, which the counts do not tell. Reports of `merge`, of a shard and of a run continued with `--resume` get no line, since their times are not those of one whole run. The line starts no build and no test.

A proposed option is a trial. Run it once on the same change and keep it only when the two reports list the same mutant keys with the same verdicts and the second run took less time ([getting-started.md](getting-started.md#when-the-first-run-is-slow) shows how).

### When every run of all tests is long

With tests that take many minutes, a run is the sum of its runs of all tests more than of anything per mutant: the baseline, the first run at the start of a shared process, the mutants run alone against all tests, the rechecks of survivors and the final baseline. Three options attack those steps; none is on by default.

- `--select-tests impact` ([usage.md](usage.md#choosing-the-tests-from-an-earlier-run---select-tests-impact)) makes "all tests" the suites that ran the changed files in an earlier run, so every one of those steps becomes a run of those suites. With 15 minutes for all tests and about 45 tests for the changed file, each such run becomes about a minute (an estimate, not measured on that app). What it gives up: the results hold among the chosen suites.
- `--stop-when-gate-decided` ([reports.md](reports.md#gates-and-exit-codes)) ends a CI run when its gate's result is known. A failing pull request stops at its first gap. Nothing is given up in the verdicts; the mutants after that point are not run.
- `--confirm-kills restore` ([usage.md](usage.md#failures-caused-by-state-left-behind)) replaces the run without mutants after a run that did not pass by putting the simulator back, which takes seconds. On one file of the fixture it replaced 23 of 27 such runs. It assumes tests that depend on nothing outside the simulator. The simulator's pasteboard follows the Mac's; what it takes from the Mac is not compared, so copying something on the Mac during a run does not make the tool run the tests instead.

### A large production app

The same eight files of the app were run five times with `--select-tests reach --shared-process`. They have about 200 mutants, about 180 of which the tests reach, and about 1,200 tests in the selection. The times are for the mutant phase; "per mutant" divides by the reached mutants.

| Run | Mutant phase | Per reached mutant |
|---|---:|---:|
| An earlier development version | 8,039 s | 44.7 s |
| 0.13.0, first run (during development of that version) | 5,305 s | 29.5 s |
| 0.13.0, second run | 4,184 s | 23.2 s |
| 0.13.0, third run | 4,373 s | 24.3 s |
| 0.13.0, fourth run (final version; other simulators were running at the same time) | 3,929 s | 21.8 s |

Every mutant was detected, or not, exactly as in the first run, in all four later runs. So with 0.13.0 a mutant on this app cost about 22 to 24 s, and 200 mutants took a little over an hour. Where the time goes:

- More than a third is the recheck of survivors. In the second and third runs, about 30 mutants passed their narrowed tests, and each was run against all selected tests (about 47.5 s per run). None of those runs detected anything. With `--no-recheck-survivors` the second run would take about 2,900 s, or 16 s per mutant (computed from the run, not measured), and its survivors would be marked as not run against all tests.
- In these runs, starting the test host was not where the time went. In the first run the tool could not start this app's host itself; from the second run on it could, and a recheck went from 54 s to 47.6 s. The tests take about 44 s of that.
- Mutants that crash the test process or never end are a large part of these files, and each costs a process and a wait. In the fourth run a mutant that crashes the app cost 17 to 20 s (up to 149 s before), and a mutant whose test never ends was stopped twice after 46 s each (220 s before).

Measured again with 0.15.0, on 33 mutants of the app, one run of each setting at a time when the Mac had little else to do (whole runs, build and baselines included):

| Version | Options | Whole run |
|---|---|---:|
| 0.13.0 | `--select-tests reach --shared-process` | 1,162 s |
| 0.15.0 | `--select-tests reach --shared-process` | 1,147 s |
| 0.15.0 | `--select-tests reach --shared-process --confirm-kills restore` | 984 s |

With `--confirm-kills restore`, 9 of the 12 runs without mutants after a detection were replaced by putting the simulator back; the other 3 were run as with `auto`. The four runs of this comparison gave the same verdicts: 28 Killed and 5 Crash.

For comparison, the conditions under which the same app was fast: on two files whose mutants are reached by about 25 tests, an earlier development version took 7.8 s per mutant with one process per mutant and 2.1 s with `--shared-process`. The difference to 22 s is not the tool's version. It is the selection (every run of "the tests" is about fifty times longer), the survivors (each one a run of all selected tests), and the share of mutants that crash or hang.

### What the runs without mutants cost

`--confirm-kills` (default `auto`; [usage.md](usage.md#failures-caused-by-state-left-behind)) runs tests without mutants, so that state left behind by one run is not counted as a detection of the next mutant. The numbers in this section were measured with an earlier development version.

- One process per mutant: after a run that did not pass, one more launch of the test host before the next mutant. On the fixture, where nothing is narrowed and the tests take 0.2 s, that was 333 runs and 1,762 s of 4,134 s (5.3 s each: the launch). On the load fixture with narrowed tests it was 25 runs and 266 s of 589 s.
- `--shared-process`: the checks are runs of the tests inside the process. Separate processes are needed only before a run under `xcodebuild`: 17 runs and 56 s of 528 s on the fixture, 9 runs and 178 s of 494 s on the load fixture.

If your run is long and most mutants are detected, this is one more reason for `--shared-process`. When these runs take 30% or more of the mutant phase of a run with one process per mutant, the run says so at the end. The line names `--shared-process` only where it can be used: on Linux, which has no Xcode `xctest` agent, it says that shared processes are not available there, and after `--shared-process` was given but could not be used, it points to the warning `sharedProcessUnavailable`. On the app, one file with 33 mutants, all detected, needed 37 such runs, 47% of the mutant phase. They cannot be left out without the protection: the run after a failing run is what shows that the next mutant's failure is its own. `--confirm-kills none` removes these runs and, with them, the protection.

### What the recheck of survivors costs

With `--select-tests reach`, a mutant that passes the tests that reach it is run once more against all selected tests before it is reported as Survived. [usage.md](usage.md#selecting-tests) says why: a test that does not run the mutated code can still read what another test left in the process.

The cost is one run of all selected tests per mutant that passes its narrowed tests. A mutant that its narrowed tests kill costs nothing extra.

| Load fixture (31 s for one run of the selection), 75 mutants, 12 of which survive | Mutant phase | The 12 runs against all tests |
|---|---:|---:|
| `--select-tests reach --shared-process` (with the recheck, as by default) | 954 s | about 38 s each, in processes that the tool starts |
| `--select-tests reach --shared-process --no-recheck-survivors` | 495 s | n/a |
| `--select-tests reach`, one process per mutant, on the variant in which two suites reach every mutant | 1,608 s | about 42 s each, under `xcodebuild`, plus one run of all tests without mutants before the first |
| The same with `--no-recheck-survivors` | 1,066 s | n/a |

The verdicts are the same with and without the recheck: this fixture has no test that reads what another left behind. The table has the times of the final check. Three earlier runs of the first row took 946 s, 946 s and 995 s; in the last of them one recheck got no result from the process that the tool had started and was repeated under `xcodebuild`.

Three things keep the cost at one run per survivor:

- With `--shared-process` a survivor needs a run in a new process anyway. That run is made against all selected tests instead of the narrowed ones, so there is one run, not two. It stops at the first failing test.
- The rechecks are made after everything else, one after the other. Under `xcodebuild`, a run of all tests has to follow a passing run of all tests without mutants. Rechecks that pass keep that state, so one such run serves them all.
- The remaining time in the progress lines counts the rechecks that are waiting.

Two shortcuts were not taken. The tests are not reordered so that a recheck fails sooner, because the order decides what a test can read from an earlier one. And several survivors are not switched on in one run, because one mutant can hide another.

What this means for a run: where the tests are good, survivors are few and the recheck is a small part. In code with many survivors (weak tests, or many equivalent mutants) it is the larger part, and the time of a run is roughly *survivors × one run of all tests*. `--no-recheck-survivors` trades that for results that say "not run against all tests".

### Timeouts

A mutant that turns a loop endless costs its whole timeout.

- For a run of all selected tests, the timeout is three times the baseline plus 30 s (161 s on the load fixture).
- For narrowed tests, it is taken from the time those tests took in the baseline: 50 s under `xcodebuild` and 22 s in a shared process on the load fixture ([usage.md](usage.md#timeouts)).

A run under `xcodebuild` has further limits ([usage.md](usage.md#timeouts)):

- A limit until the first test starts. A mutant that hangs the start of the host app is not waited for as long as a run of every test may take.
- A limit from the first test on, so that the unused allowance for starting is not added to the time of the tests. On the fixture a mutant that never ends took 47 s under `xcodebuild` before and 36 to 38 s with these limits.
- A stop at the first crash of the host. `xcodebuild` restarts a host that crashed and goes on with the next test, as often as the host crashes. With many tests in the selection that is a long row of launches for a result that is known after the first.
- A limit for one test. The run is stopped when no test or suite has started or ended for longer than the longest such time of the baseline × factor + constant. Such a run is repeated once before it is a Timeout, so the limit is used only where two such waits are shorter than the limit of the whole run (in practice, for a long selection).

### 6. Several destinations at once: `--workers`

`--workers 2` on a simulator makes the tool create a second simulator like yours, boot it, use it and delete it. Or repeat `--destination` to use simulators that you prepared.

The speed of `--workers` was last measured with an earlier development version. With 0.13.0 the fixture check passed with `--shared-process --workers 2` (414 s against 536 s with one worker), but the table below was not repeated.

| 88 mutants of two fixture files (an earlier development version) | Mutant phase | Speed-up | Whole run (incl. creating simulators) |
|---|---:|---:|---:|
| One process per mutant, 1 worker | 462 s | n/a | 480 s |
| 2 workers | 197 s | 2.3× | 238 s |
| 3 workers | 151 s | 3.1× | 229 s |
| `--shared-process`, 1 worker | 104 s | 4.4× | 122 s |
| `--shared-process`, 2 workers | 64 s | 7.2× | 102 s |
| `--shared-process`, 3 workers | 68 s | 6.8× | 145 s |

What the table says about choosing a number:

- Each extra simulator costs about 25 s to create and boot, and about 20 s for its first test run, which installs the app. Under roughly 50 runs that need a separate process, a second worker gives little. A third gave nothing on runs of this size.
- The default is the number of `--destination` options (1 with one); the tool never adds workers by itself. Use 2 for a long run. Use 3 only when well over a hundred mutants need a separate process.
- More than 3 workers were not measured. Memory per simulator was not measured either.
- On a shared machine, pass simulators that you reserved with repeated `--destination` rather than letting the tool create some.
- Count one simulator per four cores and eight GB of memory. With more workers than that, `run` gives the warning `workersAboveMachine`; the verdicts are the same, but the workers' runs slow each other down, and the run can take longer than with fewer. See [two workers on a small machine](#two-workers-on-a-small-machine) below.
- A Timeout is run again alone at the end, with one worker as with several, because a busy machine makes slow mutants look like hangs. Mutants that really loop forever therefore cost two timeouts.

#### Two workers on a small machine

On 2026-12-17, a development version of 0.21.0 ran the Transit benchmark app of [litmus](https://github.com/g-cqd/litmus/tree/a1c06941cbf8302f83bf788aaf3ddc828f1ee947/bench/Transit) (135 mutants, 34 tests in four unit-test targets) with `--select-tests reach --shared-process --time-limit 36m`, with one and two workers, on an iPhone 17 simulator with iOS 26.5 and Xcode 26.6:

| | GitHub `macos-26` runner (3 cores, 7 GB), 1 worker | the same, 2 workers | Mac with 12 cores and 48 GB, 1 worker | the same, 2 workers |
|---|---:|---:|---:|---:|
| Baseline | 49.5 s | 42.5 s | 4.5 s | 4.5 s |
| Creating and booting the second simulator | n/a | about 5.5 min | n/a | a few seconds |
| The second worker's run without mutants | n/a | 276 s | n/a | 10.7 s |
| A mutant run alone under `xcodebuild` (worker-seconds) | 22.8 s | 71.9 s | 6.0 s | 8.5 s |
| Mutants with a verdict | 114 of 134 (time limit) | 73 of 134 (time limit) | 134 | 134 |
| Whole run | 37 min | 37 min | 424 s | 365 s |

- On the Mac, two workers finished sooner, and all 135 verdicts were the same as with one.
- On the runner, each of two simulators ran about three times slower than one simulator alone, so two workers finished fewer mutants in the same time. Where both runs gave a verdict (74 mutants), it was the same.
- Both machines lost five shared processes, with one worker and with two, to the same four mutants: one that crashes the host and three that loop forever. They are Crash and Timeout in every run.
- On a standard GitHub macOS runner, use one worker. To run more mutants at once there, split the run into jobs with `--shard` ([ci.md](ci.md)).

### 7. Reuse the work directory

The work directory (`~/Library/Caches/xcmutate/…`, or `--work-dir`) keeps DerivedData between runs. Do not delete it between runs of the same repository. On the app, `build-for-testing` took 233 to 280 s from an empty DerivedData and 44 to 56 s afterwards. The default directory is shared by the worktrees of a repository, so a run in a new worktree builds on what a run in another left: on the fixture app (`Fixtures/SampleApp`), the build of a run in a second worktree took 3 s in the shared directory and 7 s in a new one. `--package-cache <dir>` saves fetching Swift packages into a new work directory. On a hosted CI runner the work directory does not stay; [ci.md](ci.md#the-build-on-a-hosted-runner) shows how to cache it so that the build stays incremental. A run removes default directories that were not used for 14 days, and `xcmutate clean` removes them when you are done with a repository.

### 8. Do not repeat what was settled: `--reuse`

When you run again after writing tests, most mutants are the ones that were killed last time. With `--reuse`, a mutant that an earlier run killed is not run again while no file outside the tests has changed and a test that killed it is unchanged ([usage.md](usage.md#reusing-results)).

On LogicKit, after adding a test file, 18 of the 20 killed mutants were taken over and only the 5 that had survived were run. After any change to product code, nothing is taken over, so the option does not help while you are still changing the code under test. Without `--shared-process` each mutant taken over saves a launch (2 to 8 s); with it, about 0.2 s.

## What you can change in the project

### Tests without a host app

A test bundle that is injected into an app needs the app installed and launched every time. A test bundle without a host (a Swift package's tests, or a framework's tests with *Host Application: None*) does not:

| One mutant, one process | App-hosted (fixture) | No host app (LogicKit) |
|---|---:|---:|
| iOS simulator | 5.2 s | 2.0 s |
| macOS | n/a | 2.2 s |

Logic that lives in a package or a framework, with its own test target, costs less than half per mutant. With `--shared-process` it came to under 0.1 s per mutant on macOS, survivors included, because a new process without a host app starts in a tenth of a second. If the code does not need iOS, `--destination 'platform=macOS'` also saves you the simulator. Run the package directly:

```bash
xcmutate run --since origin/main --package Packages/Core --scheme Core --destination 'platform=macOS' --shared-process
```

It also keeps the selection short: a package's own tests instead of all the tests of the app.

### A test plan for mutation runs

- One configuration, or pass `--only-test-configuration` (item 4).
- No UI test target in the plan or scheme that you give to the tool. It is built every time even when it is not run.

### Tests that can run twice in one process

`--shared-process` begins by running your tests twice in one process. Tests that leave something behind that makes the second run fail (a singleton that must not be configured twice, a file that must not exist yet) rule the option out. Tests that clean up after themselves also keep the runs without mutants (`stateLeak`) quiet.

### Tests that do not hand state to each other

`--select-tests reach` narrows on the assumption that a test which does not run the mutated code is not affected by the mutant. A singleton that one suite configures and another reads breaks that ([usage.md](usage.md#selecting-tests)). The tool does not rely on the assumption for Survived: it runs every survivor of narrowed tests against all selected tests. So such tests make a run slower but do not make its results wrong. With `--no-recheck-survivors` they can make a Survived wrong.

### Code that runs once per process

A mutant in a `static let` initializer, in a lazily built cache, or in app start-up code is evaluated once per process. It always needs a separate process and every test (21 of 377 mutants on the fixture). There is nothing to fix in such code. It is the reason why a few mutants stay slow, and with a long test run they make up the end of a run.

### A host app that draws its screen

An app-hosted test target runs inside the app. The app draws its first screen the first time the main run loop turns after launch, and in a shared process that happens during the first run of the tests: the tool's driver turns the run loop while Swift Testing tests run (an XCTest test that waits for an expectation may turn it as well; that was not measured). If the screen calls the code under test (a SwiftUI view that shows a price computed by the mutated function), the first run without mutants at the start of a shared process evaluates those switches once more than the second run does. The tool cannot tell that from a value that is computed once per process and then stored, so it runs those mutants alone against all selected tests, as in [code that runs once per process](#code-that-runs-once-per-process). A run that has such mutants ends with a `moreInFirstRun` warning that names them ([reports.md](reports.md#warnings)).

Unit tests rarely need the screen. A root view that shows nothing while tests run removes the first rendering from the tests:

```swift
@main struct ShopApp: App {
    var body: some Scene {
        WindowGroup {
            if NSClassFromString("XCTestCase") != nil { EmptyView() } else { ContentView() }
        }
    }
}
```

`XCTestCase` is loaded into the app when `xcodebuild` runs the tests and when the tool starts the app itself. Keep the screen for tests that inspect it.

On a small SwiftUI app with five mutants, three in functions that the root view calls and two in a `static let`, the counts of the two runs without mutants were 3 and 2 for each of the first three switches (2 by the tests, 1 by the first rendering), and 4 and 0 for the two in the `static let`. With the root view, all five mutants were run alone; with the root view above, the three were judged in the shared process and only the two in the `static let` were run alone. The verdicts were the same (3 Killed, 2 Survived). On an app from another benchmark with 34 tests and three mutants on GitHub's runners (a single run each, on different machines), the mutant phase took 164 s with its root view and 73 s with `EmptyView`, with the same verdicts.

### Code that exists for the tests

Helpers that only the tests call (`resetForTesting()`) produce mutants that cost time and say nothing. `excludeDeclarations` in `xcmutate.yml` leaves them out by name ([configuration.md](configuration.md#xcmutateyml)).

## What does not help

Measured and found to make no difference, so that you do not have to try:

| Tried | Result |
|---|---|
| Removing the performance-checker variables and libraries from the `.xctestrun` file; `-enableCodeCoverage NO`; `-test-timeouts-enabled NO` | 5.0 s per invocation in every variant. `xcodebuild` refuses to run a test target without the Main Thread Checker library in its testing environment |
| Several mutants in one `xcodebuild` invocation as test-plan configurations | 12 to 22% saved; each configuration still launches the host |
| `-only-testing` on `build-for-testing`, to build fewer targets | The UI test runner is built all the same |
| Fewer switches, to compile faster | The fixture with all 330 switches embedded builds in the same time as without (8 s and 9 s) |
| Keeping file modification times so that an unchanged instrumented file is not recompiled | It is recompiled all the same; on a large app a build with nothing changed still took about half a minute |
| `--select-tests reach` without `--shared-process`, for mutants that one test reaches | Not narrowed: one baseline cannot tell them from code that runs once per process. On the load fixture, where one test reaches every mutant, each mutant then costs a run of all tests and a run of all tests without mutants |
| More workers for `swift test --parallel` on macOS (`--num-workers`) | 1,066 XCTest tests of SwiftFormat on a 3-core GitHub runner: 416 s with 3 workers, 387 s with 6, 502 s with 12; 30 s in one process, which `--runner swiftpm` uses on macOS |

## `--select-tests impact` on iOS apps

`scripts/verify-ios-impact.sh` (run on GitHub by `.github/workflows/verify-ios-impact.yml`) checks `--select-tests impact` on three iOS apps: the fixture app (`Fixtures/SampleApp`, without its UI tests) and two apps of the test repository (App and Bench, the app of the Muter benchmark). For each app it writes a map with a nightly-style run (`--select-tests reach --shared-process`), commits a change that keeps the behavior (an integer boundary written another way), and runs the changed lines twice: against all tests, and with `--select-tests impact`. It fails when impact falls back to the whole selection, does not narrow the tests of the baseline, chooses other suites than the map has for the changed file, or gives a verdict that differs from the run of all tests for any stable key. In App, the script takes the cart out of the code that runs at launch and adds a suite that does not run it; otherwise every suite runs the file and there is nothing to narrow.

[One run on GitHub](https://github.com/RyoHirota68/xcmutate/actions/runs/49436898789) (`macos-26` arm64 runner, one simulator for all runs, each run with a new work directory):

| App | Mutants (same verdict with impact) | Tests in the baseline, all → impact | Time of the run, all → impact | Map |
|---|---|---|---|---|
| Fixture app | 1 of 1 | 109 → 7 | 150 s → 120 s | 1,162 bytes, 2 files, 20 suites |
| App | 2 of 2 | 3 → 2 | 84 s → 95 s | 265 bytes, 1 file, 2 suites |
| Bench | 8 of 8 | 30 → 5 | 171 s → 164 s | 703 bytes, 6 files, 5 suites |

The times are of one pair of runs per app, made in a fixed order, and include the build, which took most of each run. An earlier run of the same check (App and Bench only) gave 113 s → 161 s for App and 202 s → 168 s for Bench, so differences of this size are within what two runs of the same mode vary. On these apps, the shorter baseline did not shorten the run by a measurable amount. The saving grows with the time of the tests that impact leaves out, which these apps do not have. The maps are small, and reading one is not a measurable part of the run; how large the map of a large app is, and how long it takes to read, has not been measured. In the fixture app, `FeatureA/Validator.swift` and its namesake in SampleKit (`FeatureB/Validator.swift`) have separate entries under their own paths.
