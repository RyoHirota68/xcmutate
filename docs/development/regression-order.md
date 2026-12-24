# The order of the regression fixtures

`scripts/verify-regressions.sh` runs every fixture of `Fixtures/Regression`, each in several modes (61 runs of 14
fixtures at the time of writing). A run of all of them takes an hour or more on a busy Mac. When a change breaks one of
them, the order decides how soon the developer learns about it. This page describes the advisory order that
`scripts/checks-for-change.py` proposes, and what has been measured about it.

The order never decides what runs. Every fixture runs, each once with all its modes, and a failure anywhere fails the
run. Whether a change needs the regressions, and that all of them pass before the merge and the release, are decided as
before ([CONTRIBUTING.md](../../CONTRIBUTING.md#what-to-run-for-which-change)). Leaving fixtures out would need a decision
of its own, with evidence that this page does not have.

## How it works

`scripts/checks-for-change.py` lists `regressions` for a change to what decides a verdict. Under it, it shows the
fixtures to run first, with the path and the area that put each one there:

```text
  regressions            gh workflow run regressions.yml --ref <branch> (...)
                         because of Sources/MutatorRunner/WorkCopy.swift (...)
                         order (advisory, every fixture still runs once): first WorkCopyLeftover LeftoverElsewhere, then the rest; ...
                           WorkCopyLeftover: Sources/MutatorRunner/WorkCopy.swift (work-copy cleanup)
                           LeftoverElsewhere: Sources/MutatorRunner/WorkCopy.swift (work-copy cleanup)
```

With `--json`, the entry of `regressions` has the same as `"order"`: `"first"`, a list of `{"fixture", "reasons"}`,
and `"default"`, why the default order stays when the list is empty. `--regression-first` prints only the fixtures,
for `scripts/verify-regressions.sh --first`:

```bash
scripts/verify-regressions.sh --first "$(scripts/checks-for-change.py --regression-first)"
```

The areas are in `REGRESSION_HINTS` of `scripts/checks-for-change.py`. A path matches an area by its name, or, for a
file under `Sources/`, by a word of the code of its changed lines:

| Area | Paths | Words | Fixtures first |
|---|---|---|---|
| work-copy cleanup | `WorkCopy*.swift`, `WorkDirectories.swift`, `WorkDirectoryGuard.swift` | `leftover` | `WorkCopyLeftover`, `LeftoverElsewhere` |
| shared state | `SharedProcess*.swift` | `sharedProcess` | `SharedState`, `StateLeak` |
| reach selection | `TestSelector.swift`, `TestReach.swift` | `selectTests`, `TestReach`, `reach` | `DependentSuites`, `HiddenByOtherSuite` |

A change of several areas puts the fixtures of all of them first. The default order stays, with the reason shown, when
one of the paths that need the regressions

- is verdict logic: a file of the rule for verdicts (`Judgement.swift`, `MutantExecutor.swift`, ...), or a changed line
  with one of its words (`Verdict`, `gate`, ...);
- is a fixture, its expectations, or decides how the fixtures run and pass (`Fixtures/Regression/`,
  `scripts/verify-regressions.sh`, `scripts/check-regression.py`, `.github/workflows/regressions.yml`);
- matches no area. A file whose diff is not known (`--files`, a binary file) matches by its path only.

`scripts/verify-regressions.sh --first` runs the named fixtures first, then the others in the default order. A name
that is not a fixture stops the script before it runs anything. At the end it prints the number of runs, the seconds,
when the first failure came, and the failed runs outside the first group. A directory of `Fixtures/Regression` without
runs in the script fails the run of all fixtures. `--list` prints the runs in their order without running them.

## Measuring it

Each run of `scripts/verify-regressions.sh` leaves `.build/regression/results.tsv`: its first group, and for each run
the fixture, the mode, the group, passed or failed, its seconds and the seconds since the start when it ended.
`scripts/regression-order-replay.py` reads such files and, for each:

- checks that its runs are exactly those of `verify-regressions.sh --list` for its first group, each once. A missing
  result (an interrupted run), a run twice or an unknown run makes the file incomplete, and the script exits 1;
- lists the failed runs, and those outside the first group (the misses);
- gives the time to the first failure in the order of the run and in the default order, from the same seconds of each
  run, and the time of the whole run.

The order changes when a failure appears, not which runs fail. The replay assumes that a run takes as long in any place,
which holds only roughly (the first run of a fixture also builds it).

A history without failures says nothing about which fixtures could be skipped. Up to 2026-12-24 the workflow
`regressions.yml` had 67 runs. None of them failed because of a verdict: the 15 failed runs failed for want of a runner
or after every check of the fixture had passed. The areas were therefore tested with faults written on purpose into
throwaway copies of the source.

## Results

On 2026-12-24, on a Mac with Xcode 27.2 under the load of other checks, four runs of all fixtures on the same commit.
The first was without a fault, with an arbitrary first group (`ToolEnvironment InlinableBodies`). Each of the others had
one fault written into a throwaway copy of the source, and ran with the first group that `checks-for-change.py
--regression-first` gave for that fault's diff:

- **work-copy cleanup**: `WorkCopyLeftovers.removeAppeared()` no longer removes what it lists;
- **reach selection**: `ReachSelector.narrowing(for:)` narrows a switch that a single test evaluated
  (`> 1` became `> 0`);
- **shared state, late**: `SharedProcess.inheritedEnvironment` hands the tool's `CI` to a test process on macOS. Only
  the last fixture checks this.

| Run | First group | Complete | Failed runs | Outside the first group | First failure (this order) | First failure (default order) | Until the last run ended |
|---|---|---|---|---|---|---|---|
| no fault | ToolEnvironment InlinableBodies | yes | 0 | none | - | - | 2331 s |
| work-copy cleanup | WorkCopyLeftover LeftoverElsewhere | yes | 2 (both modes of WorkCopyLeftover) | none | 19 s | 83 s | 2460 s |
| reach selection | DependentSuites HiddenByOtherSuite | yes | 1 | KillerSuitesFirst (reach) | 1264 s | 1264 s | 2036 s |
| shared state, late | SharedState StateLeak | yes | 1 | ToolEnvironment (shared-process) | 1991 s | 1991 s | 1991 s |

What this shows:

- The run without a fault had exactly the 61 runs of the default order, each once (`regression-order-replay.py`
  found it complete). Each run with a fault ended red and named every failed run, also the two outside the first group.
- Of three faults, the areas put the failing fixture first once. There the first failure came after 19 s instead of
  83 s; `WorkCopyLeftover` is second in the default order anyway. Twice the failing fixture was outside its area's
  group, and the order made no difference.
- The reach fault was caught by `KillerSuitesFirst`, not by the fixtures of the area. The environment fault was caught
  only by `ToolEnvironment`, whose test process gets its environment from `SharedProcess.swift`. Both suggest fixtures
  for the areas (`KillerSuitesFirst` for reach selection, `ToolEnvironment` for shared processes). One fault each is not
  enough to change the areas; more faults per area would be.

Three faults are too few to rely on the order, and they show that a fixture outside the first group catches what the
group misses. No fixture can be left out on this evidence.
