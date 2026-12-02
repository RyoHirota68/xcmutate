# How xcmutate differs from Muter

[Muter](https://github.com/muter-mutation-testing/muter) is the established mutation testing tool for Swift, and xcmutate learned from its design, its issue tracker and its test data. Both embed all mutants in one build as switches, and both work on a copy of the project. The comparison rests on Muter's README, its operator page and the notes of its release 17 (2026-11-25). Muter was not run, so there is no speed comparison.

What xcmutate does:

- It mutates the lines of a diff (`--since <ref>`). Muter selects whole files (`--files-to-mutate`, which takes glob expressions) and can leave out files whose coverage is below `coverageThreshold`.
- It reports code that no test runs (NotReached) separately from code whose change the tests miss (Survived). The baseline records which mutants the tests evaluate. Muter uses the code coverage of a test run to leave out code that no test runs (`--skip-coverage` skips that step).
- It checks its own verdicts, as described in [verification.md](verification.md#what-each-verdict-needs), and warns when a run left state behind.
- It has a CI gate for "no new gaps" (`--baseline-report`), a file of accepted equivalent mutants, a report for coding agents and the mutation-testing-elements schema. Muter's README lists plain, JSON, HTML and Xcode reports.
- It has 27 operators, 19 of them on by default. Muter's operator page at release 17 describes four. Muter's `master` branch has added operators since that release; its operator page there listed six on 2026-12-01.
- It removes mutants that do not compile and builds again ([usage.md](usage.md#mutants-that-do-not-compile)). Muter's README recommends a split run for this case: `muter mutate-without-running` applies the mutants and saves the plan as `muter-mappings.json`, you fix what does not compile, and `muter run-without-mutating` runs the plan.
- It runs mutants on several iOS simulators at the same time (`--workers`, for app-hosted tests too) or several mutants in one test process (`--shared-process`). Muter 17 runs mutants in parallel with `mutationTestWorkers`, for Swift Package Manager projects (`executable: swift`) only.
- Its verdicts are compared with Muter's test data: for 54 of the 57 mutants of Muter's regression snapshots that both tools make, the result is the same ([verification.md](verification.md#muters-verification-data)).

Both tools, as of Muter 17: take Xcode test plans, detect Swift Testing failures, read a configuration file from a path given on the command line (`--configuration` in Muter, `--config` here), and stop a mutant's test run after a time limit taken from the baseline (Muter: 3 times the baseline, at least 10 seconds, or `mutationTestTimeout`; xcmutate: [Timeouts](usage.md#timeouts)).

When Muter is the better choice:

- You want a tool with a history. Muter has been developed since 2018, and the first release of xcmutate, 0.13.0, was published in November 2026.
- You need UI test suites, tvOS or watchOS. Muter's README says it supports them; xcmutate does not support UI tests and was not tried on those platforms.
- Your tests are started by something other than `xcodebuild`. Muter's configuration takes any executable (`swift`, `fastlane`, `make`); xcmutate drives `xcodebuild` only (a contribution that changes this is welcome; see [CONTRIBUTING.md](../CONTRIBUTING.md#what-to-contribute-and-how)).

## Reusing earlier runs

Other mutation testing tools reuse the results of earlier runs. As their documentation describes it: [PIT's incremental analysis](https://pitest.org/quickstart/incremental_analysis/) (experimental) keeps a history file and takes over a Killed when neither the class nor the killing test changed, and a Survived when no new test covers it and the covering tests did not change; it says that all but one of its optimisations "introduce a degree of potential error". [StrykerJS's incremental mode](https://stryker-mutator.io/docs/stryker-js/incremental/) matches mutants and tests to the previous report with a diff and reuses their results; it runs its dry run (test discovery and per-mutant coverage) every time, and lists changes it cannot detect, such as updated dependencies, environment variables and snapshot files. [Stryker.NET](https://stryker-mutator.io/docs/stryker-net/configuration/) (`since` and baseline, experimental) resets the mutants affected by changed sources or tests and says that false positives and negatives are possible. (Read on 2026-11-27.)

xcmutate's `--reuse` takes over only a Killed, and only while no product file changed at all. `--select-tests impact` reuses no verdict: it takes from an earlier run only which suites ran which file, to choose the tests, and runs everything it reports. That is slower than reusing results, and its results hold among the chosen suites.

## What was not compared

- Speed. Muter was not run, so the two tools were never measured under the same conditions. [speed.md](speed.md) has measurements of xcmutate on two of the sample projects that ship with Muter.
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
