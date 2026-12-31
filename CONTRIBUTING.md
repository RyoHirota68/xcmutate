# Contributing

Thank you for looking into xcmutate. The first section says which contributions fit the project. The rest explains how to build the tool, how its checks are organized and what a change is expected to come with.

## What to contribute, and how

The project is maintained by one person in spare time. A reply to an issue or a pull request can take a week or two, and no deadline is promised. The maintainer merges and releases; releases have no fixed schedule.

Welcome without asking first:

- bug fixes, and reports of bugs that can be reproduced;
- corrections to the documentation;
- more verification: a fixture case, a regression package, a check script.

Welcome, but open an issue before you write code:

- a new option, a new mutation operator, or a new report format. The tool already has many options, so each new one needs a problem that the existing ones do not solve;
- running tests with something other than `xcodebuild` (`swift test`, another build system). This would be a good addition. The checks behind each verdict rely on what `xcodebuild` reports, so the design has to say how they are kept.

Not accepted:

- a change that weakens the checks behind a verdict, that is, a path on which a mutant is reported as Killed or Survived without the evidence that [docs/verification.md](docs/verification.md#what-each-verdict-needs) lists. If you want this as an option that is off by default, open an issue first;
- support for languages other than Swift.

Every pull request must say which checks were run and show their result lines. [What to run for which change](#what-to-run-for-which-change) lists them, and the pull-request template asks for them. The long checks do not run in CI, so this is the only record. A pull request without results is sent back.

You may use AI tools to write a contribution. The same two conditions apply as for any other: you can explain what the change does, and you ran the checks yourself and pasted the results. What decides is whether the results are there.

No DCO sign-off and no CLA are needed. By contributing you agree that your contribution is licensed under the [MIT License](LICENSE).

Everyone taking part is expected to follow the [code of conduct](CODE_OF_CONDUCT.md). To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Get the source with git

```bash
git clone https://github.com/RyoHirota68/xcmutate.git
```

**Clone the repository; do not work from a downloaded source archive (zip).** The tool works on git repositories, and several check scripts run it on fixtures inside this one. Outside a git repository they fail: `scripts/verify-regressions.sh`, for example, ends every one of its runs with exit code 64.

## Environment

| | Verified with |
|---|---|
| macOS | 27.0, Apple silicon |
| Xcode | 27.2 (Swift 6.4.2). `Package.swift` needs Swift tools 6.3; building and the unit tests were also checked with Xcode 26.6 |
| For the fixture | An iOS simulator (iPhone 16, iOS 27.2 was used) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`, or set `XCODEGEN` to its path) |
| For the Muter check | Network access to GitHub; optionally an iOS simulator |

## Build and unit tests

```bash
swift build
swift test
```

`swift test` takes a minute or two and needs no simulator. Its output contains lines such as `xcmutate: state left behind: …`. Tests write them on purpose, and they are not failures; the last line says whether the tests passed.

Five kinds of tests deserve a note:

- `ExecutionOracleTests` compile and run small programs with `xcrun swiftc`. For each mutant they check that switching it on gives the same output as rewriting the source naively for that one mutant, and that with all mutants off the output equals the original's. Add a case here when you change how switches are embedded or nested. The rewritten programs are compiled and run up to four at a time, one fewer than the processors; `XCMUTATE_TEST_ORACLE_COMPILES=1 swift test --filter ExecutionOracleTests` runs them one after the other, for comparison. `MuterBugShapesTests`, the client test of `InlinableBodiesTests` and the test of the SDKs' locks in `PortableHelperTests` compile their programs the same way and with the same number, through `concurrently` in `Tests/MutatorCoreTests/TestSupport.swift`; the tests of the limits inside a run start their `/bin/sh` processes side by side. None of them keeps a result between tests: in `--shared-process` the same tests run again for each mutant.
- `FixtureExpectationTests` generate mutants for the fixture's sources and compare them with `Fixtures/SampleApp/expected.json` (which mutants exist, which candidates are ignored and why). They do not run the fixture's tests.
- Verdict rules are tested as tables against the pure function `Judgement.classify`.
- `StableKeyPinTests` compare the stable keys of a small source with literal keys that the 0.23.0 release wrote for it, and check that a stored key still selects and accepts the mutant it named, and that a changed mutation inherits no acceptance. (Identical declarations, such as the two branches of an `#if`, are told apart only by order: when the first changes, the second takes its old key, and with it the acceptance of the same edit. A test records this.) When they fail, find the change that moved the key and undo it; do not copy the new keys into the table. Only a pull request that raises `MutantKeyScheme.version` on purpose removes the table; a release of the new scheme then gives the keys for a new one, made the same way (the comment at the top of the suite has the steps).
- The tests of the repository's scripts (Python and shell under `scripts/`, the GitHub Action's steps) are in the test target `ScriptTests` (`Tests/ScriptTests`), which depends on none of the tool's modules, so that they cannot run the tool's code: they give the scripts stand-ins for the tool (`XCMUTATE_BIN`, a fake `gh` or `xcrun`). `scripts/self-mutation.sh` leaves the target out for that reason. A test that needs the tool's code or its built executable belongs in `MutatorCoreTests`. What a command line may say (the options of a command and its `validate()` in `Sources/xcmutate`) is tested in the test target `CommandTests`, which imports the executable's module and parses command lines in the test process, so that self-mutation reaches that code; `CommandLineTests` runs the built executable for what only a whole run shows, and self-mutation leaves it out (#438).

## The fixture: `Fixtures/SampleApp`

An iOS app project made of small cases, each written to produce a known result.

- `SampleApp/` is the app (SwiftUI and UIKit; default actor isolation `MainActor`, Swift 6, `InternalImportsByDefault`, warnings as errors), `LegacyKit/` a Swift 5 framework, `Packages/SampleKit` a local package, `SampleAppTests/` unit tests hosted by the app (XCTest and Swift Testing), `SampleAppUITests/` a UI test target that must stay out of mutant runs.
- `SampleAppUnitATests/` and `SampleAppUnitBTests/` are two more unit-test targets, run by the scheme `SampleAppUnits` through the test plan `Units.xctestplan`, which has two configurations (Japanese and English). They cover `SampleApp/Units/UnitCases.swift` and exist for `--shared-process` with several targets and configurations. The scheme `SampleAppUnitOrder` runs the same two targets through test plans of one configuration, `UnitOrder.xctestplan` and `UnitOrderReversed.xctestplan` (the targets in the other order), for `SampleApp/Units/UnitOrderCases.swift`: values computed once and cached, which a shared process sends back to run alone against all tests, one target after another (`scripts/verify-fixture-unit-order.sh`). It also runs `SampleApp/Units/UnitFirstCases.swift` with `--select-tests reach`, whose tests run only with `TEST_RUNNER_XCMUTATE_UNIT_FIRST=1`: the suite that detects the mutants is in the second target after a slow suite of the first, so later mutants of the declaration run that suite first, in a process of its own target.
- `SampleApp.xcodeproj` is not committed; `project.yml` generates it.
- Japanese text in the fixture is intentional. Comments, strings and test names in Japanese are there to check byte positions with multi-byte characters and display names of tests. Do not translate them. The `note` fields of `expected.json` are also in Japanese.

### The full check

```bash
scripts/verify-fixture.sh <SIMULATOR-UDID>                         # one process per mutant (the script adds --shared-process off); about 70 minutes
scripts/verify-fixture.sh <SIMULATOR-UDID> --shared-process        # about 9 minutes; the verdicts must be the same
scripts/verify-fixture.sh <SIMULATOR-UDID> --shared-process auto   # the tool's default
scripts/verify-fixture.sh <SIMULATOR-UDID> --select-tests reach    # the same with test selection by reach
scripts/verify-fixture-units.sh <SIMULATOR-UDID> [--shared-process]  # two test-plan configurations, two unit-test targets
scripts/verify-fixture-unit-order.sh <SIMULATOR-UDID>              # two unit-test targets of one configuration, both orders: six runs
```

It runs every mutant with `xcmutate run` and compares each result with `expected.json`, together with the number of builds, the excluded files and the kinds of warnings. Every expectation must match, and no result may lack an expectation (the units script checks the `unitsExpected` fields). The scripts pass `--shared-process off` unless their arguments name a `--shared-process` option (or `--launch-directly`), so that their expectations stay those of one process per mutant. After a run with `--shared-process`, compare its report with that of one process per mutant using `scripts/compare-reports.py`: every verdict must be the same. You provide the simulator; `run` boots it if it is shut down and shuts it down again at the end. Booting it first (`xcrun simctl boot <UDID>`) keeps it running between runs. Everything it produces stays under `.build/`.

A simulator of its own keeps a check away from simulators that other work uses. `scripts/temp-simulator.sh` makes one and removes it again:

```bash
udid="$(scripts/temp-simulator.sh create)"   # newest iOS runtime, an iPhone, booted, the fixture app's permissions granted
scripts/verify-fixture.sh "$udid" --select-tests reach --shared-process
scripts/temp-simulator.sh delete "$udid"
```

Its simulators are named `xcmutate-tmp-<label>-<random>` (the label defaults to the checkout's directory), and `delete` refuses any other simulator. `scripts/temp-simulator.sh list` shows them; `scripts/temp-simulator.sh delete-mine` deletes those that the checkout created and left behind (not while a check of the checkout still runs on one).

When several checks run on one Mac at the same time, each boot of a new simulator adds to the load of the others. `scripts/temp-simulator.sh` also keeps a pool of booted simulators that checks borrow and give back. It is off until `scripts/temp-simulator.sh pool start`; then `scripts/run-checks.py` and the scripts that used to create a simulator (`verify-crash-cleanup.sh`, `verify-direct-workers.sh`, `verify-ios-impact.sh`) borrow one, and without the pool they create and delete their own as before:

```bash
scripts/temp-simulator.sh pool start     # turn the pool on (simulators are made when first needed)
# In one shell (an agent: in one command): lend one from the pool (or create one when the pool is off), check, give it back
udid="$(scripts/temp-simulator.sh get --pid $$)" && {
  scripts/verify-fixture.sh "$udid" --select-tests reach --shared-process; result=$?
  scripts/temp-simulator.sh put "$udid"  # reset it and give it back, or delete it when it is not the pool's
  (exit $result)                         # the check's status
}
scripts/temp-simulator.sh pool           # the pool's simulators and who holds them
scripts/temp-simulator.sh drain          # delete the simulators no one holds; the pool is off once empty
```

The pool holds up to `XCMUTATE_SIM_POOL_SIZE` simulators (default 4, as many as `scripts/heavy-slot.py` has slots), named `xcmutate-tmp-pool-<random>`; when all are lent, `get` waits. A lent simulator belongs to a process (the caller, or `--pid`). When that process ends without giving it back, and no process has its UDID in its command line any more (a check that outlived its shell), the next borrower gets it after a reset. So `get`, the check and `put` run in one shell: a shell that ends after `get` gives the simulator away, and `put` from another process is refused while the simulator's holder runs. Giving one back resets it without a reboot: the apps installed since the pool created it are uninstalled with their data, and the privacy settings, the keychain and the pasteboard are reset. `put --erase` erases it instead. `scripts/simulator-pool.py` describes the rest.

Smaller steps, useful while working:

```bash
scripts/build-fixture.sh                 # build-for-testing of the original sources
scripts/build-fixture.sh --instrumented  # the same with all mutants embedded (into .build/fixture-instrumented)
```

### Adding a case

1. Add the code to a file under `Fixtures/SampleApp/SampleApp/` (or `LegacyKit/`, `Packages/SampleKit`) and mark the line with a trailing comment `// @case <marker>`. Markers are short and unique (`EB1`, `N3-sorted`).
2. Add or adjust tests in `SampleAppTests/` so that the result you intend (Killed, Survived, NotReached …) follows.
3. Add the expectation to `expected.json` under `cases`: an entry with `id`, `title`, `file` and `mutants`. Each element of `mutants` names the `marker` of the line, the `operator`, the `original` text, when needed the `occurrence` (order among mutants of the same operator on the line, starting at 1), and `expected` (`Killed`, `Survived`, `Timeout`, `NotReached`, `Ignored` with its reason, `CompileError`; `killKind: crash` for a crash). Look at a neighboring case for the exact shape. Add a `note` when the reason for an outcome is not obvious.
4. Run `swift test` (the generation side) and then the full check.

Write the intended outcome first and then run. If the run disagrees, find out why before changing the expectation; recording whatever came out defeats the purpose.

## Checking against Muter's verification code

```bash
scripts/verify-muter-fixtures.sh [<SIMULATOR-UDID>]
```

This fetches Muter at a fixed commit into `.build/external/muter` (nothing of it is committed here), runs its mutation examples and sample projects through xcmutate, and compares with Muter's unit-test expectations and regression snapshots. The macOS projects need no simulator; the iOS sample runs only when a UDID is given. A summary is written to `.build/muter-reports/summary.txt`. [docs/verification.md](docs/verification.md#muters-verification-data) says what to expect.

To time xcmutate and Muter on the same iOS app, boot a simulator and run `scripts/benchmark-muter.sh <SIMULATOR-UDID> <output-dir>`. It builds Muter 17 and downloads a released xcmutate into `<output-dir>/tools`, and takes about two hours with three rounds. [docs/comparison.md](docs/comparison.md#raw-reports-and-how-to-run-it-again) has the published results and their raw reports.

To time xcmutate alone on the iOS app of `Fixtures/Benchmark` (a cold run, an unchanged repeat and a repeat after a test gets its missing assertion, for the matched edits and for a pull request), boot a simulator and run `scripts/benchmark-xcmutate.sh <SIMULATOR-UDID> <output-dir> --rounds 3`. It needs XcodeGen, builds this checkout unless `XCMUTATE_BIN` names a binary, and fails when a run fails or an edit or a verdict differs from `Fixtures/Benchmark/expected.json`. Run it in a slot of `scripts/heavy-slot.py`. [docs/comparison.md](docs/comparison.md#swift-mutation-testing) has the results.

## Checking `--reuse`

```bash
scripts/verify-reuse.sh [<SIMULATOR-UDID>]
```

On a copy of `Fixtures/LogicKit` (and of `Fixtures/SampleApp` when a simulator is given) it runs four states with and without `--reuse` and compares the verdicts: nothing changed, a test file added, a test file changed, product code changed. Then, on a copy of `Fixtures/LogicKit` whose test takes its input from a helper declared in another file with tests, it changes only that helper, so that a mutant the test killed survives. It also checks how many results were taken over in each.

`scripts/verify-reuse.sh --two-states` runs instead an experiment ([#303](https://github.com/RyoHirota68/xcmutate/issues/303)): whether a work directory that kept the latest results of two states would help when switching between branches. The tool keeps one store, which a run in another state replaces. `scripts/reuse-two-states.py` emulates the two-entry store outside the tool: before each run it puts the archived store of the same state (tool version, product and support state, options) in the work directory, and the tool decides every mutant as usual. On a copy of `Fixtures/LogicKit`, each step of A, B, back to A and B, a removed killing test, an unreadable archived store, a changed helper, changed options (where the tool itself must refuse a store of the same state made with the earlier options), an unseen state C and an evicted state runs without `--reuse`, with the single store and with the two-entry store; every verdict must equal the one without `--reuse`. The table (`.build/reuse-check/reports/two-states.md`) has the results taken over, the mutants executed, build and mutant time, the lookup and the stored bytes.

## Regressions found by reviews

```bash
scripts/verify-regressions.sh StateLeak  # one fixture, while you work on it; macOS only, no simulator
scripts/verify-regressions.sh            # all of them: an hour or more on a busy Mac
scripts/verify-regressions.sh --first "$(scripts/checks-for-change.py --regression-first)"   # all, likely failures first
```

`--first` changes only the order: the fixtures that the change most likely breaks run first, then every other fixture, each once with all its modes, and a failure does not stop the run. `scripts/checks-for-change.py` shows that order, with a reason for each fixture, under the regressions it lists; for verdict logic, the fixtures, their expectations and paths of no known area it keeps the default order. The run ends with the time of its first failure and the failures outside the first group, and leaves one line per run in `.build/regression/results.tsv`. [docs/development/regression-order.md](docs/development/regression-order.md) has the areas, how they were measured and what the measurements show. Whether the regressions are needed, and that all of them pass before the merge and the release, do not change.

Runs from two clones or worktrees may go on at the same time. Files that a fixture's tests share between their test processes (a lock, a file left behind on purpose) go to a folder that each run of the script makes for itself and hands to the tests as `TEST_RUNNER_XCMUTATE_REGRESSION_TMPDIR`, so two runs do not meet there. Their work directories and reports are under `.build/regression` of each clone.

The workflow `.github/workflows/regressions.yml` runs them all on GitHub's macOS runners, started by hand: `gh workflow run regressions.yml --ref <branch>`. The tool is built once, then the fixtures run one after another in batches, by default two, each on one runner: `scripts/regression-batches.py` spreads the directories of `Fixtures/Regression` over them by each fixture's measured minutes, longest first, and the job `plan` prints the batches. A batch runs all its fixtures also after one failed. The job `regressions` passes only when every fixture passed exactly once; a fixture without a result (its batch was cancelled or timed out) fails it. The input `batches` (1 to 14) uses more runners, and `fixture` runs one fixture alone, to look into it: its batch's job says whether the fixture passed, and the job `regressions` is skipped, since such a run is not the check of all fixtures (`scripts/verify-pr.py` and `scripts/release-readiness.py` do not count it). The workflow does not run for pull requests or pushes and is not a required check, because macOS runners are scarce. When it runs is in [From a branch to `main`](#from-a-branch-to-main) (step 5) and [docs/development/releasing.md](docs/development/releasing.md). For a pull request from a fork, a maintainer fetches its head (`git fetch origin pull/<number>/head`, then `sha="$(git rev-parse FETCH_HEAD)"`), reads exactly that commit's change (`git diff origin/main..."$sha"`: the run executes it with this repository's permissions), pushes that commit to a branch of this repository (`git push origin "$sha":refs/heads/regressions/pr-<number>`), runs `gh workflow run regressions.yml --ref regressions/pr-<number>`, and deletes the branch afterwards. Never when the change touches `.github/` or `scripts/regression-batches.py`: the run would use its version of the workflow, or of the script that decides the job `regressions`. A new fixture gets a place in a batch by itself, with a fallback of minutes until its measured minutes go into `MINUTES` of `scripts/regression-batches.py` ([docs/development/regression-batches.md](docs/development/regression-batches.md) says how they are measured from recent runs with `scripts/regression-minutes.py` and when new ones are adopted); its runs go into `scripts/verify-regressions.sh`, which fails for a fixture that has none.

`Fixtures/Regression` holds small Swift packages that reproduce wrong results found by reviews and adversarial tests of the tool ([docs/verification.md](docs/verification.md#reproductions-of-the-wrong-results-that-were-found)): a file that one mutant's run leaves behind (`StateLeak`), a singleton that a mutant no longer empties and workers that collide on one Mac (`SharedState`), code that was dropped from the run or stopped it (`Shapes`), a mutant that only a test of another suite detects (`StateAcrossSuites`), and a suite that passes only after another suite has run (`DependentSuites`). Each has an `expected.json`; the script runs them with one process per mutant, with `--shared-process` and with `--workers`, and compares. `--confirm-kills none` shows the wrong results again.

## Guards on the simulator

```bash
scripts/verify-fixture-guards.sh <SIMULATOR-UDID>     # about an hour for the seven ways of running; name one or two for less
```

It copies the fixture, adds the cases of `Fixtures/GuardCases` (mutants that crash the host in a row, a suite that needs another suite, state that hides a mutant, a loop that does not end) and compares each way of running with the expected verdicts there. Run it after changes to the order of runs, to the checks between mutants, to timeouts, and to how a run under `xcodebuild` is stopped.

## Options for CI, the action and the release archive

```bash
scripts/verify-time-limit.sh     # 15 to 20 minutes; macOS only: --time-limit, --resume after it, --max-mutants
scripts/verify-action.sh         # 2 to 5 minutes; macOS only: the steps of the GitHub Action, outside GitHub
scripts/verify-action-compare.sh # 4 to 8 minutes; macOS only: the action's test-only-pull-requests: compare
scripts/verify-action-gate.py    # seconds: the decisions of the action's fail-on-lost (swift test runs it)
scripts/verify-retry-unresolved.sh # 2 to 4 minutes; macOS only: run --retry-unresolved after a change of tests only
scripts/verify-action-scope.py   # seconds, after swift build: the files of the action's test-only-impact-map (verify-action-compare.sh runs it)
scripts/make-release.sh          # about 10 minutes: builds the universal archive and checks it; uploads nothing
```

`verify-action.sh` runs `action/*.sh` with the environment variables that a GitHub runner sets, against a small package with a pull-request-like change. It cannot check what only GitHub does (the expressions in `action.yml`, the cache and artifact actions, how annotations are shown); a change to `action.yml` therefore needs a run in a test repository. [docs/ci.md](docs/ci.md) keeps the list of what is unverified; update it when you verify something.

## A fixture with a long test run

```bash
scripts/make-load-fixture.sh <dir outside the repository> --tests 1000 --seconds 30 --twin-tests
scripts/measure-load.sh <that dir> <SIMULATOR-UDID> <label> --select-tests reach --shared-process
```

The fixture's 105 tests take a fifth of a second, which hides every cost that grows with the length of a test run: the runs without mutants between mutants, the runs at the start of a shared process, the timeout of a mutant that never ends. `make-load-fixture.sh` writes a copy of the fixture with tests that only take time (and, with host options, a test host that behaves like the ones that cannot be started without `xcodebuild`); `measure-load.sh` runs five of its files and prints where the time went. The measurements with long test runs in [docs/speed.md](docs/speed.md) were made this way. The normal checks do not use it.

## Checks on generated and public code

```bash
scripts/verify-generated-programs.sh     # about 5 minutes: 30 generated programs, all mutants off and one mutant on
scripts/verify-public-corpus.sh          # about 3 minutes after the first fetch: 4 public repositories at fixed commits
```

Neither needs a simulator or `xcodebuild`. The first compares runs: the instrumented program with all mutants off against the original, and with one mutant on against the program with that change written into the source. The second instruments about 500 files of public code (fetched into `.build/corpus`, never copied into this repository) and type-checks Alamofire and Kingfisher as whole modules after instrumentation: a shape of code that no longer compiles once it is instrumented shows up there. Run both before a release and after changing an operator or the embedding; they are too slow for every `swift test`.

## The tool on itself

```bash
scripts/run-checks.py self-mutation      # the lines this branch changed since it left origin/main; macOS only
scripts/self-mutation.sh                 # the same run without the check's judgement
scripts/self-mutation.sh Sources/MutatorCore/Flattener.swift   # a whole file: hours for some files
```

Runs the tool on its own source and lists the mutants that its own tests do not detect. Every pull request whose diff changes code of a Swift file under `Sources/` runs it on the lines that it changes: `--since` the merge base of the branch with `origin/main`, a few dozen mutants that take up to an hour, where the whole diff of a release took days. A mutant of those lines that Survived fails the check, and gets one of three answers before the merge: a test that kills it; an entry made with `xcmutate accept` in `xcmutate.accepted.json`, with the reason why no input can tell it from the original (an equivalent mutant), reviewed like code; or its stable key in the description of the pull request with the reason it is left (for example a follow-up issue that tests it), on a line such as ``- `<stable key>` Reason: tested in #400, which needs a second module``. `scripts/verify-pr.py` counts a failed local result as passed when the description explains every survivor, each on a line with its key in inline code, then `Reason:` and the reason (a line pasted from the report has no `Reason:` and explains nothing; `scripts/run-checks.py` records the keys with the result in `.build/checks/results.json`, with the commit it compared with: a run since another commit than the merge base is not the pull request's, nor is a run of `checks.yml` whose title ends with another `(since <base>)`, or that has none for a pull request into another branch than `main`); the check itself keeps failing, so that nothing is left unanswered by accident. Only a run on a Mac can be answered that way: a run of `checks.yml` that failed on the head stays failed in the plan, so run self-mutation on a Mac (in a slot of `scripts/heavy-slot.py`) when a survivor is to be explained rather than tested or accepted. The generated texts of the agent guide (`AgentGuideText.swift`, `AgentSkillText.swift`) and `ToolInfo.swift` get no self-mutation: their changed lines are literals. The check also fails when `xcmutate run` ends with another exit code than 0 (7: mutants that could not be judged); its result line counts each kind of result, and its reports are kept with the others (`.build/checks/reports/self-mutation`, in the run's artifact on GitHub). NotReached mutants are counted but do not fail it: `scripts/self-mutation.sh` leaves out the suites that run the built executable or compile programs, and code that only they reach is NotReached there. When the run finds no mutant and no code of `Sources/` changed (comments, shown text or the generated files alone), it runs on one file instead, without failing on its survivors, to show that the tool runs on its source. A run that was cut short (interrupted, a time limit, mutants not run, a sample or one shard) fails as `INCOMPLETE` whatever its exit code, and so does a report that was not made at HEAD or a run that recorded no exit status. [docs/verification.md](docs/verification.md#the-tool-on-its-own-source) has the last result. A run that was cut short is continued with `scripts/self-mutation.sh --resume`: `selection.json`, next to the reports, records the arguments, HEAD and the commit that `--since` named, and the continued run takes the same selection and work directory, with the tool's `--resume` ([docs/usage.md](docs/usage.md#interrupting-and-resuming)). The build and the baseline run again; the mutants that have a result are not run again. `SELF_MUTATION_OUT` gives another directory for the reports and the work directory, for runs in parts.

## Measuring operators on real code

```bash
scripts/operator-campaign.sh        # about 1.5 hours; macOS only, no simulator
```

It fetches public packages at fixed commits into `.build/campaign` (nothing of them is committed), runs them with every operator on, and summarizes per operator. The rule for defaults and the result of the last run are in [docs/operators.md](docs/operators.md#the-rule). When you add an operator or change what one does, run it, read the new survivors, and put the summary per operator in the pull request.

## What to run for which change

`scripts/checks-for-change.py` reads what a branch changed since it left `origin/main` and prints the checks of the rows below that apply, with the reason for each: those that CI runs anyway, those to run, those that the release runs, and those that need something outside this repository. It leans towards more checks: a file under `Sources/` is also matched by the words in the code of its changed lines (an option such as `--time-limit` shows up as `timeLimit`; words in `//` comments and in the text of help and progress lines do not count), and a file that only the general row matches is named, because the change may still belong to a narrower row. The long checks (the fixture checks, Muter, the generated programs, the public corpus, self-mutation, the load measurement) take an hour or more on a runner and are listed only for a change that can change a verdict or what a run does: the files of the row "What a run does" and of the narrower rows. Self-mutation runs on each pull request that changes code of a Swift file under `Sources/`, on the lines that it changes. Those that take hours and measure the tool as a whole rather than one change (Muter both ways, the fixture with one process per mutant, the generated programs and the public corpus) are listed under their own heading: a pull request does not run them, and the release runs them once on its commit ([below](#before-a-release)). A pull request that changes the script or the fixture of one of them runs that one. A file under `Sources/` whose diff changes only `//` comments and the text of help and progress lines gets neither a long check nor the regressions, which compare reports that hold neither: `swift test` and the short checks of the rows that apply. The text of warnings and errors counts as code, because the tool also searches it, compares it and writes it into reports; so do lines inside a multi-line literal or with a raw or regex literal, and every change of the files that write code into the project or the test host. The script's description has the details. A unit test (`ChecksForChangeTests`) fails when the script and this table disagree, so a change to the table needs the same change in the script.

`scripts/run-checks.py <names>` runs checks by those names, one after another, with one build of the tool and one simulator (`scripts/temp-simulator.sh`: borrowed from the pool when it is on, else its own), and ends with a table of results. It also writes each result, with the commit it was run on and whether the checkout had uncommitted changes, to `.build/checks/results.json`, which `scripts/verify-pr.py --local` reads; a later push makes such a result stale. For a release it also appends a fuller record of each result (the base of self-mutation and the commit that it compared with, its survivors when it failed on them alone, the tests that killed each mutant, the toolchain, whether the tool was built from the commit) to `.build/checks/results.jsonl`, which `scripts/release-readiness.py --local` reads. `scripts/run-checks.py regressions` runs `scripts/verify-regressions.sh` the same way, on a Mac only. `scripts/run-checks.py swift-test`, also on a Mac only, runs `swift build` and then `swift test` with every unit test, without building the tool first, and records the result in `.build/checks/results.json` with the number of tests (not in `results.jsonl`: the release runs `unit-tests` on GitHub). That result stands for the macOS job `unit-tests` of that commit when no hosted runner ran it. The workflow `.github/workflows/checks.yml` runs the same on a GitHub-hosted macOS runner, by hand, for a branch or commit that contains the script:

```bash
names="$(scripts/checks-for-change.py --names)"    # empty: nothing to run, do not dispatch
gh workflow run checks.yml -f ref=<pushed commit> -f checks="$names"
```

The run is titled "Checks of <ref>: <checks>". Others dispatch `checks.yml` too, and a branch may have an earlier run:
name a commit as the ref and take the run with that title and an id above the last run before the dispatch, as
[the change-to-main skill](.claude/skills/change-to-main/SKILL.md) does.

`scripts/checks-for-change.py --json` prints the same selection as data: all five groups (`ci`, `run`, `merge`,
`release`, `manual`), each check with its command and reasons, and the notes. `--names` prints only the group `run`,
so a caller that needs the regressions reads `merge` from `--json`.

`scripts/verify-pr.py <number> --head <SHA> --plan` puts the selection for a pull request next to the evidence for
its head: the required checks, `swift test` on macOS (the job `unit-tests`, or a run on a Mac given with `--local`),
each check to run, the regressions, and the checks that need a person. Each item is passed, pending, missing, stale
(evidence for another commit), not-run (no runner took the job), cancelled, failed, blocked or manual, with the next
command for what is not passed. It only reads GitHub (no comment, no workflow, no merge) and prints Markdown to paste
into the pull request, or JSON with `--json`. When the head is not `--head`, it shows no status. Run it from a
checkout of `origin/main`: the rules are those of the `checks-for-change.py` next to it, and a plan made with that
script, `changed-gates.py` or `verify-pr.py` different from the base branch's (or with the base branch's tip not fetched) is never
complete. A plan is not a pass: `scripts/merge-when-ready.py` still makes
the merge. With `--audit-body` it also compares the ticked rows of the description's "How it was checked" with that
evidence and lists placeholders, results of another commit, failed or still running checks and claims that all checks
passed ([docs/development/pr-description-audit.md](docs/development/pr-description-audit.md)); correct those rows before
asking for a review. The audit is advisory and changes nothing in the plan.

`scripts/verify-pr.py <number> --head <SHA> --run --checkout <dir>` runs what that plan lists as missing, stale or
not-run among the checks to run, and the regressions when they are missing or not-run, on this Mac: in `<dir>`, a
checkout of `<SHA>` with no uncommitted change and no untracked file, with its `scripts/run-checks.py`, one check after
another in one slot of `scripts/heavy-slot.py` that it takes before them and releases after them. Then it prints the plan
again with their results (from `<dir>/.build/checks/results.json`), and exits 3 when one of them failed. It leaves
failed and cancelled items (a passed run on the same commit would hide them), stale regressions (step 5 of
[From a branch to `main`](#from-a-branch-to-main) says when a rebase needs them again) and items that need a person,
so a plan with any of those stays incomplete. Of CI's jobs it fills in only `unit-tests`: on a Mac, when the item
"swift test on macOS" is missing, stale or not-run (no runner took the job), it runs `swift-test` in the same slot; a
valid result of the head made before the push counts, and nothing runs. A `unit-tests` that is pending, failed or was
cancelled after it started stays as it is, whatever a local run says. After the wait for the slot it reads the head
of the pull request and the checkout again, and runs nothing when either changed. It refuses a pull request from a
fork, whose code would run with the Mac's permissions, and a blocked one; it never starts a workflow, comments or
merges. With `--audit-body`, the plan it prints has the audit of the description too.

Both `--plan` and `--run` print a verification line for `swift test` on macOS: the full SHA, the local result (passed
or failed on a local Mac, with the number of tests) and the conclusion of `unit-tests` on GitHub, apart (`macosUnitTests`
in the JSON). Paste it into the description; neither command edits the pull request.

The job summary has a line of result for each check, which a pull request can quote; logs and reports are kept as an artifact for 14 days. All checks run in one job, which stops after 350 minutes; the plan job prints the minutes of each job and warns above 300, and only then is it worth dispatching again with `-f jobs=auto` (or `2` or `3`): macOS jobs of an account run at most five at a time, shared with every pull request. With `auto`, the plan job estimates the longest job of the plans with 1, 2 and 3 jobs from the usual minutes of the checks, and takes the fewest jobs whose longest one is within 15 minutes of the shortest plan whose jobs all fit in 300 minutes (the other 50 of a job's 350 are left for the checkout, the build and the simulator). It prints those estimates and the reason before a Mac is asked for, and warns when even three jobs cannot fit, for example because one check alone is estimated above 300 minutes. The 15 minutes trade a shorter run for one more runner, which other pull requests wait for and which itself often waits longer than that. `scripts/run-checks.py --plan auto <names>` shows the same plan without dispatching; `--minutes <check>=<N>` replaces a check's estimate there.

On a Mac that several people or agents share, take a slot before a long check, in the same shell that runs it: `scripts/heavy-slot.py acquire "<who and what>" && { scripts/run-checks.py <names>; r=$?; scripts/heavy-slot.py release; (exit $r); }` (the last part keeps the checks' exit status). `acquire` waits until one of the slots (`XCMUTATE_HEAVY_SLOTS`, default 4) is free and the load average is at most `XCMUTATE_HEAVY_MAX_LOAD` (default 60). Callers that wait are served in the order they asked (short reruns first, below), so a check that looks for a free slot less often is not passed by later ones. A slot belongs to the shell that took it and is free again when that shell ends, also without `release`; `scripts/heavy-slot.py status` shows who holds what and who waits, with how long. To let the number of slots follow the load, write a config file beside the first slot (`XCMUTATE_HEAVY_CONF`, default `/tmp/xcmutate-heavy.lock.conf`) with the lines `min 2`, `max 6`, `low 20` and `high 60`: up to `max` slots while the 5-minute load average is below `low`, `min` otherwise, and no new slot while the 1-minute load average is above `high`. Every caller reads it at each look, so callers that already wait follow a change; a lower limit takes no slot away from its owner. While the file exists it replaces `XCMUTATE_HEAVY_SLOTS` and `XCMUTATE_HEAVY_MAX_LOAD`, and `status` prints the limit of the moment and why. Write the file under another name, make it readable by everyone (`chmod 644`) and rename it into place, so that nobody reads it half written; a file that cannot be read whole is reported and ignored, and the environment applies.

A long job that is not the check of a pull request, such as one part of a self-mutation run that is split by file,
takes its slot with `--class background`. Background owners hold at most all slots but `XCMUTATE_HEAVY_RESERVE`
(default 1, at least one slot for them), so that a pull request that arrives while they run takes the last slot instead
of waiting for one of them to end; no owner is interrupted. Each part takes its own slot in its own shell:

```bash
part=1   # 2, 3, ...: the files of each part as in docs/development/releasing.md
scripts/heavy-slot.py acquire --class background "self-mutation part $part" && {
  SELF_MUTATION_OUT=.build/self-mutation-$part scripts/self-mutation.sh --since <tag> <files of the part>; r=$?
  scripts/heavy-slot.py release; (exit $r); }
```

`XCMUTATE_HEAVY_RESERVE=0` in the environment of the background parts turns the reservation off, for example when
the parts of a release must end first and no pull request is waiting, or when the replay below shows that the slot
kept free costs the background jobs more than pull requests gain. The script appends each request, wait, acquisition
and release to a local log (`XCMUTATE_HEAVY_LOG`, default `/tmp/xcmutate-heavy.lock.log`; the labels and PIDs are in
it). `scripts/heavy-slot.py summary` prints from it, per class, how long requests waited for a slot and how long slots
were held, without labels, paths or PIDs, so that the output can be quoted in an issue. `scripts/heavy-slot-replay.py`
replays the same arrivals with the reservation and without it and compares the waits of pull requests, when the
background jobs end and the slot-minutes left idle while a job waited: from a file of arrivals
(`scripts/fixtures/heavy-slot/release-pilot.txt` is an example), from the log (`--from-log`), simulated or, with
`--live`, with the real script and sleeps in a temporary directory.

A rerun that takes minutes and is the last step before a merge (`self-mutation --only` of a few surviving mutants, the
unit tests, a short verify script) takes its slot with `--class short`. Short waiters are served before the others, so
that such a rerun waits for the next slot that is freed instead of for every whole check that asked before it; the
others keep their order. A short owner that holds its slot longer than `XCMUTATE_HEAVY_SHORT_MINUTES` (default 30) is
logged, marked by `status` and counted by `summary`: a whole check is not taken as short. `XCMUTATE_HEAVY_SHORT_LANE=1`
also keeps a slot for short owners, so that they start at once; on a day of whole checks of one to three hours and
ten short reruns (`scripts/fixtures/heavy-slot/short-reruns.txt`, 4 slots), short reruns waited 153 minutes on average
before this class (replayed with their lines as `foreground`), 24 minutes with it, and 1 minute with the lane, which
left its slot idle so long that the whole checks waited 129 minutes instead of 72; `scripts/heavy-slot-replay.py
--short-lane 1` compares the last two.

`scripts/self-mutation-queue.py` runs a self-mutation selection split into n parts by the tool's `--shard k/n` on
those background slots: `run <dir> --parts n -- <arguments of self-mutation.sh>` records the split (the number of
parts, the arguments, HEAD and one build of the tool) and starts workers, each of which takes a slot, claims the next
part that is not done, runs it in `<dir>/part-k` and releases the slot, until no part is left. A part that was cut
short is continued there with `--resume`; `run <dir>` continues a split, `work <dir>` adds a worker when more slots
become free, and the number of parts never changes. `merge <dir>` refuses until every part is done, merges the
reports with `xcmutate merge` (which refuses a missing or repeated shard) and judges the merged result as the check
judges a run; it also writes `merged/manifest.json`, which binds the plan, each part's `selection.json` and
`report.json` and the merged files by their SHA-256. `scripts/self-mutation-evidence.py validate <dir>/merged` checks a
merged result against that manifest without running anything (every part once, unchanged since the merge, whole, and
together the merged report), and `scripts/self-mutation-evidence.py compare <whole run> <dir>/merged` compares two
results of one selection key by key and refuses results of different commits or selections.
On machines that each run one part, such as the jobs of a CI matrix, `plan <dir> --parts n -- <arguments>` records the
split without starting workers and `part <dir> k` runs part k in the foreground without a slot.

The workflow `self-mutation-linux.yml` runs a selection that way on GitHub's Linux runners, which are free far more
often than its macOS runners and this Mac: `gh workflow run self-mutation-linux.yml -f arguments="--since <sha>" -f
parts=16 --ref <branch>` (another workflow can call it, `uses: ./.github/workflows/self-mutation-linux.yml`). Each part
runs `scripts/self-mutation.sh --runner swiftpm … --shard k/n` in the `swift` container, and a last job merges the parts,
validates the merged result against its manifest and lists what the run decides. On Linux the tool runs without
`--shared-process` and `--select-tests reach`, and the tests compiled only for macOS, the suites that
`scripts/portable-unit-tests.sh` leaves out and tests that skip themselves there do not run, so such a test may detect or
reach a mutant that every test on Linux lets pass. A run on Linux therefore decides only Killed. Without the reach of
the tests every mutant runs every test that the run keeps there, so a test that fails now and then counts against
every mutant it runs with: the tests of the scripts (the test target `ScriptTests`, which runs no code of Sources) are
left out with either runner, and in a trial at a commit from before they were, one of them made the only two Killed on
Linux that a run on macOS did not confirm.
`scripts/self-mutation-linux.py classify` lists every other verdict there (Survived, NotReached, Crash, Timeout,
CompileError and the rest) as not examined, with the reason, and writes those keys for `--only` of a run on macOS. A
part with a mutant that could not be run ends with exit 7 and fails, and the merge waits for every part: run the failed
jobs again (`gh run rerun <run> --failed`), which run their parts from the beginning. A part must finish within the
6 hours that a job on a GitHub-hosted runner may take (on Linux every mutant runs every test that the run keeps, about
half a minute each); give more parts when it would not. Running all jobs again makes a new plan, which uses none of
the earlier parts. A mutant that cannot be run on Linux on any attempt keeps its part failed,
and the run gives no result: run that selection on macOS. A Killed on Linux rests on the tests compiled there, which
include the branches of `#if !os(macOS)` and `#else` in Tests; such a branch can detect a mutant that every test on
macOS lets pass, so a Linux decision says that a test of the tool detects the mutant on Linux.
Without `--destination` the tool evaluates `#if` for macOS on Linux too, so the run makes the mutants of a run on macOS
key for key (code under `#if os(macOS)` gets mutants that no test on Linux reaches, NotReached there) and those keys are
the whole rest of the selection; `classify` refuses a run whose mutants were made for another platform. None of these
keys is counted as Killed or Survived from Linux, and `scripts/run-checks.py --judge-self-mutation` and
`scripts/release-readiness.py` do not take a run with `--runner swiftpm` for the check of macOS. `scripts/self-mutation-linux.py compare <run on macOS> <run on Linux>`
checks the Linux decisions against a run of the same selection and sources on macOS, key by key, with the times of
both.
Code that only Linux compiles (`#if os(Linux)`, `#if !os(macOS)`, the `#else` of `#if os(macOS)`; a dozen mutants in
the whole tool) gets no mutant in those parts, nor in any run on macOS. The workflow's job `linux-only` runs it apart
(#457): the plan lists, with the plan's tool and selection, the mutants that `xcmutate list --destination 'platform=Linux'`
makes where `--destination 'platform=macOS'` leaves the candidate out as a branch of `#if` that macOS does not compile (compared by place and replacement; a mutant at a place that macOS leaves out for another reason, or does not list, is named and not run) (`scripts/self-mutation-linux.py linux-only-keys`; a selection with
an option other than files and `--since` is not listed, and the summary says so), and the job runs them with
`--runner swiftpm --destination 'platform=Linux'`, the same files or `--since` and `--only <key>…` (`run-linux-only`). `classify-linux-only` takes the
result only when it is whole, made at the plan's commit, with `#if` evaluated for Linux and with exactly the listed keys,
and decides Killed, Survived and NotReached there: no test on macOS can run code that macOS does not compile, so the
tests that run on Linux are all the tests that can reach it, with the suites that self-mutation leaves out on either
platform. Crash, Timeout, CompileError and the other verdicts are listed as not decided; a run that ended with exit 7 because a
mutant could not be run (RunnerError, NotActivated) is taken too, with those mutants among them. A job `linux-only`
that failed is red itself, and the merge job's summary says that it gave no result. No check counts these
verdicts yet; a Survived there is a gap of the tool's tests, handled as one on macOS is.
`scripts/self-mutation-split-replay.py` replays a selection (the reports of earlier runs, or a made-up
one with slow outliers) split into 3, 4, 6, 12 and 24 parts on the slots and compares the wall time, the machine time
and the slot-minutes left idle at the end. Both scripts describe the details.

| Change | Run |
|--------|-----|
| Documentation only | Relative links and anchors must resolve; CI checks them in every Markdown file (`DocumentationLinkTests`) |
| `Sources/`, `Tests/`, `scripts/` | `swift test` |
| What a run does: operators, embedding, verdicts, test selection, the order of runs, test hosts, the files and mutants of a run, its work copy and options, `Package.swift` | `swift test` and the full fixture check (the script lists the files of `Sources/`) |
| What decides a verdict: `Sources/MutatorCore/`, `Sources/MutatorRunner/`, `Sources/xcmutate/` (its defaults), `Fixtures/Regression/` | Before the merge, `scripts/verify-regressions.sh` for every fixture: `gh workflow run regressions.yml --ref <branch>` on the pushed branch ([below](#from-a-branch-to-main), step 5). Run the fixtures you work on locally |
| Operators, embedding (what is mutated and how it is written) | Before the release: `scripts/verify-generated-programs.sh` and `scripts/verify-public-corpus.sh` |
| Swift code of `Sources/` | `scripts/run-checks.py self-mutation`: `scripts/self-mutation.sh` on the lines the pull request changes (since its merge base with `origin/main`). A Survived mutant gets a test, an entry made with `xcmutate accept`, or its stable key in the description with the reason ([above](#the-tool-on-itself)) |
| Operators, embedding, verdicts, test selection | Before the release: `scripts/verify-muter-fixtures.sh`; the release pull request says what changed in its summary |
| Shared processes, starting test hosts, workers | The full fixture check with `--shared-process`, `scripts/verify-fixture-units.sh` both ways, and `scripts/compare-reports.py` on that pair; `scripts/verify-fixture-unit-order.sh` (two targets of one configuration, both orders, and suites run first in their own target, against one process per mutant). Before the release: the full fixture check with one process per mutant and `scripts/verify-muter-fixtures.sh` both ways (`MUTER_RUN_ARGS=--shared-process`), each pair compared |
| The order of runs, the runs without mutants, timeouts (anything whose cost grows with the length of the tests) | Also `scripts/measure-load.sh` before and after, with and without `--shared-process`, and `scripts/compare-reports.py` on each pair |
| `--reuse` | `scripts/verify-reuse.sh <SIMULATOR-UDID>` |
| `--remove-crash-reports`, `Sources/MutatorRunner/CrashReportCleanup.swift` | `scripts/verify-crash-cleanup.sh <checkout of xcmutate-action-test>` (the workflow `verify-crash-cleanup.yml` runs it on GitHub), and the full fixture check with `--shared-process --remove-crash-reports` |
| `--runner swiftpm`, `Sources/MutatorRunner/SwiftPMResults.swift`, `Sources/MutatorRunner/SwiftPMAttempt.swift` | `scripts/verify-swiftpm-runner.sh` |
| The agent report (`--reporter agent`), unknown `--only` keys, `incompleteReasons` | `scripts/verify-agent-report.sh` |
| Interrupting, `--time-limit`, `--resume`, `--max-mutants` | `scripts/verify-time-limit.sh` |
| `--select-tests impact`, `--write-impact-map` | `scripts/verify-impact.sh` |
| `test-scope`, `compare` | `scripts/verify-test-scope.sh`, and `scripts/verify-ios-test-scope.sh <SIMULATOR-UDID>` (an iOS app with an XCTest and a Swift Testing target, and the action's comparison on it; 10 to 20 minutes) |
| `--retry-unresolved` | `scripts/verify-retry-unresolved.sh` |
| `init`, run options in the config file | `scripts/verify-init.sh`, and `init` on the fixture app with a simulator of your own |
| `--confirm-kills restore` | The full fixture check with `--confirm-kills restore` on a simulator of your own |
| `examples/ci.sh`, `examples/ci-services/` | `scripts/verify-ci-services.sh <SIMULATOR-UDID> <checkout of xcmutate-action-test>`; say in the pull request that the examples were not run on the services |
| The comparison of `test-only-pull-requests` on an iOS app | `scripts/verify-ios-test-scope.sh <SIMULATOR-UDID>`, for `action/compare-tests.py`, `action/comparison-gate.sh` and the fixture's `Packages/SampleKit/Package.swift`, which it copies |
| `action.yml`, `action/`, `examples/` | `scripts/verify-action.sh`, and for `action/run.sh`, `action/compare-tests.py`, `action/comparison-gate.sh`, `action/result.sh` and `action/comment.sh` also `scripts/verify-action-compare.sh` (CI runs it as well); say in the pull request that the change was not run on GitHub, or where it was |
| `scripts/make-release.sh`, `scripts/publish-release.py`, `scripts/assemble-release.py`, `packaging/`, `.github/workflows/release.yml`, `Package.swift` | `scripts/make-release.sh`, `scripts/verify-publish-release.py` and `scripts/verify-assemble-release.py` (CI runs these two as well) |
| `Fixtures/SampleApp` | `swift test` and the full fixture check |
| `scripts/benchmark-xcmutate.sh`, `scripts/benchmark/`, `Fixtures/Benchmark` | `scripts/verify-benchmark-report.py` (CI runs it as well); when the fixture or the runs change, also one round of the benchmark on a simulator of your own, as below, which the list of checks leaves out: say in the pull request whether it was run |

The long checks do not run in CI ([docs/ci.md](docs/ci.md) explains why), so the pull request states which ones were run and their result lines.

### Before a release

The checks that take hours (`scripts/verify-muter-fixtures.sh` both ways, the full fixture check with one process per mutant, `scripts/verify-generated-programs.sh` and `scripts/verify-public-corpus.sh`) measure the tool as a whole, so they run once before each release, on the release commit, together with the regression fixtures, rather than for each pull request. `scripts/checks-for-change.py --release-names` prints their names, with the fixture check and `compare-reports` that compares the pairs:

```bash
gh workflow run checks.yml -f ref=main -f base=v<previous version> -f jobs=auto -f checks="$(scripts/checks-for-change.py --release-names)"
scripts/run-checks.py --base v<previous version> $(scripts/checks-for-change.py --release-names)   # the same on your Mac
```

Self-mutation is not among them: each pull request that changes code of a Swift file under `Sources/` runs it on its own lines ([above](#the-tool-on-itself)). Before the release, `scripts/release-readiness.py` looks at every commit of `main` since the previous tag that changed such code and asks for a run of self-mutation on the head of its pull request, compared with the merge base of that head and `main` just before the merge, the lines that the pull request changed (a commit pushed without a pull request: on that commit, compared with its parent). A run counts from a job of `checks.yml` that checked out the head with that commit as `base` (or, before the merge, without one), or from a line of `.build/checks/results.jsonl` given with `--local`, on a clean tree with the tool built from the head. A run that failed only on Survived mutants counts as passed when the description of the pull request explains each of them, as `scripts/verify-pr.py` reads it (a `scripts/run-checks.py` from before #403 records no survivor keys in `results.jsonl`; they are then read from the report that the same run kept in `.build/checks/reports/self-mutation`, when it is provably that run's, so keep that folder with `results.jsonl`). The report lists the pull requests without such a run, with the command that runs only those. `results.jsonl` stays in the worktree where the check ran, so keep a copy when the worktree is removed after the merge (`--local` also takes a directory and reads each `*.jsonl` file in it), or run the pull request again with the printed command. A run at the candidate compared with the same merge base also counts for a pull request whose head has no passing run, since it mutates those lines with the candidate's tests; a run on the fallback file never counts. Explanations in a merged pull request's description count only when its author can push to the repository (GitHub's `OWNER` or `COLLABORATOR`), since the description can be edited after the merge. A failed run of a merged pull request stops the release until a new pull request adds the tests or accepts the equivalent mutants and a run at the candidate since that merge base passes.

## Time on GitHub's runners

A macOS job on GitHub can wait long for a runner, or be cancelled after about 15 minutes without one. To see how often
that happens and how long jobs wait and run, `scripts/ci-timing.py` reads the runs and jobs of the Actions API and
prints a Markdown report. It only reads (any `gh` login that can read the repository is enough) and changes nothing:

```bash
scripts/ci-timing.py --workflow ci.yml --since 2026-12-23 --until 2026-12-24        # every run of a workflow in a range (UTC)
scripts/ci-timing.py --run <run id> --run <run id> --logs --json timing.json        # some runs; JSON as well
```

It counts each job of every attempt once: assigned to a runner (with its queue and execution time, and whether it was
cancelled after the start), no runner recorded (only the time to its cancellation; the cause is "not acquired" only
when the job's annotation says so), skipped, unfinished, or unknown with the reason. Per run it shows the elapsed time
apart from the summed runner time and the most jobs that ran at once; for `checks.yml`, the ref that it was given and,
with `--logs`, the commit that its jobs checked out and the duration of each check. The script's description has the
details. `--record` keeps what it read in a file and `--replay` makes the report from that file again;
`scripts/fixtures/ci-timing` has the cases that `CITimingTests` checks, among them the release dry run and the checks
before the tag of 0.22.0.

A run of `regressions.yml` (all fixtures, started by hand) whose `build` or batch job got no runner fails, and
`gh run rerun <id> --failed` runs the missing jobs again. `scripts/watch-regressions.py` decides when that is all that
went wrong, and with `--retry-unassigned` does it without waiting for someone to look. Run it from a clone of `main`
with your own `gh` login, for the run and the full SHA it must check (the pushed head of a pull request, or the release
candidate on `main`):

```bash
scripts/watch-regressions.py <run id> --head <SHA>                     # waits for the attempt to end, shows the decision
scripts/watch-regressions.py <run id> --head <SHA> --retry-unassigned  # in the background: runs the missing jobs again
scripts/watch-regressions.py <run id> --head <SHA> --attempt 1         # the decision on a past attempt
```

It retries only when every job that did not pass is explained by a missing runner: `build` or a batch completed with
neither a runner nor a step and GitHub's annotation "The job was not acquired by Runner", the batches skipped after
such a build, and the job `regressions`, whose log must show "no result" only for the fixtures of those jobs. A build
or test failure, a timeout, a cancellation, missing annotations or logs, a refused input, a run of one fixture, an
expired artifact that the jobs run again would need, or a branch that moved stops it with the link of the job to look
at, and so does a branch that changes `regressions.yml` or `scripts/regression-batches.py` (its run decided the job
`regressions` with its own version, which `scripts/verify-pr.py` does not count either; also when the run passed). Before each retry it waits (`--delays`, default one and five minutes), reads everything again, and runs nothing
when the head moved or someone else started a new attempt. `--retries` (default 2) counts every attempt after the
first, so starting it again does not reset the limit, and a lock file stops a second watcher of the same run on the
Mac. A run passes only when the job `regressions` of its latest attempt checked every planned fixture again; the script
does not change that. At the end it prints the gap between attempts apart from each macOS job's queue time. Its only
write is `gh run rerun <id> --failed`; it never checks out or runs anything of the branch. `WatchRegressionsTests`
replays the recording of the run of #275 (`scripts/fixtures/watch-regressions/pr-275.json`): its build got no runner,
which the script finds, and its failed jobs ran again by hand 1 h 3 min 13 s after the first attempt ended, apart from
the about 10 minutes that its batches then waited for runners. Since that branch changed the workflow, the script
stops on it; the tests make the retries with a fake `gh`.

Every pull request also builds the Linux release archives (the jobs `linux-archive (swift 6.3)` and
`linux-archive (swift 6.4)`). `scripts/archive-skip-replay.py` measures which pull requests a rule could exempt from
them, without changing any job: for each run of `ci.yml` on the pull request (also on a commit that a rebase replaced)
it reads the diff from the merge base to the commit that CI ran on (a rename counts as both of its paths), decides
under two proposed rules, and reports the runner time of the
archive jobs that would have been left out (execution only, no queue time), the failed archive jobs among them, and
the time until the required jobs ended. A path that the rule does not name, a packaging input (`Sources/`,
`Package.swift`, `Package.resolved`, `action/`, the workflows that build the archive, ...), the policy's own files,
and a diff that cannot be read always need the archives; the script's description lists the rules and the reasons.

```bash
scripts/archive-skip-replay.py --merged 20                          # the 20 pull requests merged last
scripts/archive-skip-replay.py --pr <number> --json replay.json     # some pull requests; JSON as well
scripts/archive-skip-replay.py --base origin/main --head HEAD        # one local diff, no GitHub
```

`ArchiveSkipReplayTests` replays a recording of 20 pull requests (`scripts/fixtures/archive-skip`) and checks
renames, a changed lockfile and a missing merge base in a repository that it makes.

Each required Linux job runs the portable unit tests and then `scripts/verify-swiftpm-runner.sh`, one after the other.
[#359](https://github.com/RyoHirota68/xcmutate/issues/359) measures whether two parallel jobs per toolchain would give
the required results sooner, with a pilot that changes none of the checks of pull requests:
`.github/workflows/linux-layout-pilot.yml`, started by hand, runs one commit's Linux checks either as `ci.yml` does
(`serial`) or as a job for each script with its own checkout and build, plus a job `pilot linux (swift X)` that passes
only when both of its toolchain's jobs passed (`split`, with `scripts/require-jobs.sh`). Both layouts call
`.github/workflows/linux-checks.yml`, whose task `all` runs the commands of the job `linux` of `ci.yml`
(`LinuxLayoutPilotTests` compares them). The input `inject` makes one job of `split` fail in the first attempt or be
skipped, to test the result jobs; a cancellation is tested by cancelling a run.

```bash
scripts/linux-layout-pilot.py dispatch --ref <full SHA> --pairs 3 --out pilot-runs.json   # one run at a time, alternating which layout comes first
scripts/linux-layout-pilot.py compare --runs pilot-runs.json > pilot.md                   # only reads
```

`compare` times each run from its creation to the end of its two result jobs (queue, result jobs and re-run attempts
included), and gives the longest queue, the Linux runner time and, from the logs, how many unit tests ran and which
sections of the runner check passed, then the medians per layout and the difference per pair. Runs with an injected
failure, of both layouts at once, or whose result jobs did not all pass are listed and left out of the medians.

The jobs of `ci.yml` that run the unit tests (`unit-tests` and `linux`) end with a table of the slowest suites and the
time of the whole run in their summary, from `scripts/slow-suites.py`; the same works on a local log
(`swift test 2>&1 | tee test.log; scripts/slow-suites.py test.log`). The table is for reading: no time limit fails a
job. Suites run side by side, so their times overlap.

Before a tag, `scripts/release-readiness.py --base v<previous version> --candidate <full SHA>` reports, read-only like
`scripts/ci-timing.py`, which checks of [releasing.md](docs/development/releasing.md#steps) have complete evidence on that commit
and what is missing ([releasing.md](docs/development/releasing.md#starting-the-long-checks-early-a-manual-pilot));
`scripts/fixtures/release-readiness` has the cases that `ReleaseReadinessTests` checks and the answers recorded for
0.22.0.

## Conventions

- Names derived from the tool's name come from `ToolNaming` (`Sources/MutatorCore/ToolNaming.swift`). Do not spell `xcmutate`, `__xcmutate` or `XCMUTATE_` in new source code.
- xcodebuild always gets an explicit `-derivedDataPath` under the work directory or `.build/`. Nothing may be written to `~/Library/Developer/Xcode/DerivedData`, and nothing in the user's working tree may be modified.
- Messages printed to the user are in English. So are comments, except in the fixture as noted above.
- A new operator needs: its case in `MutationOperator` with an entry in `policy` (on or off by default, and one `InstrumentationStrategy`: expression, statement replacement, statement removal or case guard), a `testObligation` and a `ReportText.operatorStep`, all three exhaustive switches, so the build fails until each is written; the operator's name in `OperatorPolicyTests`, which lists the defaults and strategies apart from the code; cases in the fixture with intended outcomes, an entry in [docs/operators.md](docs/operators.md), and evidence for its default. An operator is on by default only if, on real code, at most 5% of its mutants fail to compile and at most 10% of the reached ones are equivalent, on at least 20 reached mutants; a new operator starts off. [docs/operators.md](docs/operators.md#the-rule) shows how that is measured.
- **Do not report what was not measured.** If a change makes a verdict depend on something that is not observed (a log line, an assumption about timing), it needs a self-check that fails loudly instead.
- Record decisions. When you decide against something after measuring, write the numbers down in the pull request, and in [docs/speed.md](docs/speed.md#what-does-not-help) when users would otherwise try the same thing.

## From a branch to `main`

Every change, the maintainer's too, goes through a branch and a pull request against `main`. This section is the
order and the rules; [the change-to-main skill](.claude/skills/change-to-main/SKILL.md) gives the same steps as
commands for an agent.

1. **A branch** from the newest `main` (of a fork, for a contributor). When several changes are made on one Mac at the
   same time, each gets its own worktree: `git worktree add -b <branch> <dir>/<branch> origin/main`.
2. **The change**, with its tests, and with `docs/` and both READMEs when behavior, options or output change. For
   anything a user can notice, one file `changelog.d/<issue number>.md` ([changelog.d/README.md](changelog.d/README.md)
   shows its shape). `CHANGELOG.md` is not edited: CI fails when a pull request adds a line to its `## [Unreleased]`
   section, and the release collects the files into the new version's section.
3. **The checks.** `swift build && swift test`, then `scripts/checks-for-change.py`, which prints the rows of
   [the table](#what-to-run-for-which-change) that apply. Run what it lists under "Run these" with
   `scripts/run-checks.py` (on a Mac that others share, inside a slot of `scripts/heavy-slot.py`) or with the workflow
   `checks.yml` on GitHub. What it lists under "The release runs these" is not run for a pull request
   ([Before a release](#before-a-release)).
4. **Review, then push once.** Review the whole branch and fix what the review finds before pushing: each push to a
   pull request cancels its running CI and starts it again. Open the pull request with the template: what changes,
   why, the checks with their result lines (the long checks do not run in CI, so this is the only record), and
   `Closes #<issue>`. Then watch CI, and fix what fails with one more push. CI's job `repository-checks` repeats the
   searches of the `pre-push` hook on the pull request's commits, compares the generated texts and the table of checks,
   and warns when the change touches a file that decides whether a change passes (`scripts/changed-gates.py`): the
   pull request says why each of those changed, and the review reads them first ([REVIEW.md](REVIEW.md)).
5. **The regressions**, when the script lists `regressions` (a change to what decides a verdict). They must pass before the
   merge, on a pushed commit of the branch: `gh workflow run regressions.yml --ref <branch>`, and the pull request links the
   run. When a macOS job of the run got no runner, `scripts/watch-regressions.py <run id> --head <SHA>
   --retry-unassigned` runs its failed jobs again ([Time on GitHub's runners](#time-on-githubs-runners)). When no macOS runner is free, `scripts/verify-regressions.sh` (all fixtures, in a slot of
   `scripts/heavy-slot.py`) on a Mac on the same commit does instead, and the pull request quotes its result. A later
   push that changes what decides a verdict needs a new run. A rebase on a newer `main` alone does not, unless it
   needed a conflict in what decides a verdict to be resolved by hand: the release runs all of them on its commit,
   which checks the merged pull requests together. For a fork, a maintainer runs them as
   [Regressions found by reviews](#regressions-found-by-reviews) says.
6. **The merge** (maintainer). The required checks of `main` are the Linux jobs of CI, `linux (swift 6.3)` and
   `linux (swift 6.4)` (the build, the unit tests except the suites that need macOS with
   `scripts/portable-unit-tests.sh`, and `scripts/verify-swiftpm-runner.sh`). A new suite runs there too: one that
   needs macOS goes into the list `EXCLUDED` of that script, with the reason. `swift test` with every unit test runs in `unit-tests` on macOS,
   which is not required because hosted macOS runners are often all busy: a pull request merged before it ran quotes
   the result of `swift test` on a Mac, on the commit as rebased on `main`, and a failed `unit-tests` stops the merge.
   Before pushing, `scripts/run-checks.py swift-test` (in a slot of `scripts/heavy-slot.py`) records that result for
   the commit; when it was not run, `scripts/verify-pr.py <number> --head <SHA> --run --checkout <dir>` runs it on a
   Mac if `unit-tests` gave no evidence for the head. Either way the plan's verification line is what the description
   quotes.
   After step 5, `scripts/merge-when-ready.py <number> --head <SHA>` (in the background) merges only the commit `--head`
   names, the pushed head that the checks and the regressions were judged for. It waits for the required checks of
   that commit, runs again a required job that no runner took and waits for its workflow run to end, stops with the
   reason on a failure or a conflict, and squash-merges and deletes the branch. When the head of the pull request is
   another commit (a push before or while it runs), it stops with both SHAs and merges nothing: look at what the push
   changed, apply step 5 to it (a later push that changes what decides a verdict needs a new run; a clean rebase or a
   change that does not affect verdicts does not), and start it again with the new head. Started right after the
   push, it first waits up to two minutes while GitHub still reports the head from before the push (an ancestor of
   `--head`, or any commit while the branch on GitHub already points at `--head`, as after a force-push). A job
   that is not required and was cancelled before it started in a workflow run started by hand (a run of the
   regressions on GitHub that waited for a macOS runner) does not stop it; one cancelled after it started, such as at
   its `timeout-minutes`, does. Each such job is listed in a comment on the pull request just before the merge. When such a run (started by hand) failed for a check that passed in another way on the
   same commit (all the regressions run locally, quoted on the pull request), name that check with
   `--ignore-check <name>@<job id>`, which covers that job only (not a new attempt or another dispatch): the script says so in its log and in a comment on the pull request just before the merge. A
   required check cannot be named.
7. **Several pull requests at once** (maintainer, optional). When several pull requests wait for the long checks on one
   Mac, `scripts/merge-batch.py add <number> --head <SHA>` queues one instead of steps 3 (the long checks), 5 and 6,
   and one process, `scripts/merge-batch.py run` (in the background, from a clone of `main`), checks them in batches.
   It takes the queued pull requests whose required checks passed, in the order they were added, up to four, squashes
   them onto `main` in that order (a batch ends at the first conflict), and runs the union of their checks once on
   that commit with `swift-test` (every unit test on macOS), in one slot of `scripts/heavy-slot.py`, with the
   regressions on GitHub on a temporary branch when one of them needs them. When everything passed it merges each pull request on its own with
   `scripts/merge-when-ready.py --head`, after a comment that names the batch commit and the checks. When a check
   failed it checks the halves of the batch, splitting again, until the pull request that fails is found alone; that
   one leaves the queue with a comment, and the others go on. A pull request that changes a file which decides
   whether every pull request of a batch passes (anything under `scripts/`, the expected results of the fixtures, the
   workflows) or that weakens a test (the kind `assertions` of `scripts/changed-gates.py`) is checked alone and never merged by the queue: its
   own copies of those files judged it, so a person reviews them and merges it with `scripts/merge-when-ready.py`.
   `scripts/merge-batch.py status`
   shows the queue and the batches, and `rate` the pull requests merged per hour. The script's description says the
   rest, and what the evidence of a batch is: the checks ran on code that holds each pull request and the ones queued
   with it, so when only the first pull requests of a passed batch are merged, `main` holds code that no check ran on
   (the script says so, and the release checks it).

A release is a tag on `main`. It runs `unit-tests`, the regressions and the checks that take hours on its commit
before the tag ([docs/development/releasing.md](docs/development/releasing.md)).

**Credit.** A contribution from outside keeps its author in the commits of the pull request. Its changelog entry
ends with "Thanks to @<GitHub user name>." (the maintainer adds it when you have not).

Agents that work on this repository follow [AGENTS.md](AGENTS.md), which `CLAUDE.md` points to.

## Commits and pull requests

- Commit with your own GitHub account's name and address (GitHub offers a noreply address under Settings → Emails if you do not want to publish yours). Commit messages in English, imperative mood, one logical change per commit. Say what was verified when it is not obvious.
- Keep pull requests focused. Link the issue with `Closes #<number>`, and say whether the change alters anything for existing users (options, output, exit codes, report formats, stable keys).
- `README.ja.md` is the Japanese version of the README. If you cannot write Japanese, change `README.md` only and say so in the pull request; the maintainer brings the Japanese version in line.
- A typo or a documentation-only change needs no checks: write "docs only" in the pull request.
- Do not include names, paths or identifiers from private projects in code, tests, fixtures, documentation or commit messages. Describe a private project by its shape ("a large UIKit app with …"), not by its name. `scripts/git-hooks/pre-push` checks a push for this; install it with `git config core.hooksPath scripts/git-hooks` ([AGENTS.md](AGENTS.md#before-the-first-push)).

## License

By contributing you agree that your contribution is licensed under the [MIT License](LICENSE).
