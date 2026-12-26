# Results, reports, gates and exit codes

## Result kinds

| Kind | Meaning | In the score |
|------|---------|--------------|
| Killed | A test failed | detected |
| Crash | The test process crashed (kept apart from Killed) | detected |
| Timeout | The run exceeded a time limit ([usage.md](usage.md#timeouts)): that of the whole run, or under `xcodebuild` the limit until the first test or the limit for one test; `detail` says which and with which numbers. A mutant that makes a test many times slower without making it endless is a Timeout as well; the process group and the test host app on the simulator are stopped | detected |
| Survived | The tests passed, and there is a record that the mutant was evaluated as active | not detected |
| NotReached | The baseline never evaluated the mutant's switch; the mutant is not run | not detected |
| CompileError | The mutant does not compile and was removed from the build | not counted |
| NotActivated | The tests passed but there is no record that the mutant was active: a fault of the tool or the test infrastructure | not counted |
| RunnerError | The run could not be judged, even after one retry. Includes a failure or timeout without an activation record, and a run whose test count differs from the baseline | not counted |
| Accepted | Listed in `xcmutate.accepted.json` and not detected | not counted |

Candidates that were never made into mutants are "ignored" and carry a reason ([operators.md](operators.md#positions-that-are-never-mutated)).

## Two scores

- Overall score (`score`) = detected / (detected + Survived + NotReached).
- Score among reached mutants (`reachedScore`) = detected / (detected + Survived). It says how well the assertions work on the code that the tests do run. The difference between the two is the code that the tests do not run.

In JSON both are ratios (`0.75`), not percentages. `--fail-under` takes a percentage.

## How a verdict is reached

Whether the tests passed or failed comes from the exit code of `xcodebuild`, the summary that `xcrun xcresulttool get test-results summary` gives for the result bundle, and the activation record. It is not read from the log of `xcodebuild`.

Text is read for three other things:

- Whether a failure is a crash. A failure in the result bundle is a crash when its message holds "crash", "unexpected exit", "signal " or "exited with". Killed and Crash both count as detected.
- When to stop a run early. A run under `xcodebuild` is stopped when the log says that the host is restarted after an unexpected exit (Crash), or when the log shows no test starting or ending for too long (Timeout). The log then also says which test was running, and whether it had already failed an assertion (Killed). See [usage.md](usage.md#timeouts).
- Known infrastructure messages in the log. They only turn a result without a verdict into a RunnerError with a reason.

- A detection requires the record that the mutant was evaluated as active. A failure or timeout without it is a RunnerError and is retried once.
- A run whose total number of tests (skipped ones included) differs from the baseline is not judged. "All tests passed" when no test or only some tests ran would be a false survivor. The exception is a crash, which legitimately stops the remaining tests: with a crash marker the verdict is Crash. The number of *skipped* tests is not compared, because a mutant may change the condition of an `XCTSkip`, and that is an effect of the mutant.
- A baseline with zero tests stops the run.
- With `--select-tests reach`, the number of tests that ran is compared with the number of tests in the selected suites.
- A failure is attributed to the mutant only after the same tests passed without mutants (`--confirm-kills`, default `auto`; [usage.md](usage.md#failures-caused-by-state-left-behind)). With one process per mutant, after a run that did not pass, the tests of the next mutant that have not passed without mutants since are run without mutants before it; in a shared process a failing run that did not come directly after such a run is repeated after one.
- With `--shared-process`, a mutant can be Killed by what the driver in the test process reports instead: its tests failed with the switch evaluated as active, directly after a passing run without mutants (or a second time after one), and the same tests then passed without it. The driver reports counts and test names in a separate file; log text is not parsed here either. A mutant can also be a Timeout there: its tests did not end within the limit with the switch evaluated as active, directly after the same tests had passed without mutants in that process (`detail` records this). Every other verdict of such a run still comes from a separate process, by the rules above ([usage.md](usage.md#running-faster)).

## Report formats

`--reporter <format>` chooses formats (repeatable). `--report <format>:<path>` writes a format to a path (repeatable; `-` is stdout), which is how several formats are written at once. Only one format can use stdout.

| Format | Default destination | Content |
|--------|---------------------|---------|
| `text` (default) | stdout; stderr when another format uses stdout | Counts, both scores, duration, score per file, excluded files, the [declarations with survivors](#declarations-with-survivors), the list of gaps (Survived / NotReached) with location, change, a [next step](#the-next-step-for-a-gap) and stable key, warnings |
| `json` | `<work-dir>/report/mutation.json` (`--json-output <path>` also sets it) | Every mutant and result. Report version 2. See below |
| `agent` | stdout | JSON for AI agents, version 7. See [agent-integration.md](agent-integration.md) |
| `xcode` | stdout | `<absolute path>:<line>:<column>: warning: mutant survived: …`, which Xcode shows as warnings when the tool is called from a Run Script build phase. (`mutant not reached: …` for NotReached). Each warning ends with a [next step](#the-next-step-for-a-gap). A mutant that could not be run gets `warning: mutant not evaluated (…)`, and an incomplete run ends with a line `warning: xcmutate: …`. Nothing is written when every mutant has a verdict and none is undetected |
| `github` | stdout | Workflow commands for GitHub Actions: one `::warning file=…,line=…,col=…,title=…::…` per line with undetected mutants, which GitHub shows on the line in a pull request. At most ten, the number that GitHub shows per step; a `::notice` says how many mutants and lines were left out. When mutants could not be run, the first of the ten is a warning `xcmutate: incomplete` with their count. A line with several undetected mutants gets one warning, which says how many more the line has. A warning gives the change, a [next step](#the-next-step-for-a-gap), the [evidence of reach](#the-first-findings-in-the-comment) and the stable key. Survived comes before NotReached; then the operators whose survivors were less often equivalent in the measurement of [operators.md](operators.md#the-rule) (`try-optional-nil` and `condition-removal` last, then `boundary`, `side-effect-removal` and the others measured); then file and line. The `markdown` report lists every undetected mutant in this order, a line's mutants together. When no mutant is undetected (and the run was not cut short), one `::notice` says so with the count of each kind (`No undetected mutants: 3 detected, 1 accepted.`). Paths are relative to `GITHUB_WORKSPACE`. Use `--report github:-` beside the other formats ([ci.md](ci.md)) |
| `markdown` | `<work-dir>/report/mutation.md` | Tables of counts, scores and files, up to 40 [declarations with survivors](#declarations-with-survivors), up to 100 gaps, warnings. For a GitHub job summary: `--report markdown:$GITHUB_STEP_SUMMARY` (an existing file is appended to) |
| `stryker` | `<work-dir>/report/mutation-stryker.json` | The JSON schema of [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements) (`schemaVersion` 2), for viewers and dashboards that read it |
| `codequality` | `<work-dir>/report/mutation-codequality.json` | GitLab's Code Quality format, for `artifacts:reports:codequality`: a JSON array with one finding per Survived (`major`) or NotReached (`minor`) mutant, the same mutants as the `sarif` report, with its message as `description`, `xcmutate/<operator>` as `check_name`, the lines of the mutant, and a hash of the stable key as `fingerprint`, which GitLab uses to tell new findings from resolved ones. Paths are relative to the top of the repository (`CI_PROJECT_DIR`, or the top of the git repository of the root). The format cannot say that a run is incomplete; the tool then warns ([ci.md](ci.md#gitlab-ci)) |
| `sarif` | `<work-dir>/report/mutation.sarif` | A SARIF 2.1.0 log for GitHub code scanning and other readers of SARIF: one result per Survived or NotReached mutant, in the order of the `github` report, with the operator as its rule (its obligation as the rule's help), the lines of the mutant, a message with the change, a [next step](#the-next-step-for-a-gap), the evidence of reach and the stable key, and the key as the partial fingerprint `xcmutateMutantKey/v2`. Paths are relative to the top of the repository: `GITHUB_WORKSPACE` when the run is below it, else the top of the git repository of the root (for `merge`, of its `--root`). A run that did not examine everything (the same conditions as `complete: false` of the agent report) has `executionSuccessful: false` and a notification per reason in `invocations`: do not upload it ([ci.md](ci.md#code-scanning-sarif)) |
| `comment` | `<work-dir>/report/mutation-comment.md` | A short Markdown summary for one comment on a pull request: a hidden marker line, the score and counts, up to five pseudo-tested declarations, up to ten lines with undetected mutants with a [next step](#the-next-step-for-a-gap) each, a link to [results.md](results.md), and the first three of those again with their evidence, key and commands ([below](#the-first-findings-in-the-comment)). The GitHub Action posts it with `pull-request-comment` ([ci.md](ci.md#a-comment-on-the-pull-request)) |
| `html` | `<work-dir>/report/mutation.html` | One HTML file that embeds the `stryker` JSON and shows it with the mutation-testing-elements web component. Selecting a mutant shows its stable key with a **Copy key** button ([below](#finding-the-stable-key-of-a-mutant)). The component is loaded from a CDN (`https://www.unpkg.com/mutation-testing-elements` at a fixed version, checked with Subresource Integrity), so opening the file needs network access |

Reports are written even when a gate fails, the run is interrupted or `--time-limit` is reached, once the first mutant has started. A run stopped during the build or the baseline writes no report.

### The next step for a gap

The `text`, `xcode`, `github`, `sarif`, `codequality` and `comment` reports add one short sentence to each Survived or NotReached: what a test would have to do to detect it. It is chosen from the verdict and the operator alone, as a shorter form of the operator's entry in `obligations` ([agent-integration.md](agent-integration.md)); [results.md](results.md#by-kind-of-change) explains it at length. For a NotReached in a run whose tests were narrowed (`--only-testing`, `--skip-testing` or a selection), it says to check the selection first. For a Survived that was not run against all tests (`--no-recheck-survivors`), it says to run again without that option before writing a test. For a mutant in a [macro target](#files-of-macro-targets), it names macro-expansion tests as the tests to add or strengthen, keeping the parts on the selection and on `infection`. For a Survived whose `infection` is known, it starts with whether a test input changed the value ([Why a mutant survived](#why-a-mutant-survived)). The JSON reports do not carry it.

For a `boundary` mutant of a comparison between a name and a decimal integer literal (`totalPrice >= 5_000`, `0 < count`, also in parentheses or with a minus sign), the sentence names the input at which the two operators give different results: the name with the value of the literal, spelt as in the code. For integers, `>=` and `>` (like `<` and `<=`) differ only when the two sides are equal. When `infection` is `notInfected`, the sentence says to try that input; when infection is not known, it gives the input as an example of the exact boundary; when a test already gave the value another value (`infected`), it keeps the advice to assert on the result. The input is read from the expression that the mutant recorded: nothing is evaluated, and the working tree is not read. It does not say what the result must be at that input, since neither the code nor the mutant says which behavior is intended; the specification does. Any other expression (a member such as `items.count`, a call, a computation, two names, a hexadecimal, binary, octal or floating-point literal) keeps the general sentence. Verdicts, keys, the score, gates and the JSON reports are the same either way.

A pull request adds `if totalPrice >= 5_000 { … }`, and the tests use totals of 4,000 and 6,000. Before:

```
  Sources/Shop/Shipping.swift:3:19 [Survived] boundary `>=` -> `>`  (shippingFee(totalPrice:))
    No test input changes this value. Test the exact boundary and assert on the result.
```

After:

```
  Sources/Shop/Shipping.swift:3:19 [Survived] boundary `>=` -> `>`  (shippingFee(totalPrice:))
    No test input changes this value. Try totalPrice = 5_000, where `>=` and `>` differ, and assert on the result.
```

### The first findings in the comment

Below its table, the `comment` report repeats the first three rows (in the same order) with what a reviewer needs to act on them:

- the change (`` `>` -> `>=` ``), the stable key, and a `show` command that prints the mutant as a diff of its file. The command carries the run's `--root`, `--config` and operator options (`--enable-operator`, `--disable-operator`, `--arid`, `--max-switches-per-expression`), which decide which mutants exist;
- the evidence of reach, labelled as such. For a Survived with `coveredBy` (`--select-tests reach`): up to three of the tests that executed the mutated code in the run without mutants, and how many there are. Without that record the comment says that it was not recorded; it does not name tests from file names or from the selection. For a NotReached: the tests that the run without mutants ran (all tests of the scheme, those of `--only-testing`, or those that `--select-tests auto` or `impact` chose), none of which executed the code;
- one `run` command with an `--only` per key and the project arguments of the run ([`reproduction`](#the-json-report)), and the place to run it: the directory of the run in a checkout of the tested commit. A `pull_request` workflow tests GitHub's merge of the branch into its base; on the branch itself a key still matches as long as the code of its declaration is unchanged.

The commands are for a POSIX shell: a word with characters other than letters, digits and `_-./:=@%+,` is put in single quotes. Keys hold `(`, `:` and `<top>`, and a path may hold spaces. A code block's fence is longer than any run of backticks in it. A simulator that the run named by its UDID (the action passes `id=<UDID>`) is replaced by `id=<UDID of your simulator>`, with a line that says so. A report without `reproduction` (from an earlier version, or merged from shards started with different arguments) gets a sentence that names the arguments `run` still needs instead of a command.

### A run that evaluated no mutation

When a run ends normally with no mutant, the text, Markdown, comment and GitHub reports say so in one sentence, so that "0 mutants" with nothing survived is not taken for a pass:

- Every candidate in the selection was ignored: the count, the three most frequent reasons with their counts, the command `xcmutate list --show-ignored <files>` that lists each candidate with its reason (with the run's `--root`, `--config` and operator options, and the first three files), and the advice to choose a broader scope. With `--since` the command lists the whole files; add the run's `--since` to keep to the changed lines.
- Files that could not be mutated (a parse error, for example) are named with their reason; nothing is said about what they hold. Example, a file of generic collection code: `No mutation was evaluated: all 134 candidates in the selected files were ignored (inlinable-body 90, arid-call 31, implicit-return 12, …).`
- `--since` selected no Swift file, or the changed lines hold no place to mutate: a sentence of its own for each, without the reasons.

A run that was cut short before its first mutant says that it was interrupted, not this. One shard of a `--shard` run can be empty while the selection is not, and does not say it either.

### Declarations with survivors

The `text`, `markdown` and `json` reports also sum up the results per declaration (function, initializer, accessor, subscript, property): every declaration with at least one Survived mutant, in two kinds.

- **Pseudo-tested**: the tests reach the declaration, at least two of its mutants survived, and none was detected. The tests run this code and check nothing that the mutants change, which is often a missing assertion on a return value or a side effect. [Descartes](https://github.com/STAMP-project/pitest-descartes), an engine of PIT for Java, uses the same name.
- **Partly detected**: some of its mutants were detected and some survived.

These come first, then by the number of survivors. A declaration with a single Survived mutant and nothing detected is not listed: one gap says little about the rest of its code, and the mutant is in the list of gaps anyway. Each entry also counts the NotReached mutants (code of the declaration that no test runs) and those without a verdict (CompileError, RunnerError, NotActivated). Accepted mutants are left out, and Crash and Timeout count as detected, as in the scores.

Only the mutants of the run count. With `--since`, `--only`, `--max-mutants` or a run that was cut short, a mutant of the declaration that was not run could be detected; the reports say so beside the list, and the JSON report has `declarationsIncomplete: true`. A run with every mutant still covers only the operators that were on.

Declarations are told apart by file, name and line range, so overloads (`f(_ x: Int)` and `f(_ x: String)`, both named `f(_:)`) stay apart. Two declarations of the same name that start and end on the same lines are counted as one.

### Finding the stable key of a mutant

`accept`, `show`, `apply` and `run --only` take the stable key of a mutant. Each report gives it:

- `html`: select a mutant (its dot beside the line, or its code) and the bar at the top of the page shows its key with a **Copy key** button. When the browser does not let a file opened from disk write to the clipboard, the button selects the whole key, and the page says to copy it with Command-C or Ctrl+C. One click on the key also selects all of it. Two mutants on the same line each have their own key. A candidate that was not generated (`Ignored`, "not generated: …") has no key, and the bar stays hidden.
- `text`: the `key:` line under each gap. The text report goes to stdout (stderr when another format uses stdout), so it is gone once the terminal is closed unless it was written to a file with `--report text:<path>`.
- `json`: `results[].mutant.key` of every mutant. The `markdown`, `xcode`, `github` and `comment` reports give the key with the gaps they list.

For an HTML report written by an earlier version, or when the terminal output is gone, `xcmutate list --keys <file>` prints every mutant of the file with its key, without building or running tests. Give it the run's `--root`, `--config` and operator options (`--enable-operator`, `--disable-operator`, `--arid`, `--max-switches-per-expression`), and find the mutant by its line, operator and change: columns in the HTML report count UTF-16 code units and those of `list` UTF-8 bytes, so they differ on lines with other than ASCII characters. The key is the same only while the code of the file is the same as in the run.

### The JSON report

Top-level fields: `version`, `tool` (name and version), `startedAt` / `finishedAt`, `commit` (`sha`, and `dirty` for uncommitted changes, tracked or untracked; changes to the config file that the run read and to the config files at the root (`xcmutate.yml`, `xcmutate.yaml`, `xcmutate.config.json`), to its work directory and to the files it writes (reports, `--progress-file`, `--history`, `--write-impact-map`) do not count; `configChanged` is true when such a config file had uncommitted changes, which a checkout of the commit does not have), `root`, `scope`, `score`, `reachedScore`, `counts` per result kind, `durations`, `baseline`, `fileScores`, `shard` (with `--shard`: `index`, `count`, `candidates` and `candidatesDigest`, the SHA-256 of the sorted keys that were split) and `mergedShards` (in a report of `merge`: the number of shards), `declarations` and `declarationsIncomplete` ([above](#declarations-with-survivors); each entry has `file`, `declaration`, `lines`, `kind` `pseudoTested` or `partiallyTested`, and the counts `survived`, `detected`, `notReached`, `notEvaluated`), `files`, `results`, `ignored` (candidates that were not made into mutants) and `ignoredByReason`, `excluded` (files left out: `counts` per reason and `files`), `macroTargetFiles` ([files of macro targets](#files-of-macro-targets): each mutated file of a macro target with the target's name, also `macroTarget` in `fileScores`; absent when there is none), `skippedFiles`, `testSelection` (in a report of `merge` of shards whose `--select-tests auto` chose other tests, `chosenPerShard: true`: each mutant was run against the tests of its shard, and `onlyTesting` joins them), `generator` (the settings that decided which mutants exist: `operators …`, `arid …`, `excludeDeclaration …` and `maxSwitchesPerExpression …` entries, from the command line and the config file together, and `platform …`, the platform of the destination that decides the branches of `#if` that get mutants), `warnings`, and `interrupted`, `pendingKeys`, `resumedCount` for interrupted or resumed runs; `reuse` with `--reuse`; `acceptance` appears when accepted mutants are involved; `filesGiven` (whether files were given on the command line, also with `--since`; not in a report of `merge`); `retry` with [`--retry-unresolved`](usage.md#rechecking-the-gaps-of-an-earlier-report---retry-unresolved) (`report`, `earlierScope`, `earlierCommit`, `earlierToolVersion`, `earlierRoot` (when it differs from this run's), `gaps`, `counts` per outcome, `duplicateKeys`, `acceptedThen`, `notExaminedThen`, and `entries` with `key`, `file`, `earlierStatus`, `earlierLine`, `status`, `line`, `outcome`, `reason` and `killedBy`); `settings` when the config file gave run options or a default was used; `reproduction` (below).

`settings` records where the run options came from ([usage.md](usage.md#run-options-in-the-config-file-run-and-profiles)):

- `file` and `profile`: the config file and the profile (`--profile`, or `null`).
- `fromFile`: each key that the file gave, with its `value` and its `source` (`config` for the `run` object, `profile <name>` for a profile). It holds only values of the file.
- `overriddenByCommandLine`: the keys of the file that the command line replaced.
- `defaults`: each key whose value came from neither the command line nor the file, with its `value` and `source`. Today this is only `destination` with the source "the default of the GitHub Action" (`platform=macOS`, when the action runs a profile without the input `destination` and neither the profile nor `run` names one). Absent when no such value was used.

`reproduction` holds what `show`, `apply` and `run --only` need to find the run's mutants again and to build and test as the run did:

- `mutantArguments`: `--root`, `--config` and the operator options, as given on the command line.
- `projectArguments`: `--workspace`, `--project` or `--package`, `--runner`, `--scheme`, `--destination`, `--test-plan`, `--only-test-configuration`, `--only-testing`, `--skip-testing`, `--build-arg`, `--test-arg`, `--prepare` and `--keep-warnings-as-errors`. A value from the `run` object of the config file is left out, because the file gives it again; a value from a profile is written out, so that the command does not also take the profile's gates and limits. A destination `id=<UDID>` is replaced by a placeholder.
- `directory`: where the run was started, relative to the root (`""` for the root); the relative paths in the arguments are relative to it. Absent when the run was started outside the root.
- `replaced`: one sentence for each value that another machine has to supply. Absent when there is none.

It is absent in reports of 0.18.0 and earlier, and in a merged report whose shards differ in it.

Each entry of `results` has `status`, `detail`, `durationSeconds`, `attempts`, `killedBy` (the failing tests of the run that gave the verdict; a run stopped at its first failing test names one test, and a mutant detected by the suites that it ran first ([usage.md](usage.md#--select-tests-reach)) names only tests of those suites; other tests may detect it too) and `mutant`: the stable `key`, the numeric `id`, `file`, `start` / `end`, `operator`, `original` / `replacement`, `originalExpression` / `mutatedExpression` and `enclosingDecl`. With `--select-tests reach` an entry also has `selectedTests` and `coveredBy`.

With `--shared-process`, an entry has these fields:

- `sharedProcess` is `true` if the verdict comes from a process that ran several mutants (Killed, Timeout, or Survived with `--trust-shared-survivors`), and `false` if the mutant was run in a separate process.
- `killedBy` holds the failing tests as the driver in the test process reported them (at most 20 per unit).
- `directLaunch: true` marks a survivor that was confirmed in a new process started by the tool itself.

With `--launch-directly` (experimental), `directLaunch: true` marks a result that came from the mutant's run in a process started by the tool; a result without it came from a run under `xcodebuild`. `durations.launchDirectly` has `driverSeconds` (compiling the driver), `validationSeconds` (the run without mutants that checked the tool's process against the baseline; with `--workers`, the sum of each worker's check), `runs` and `runSeconds` (the mutants' runs in such processes), `runsByWorker` (with `--workers`: those runs by worker number), `killed` and `survived` (those that gave the verdict), `fallbacks` (runs made again under `xcodebuild`, by reason: `no result`, `timeout`, `not activated`, `test count`, `unclear failure`), `directControls` (runs without mutants between mutants in such processes) and `unavailable` (why the option was not used, or why the tool stopped starting processes). The same numbers are printed in one line at the end of the mutant phase.

With `--remove-crash-reports`, `durations.crashReportCleanup` is the sentence that the text report prints about the crash reports that were moved and left.

`durations` has `mutantPhaseSeconds` (wall-clock time of the mutant phase), `workers`, and `sharedProcess` with these counters:

| Field | Meaning |
|---|---|
| `processes`, `seconds` | The shared processes and their time |
| `killed`, `passed` | Mutants killed there, and mutants whose tests passed there |
| `alone` | Mutants run in a process of their own, the confirmations of `passed` included |
| `trustedSurvivors` | Whether `--trust-shared-survivors` was on (survivors reported without a second run) |
| `units` | Unit-test targets × test-plan configurations |
| `directProcesses` | Shared processes started by the tool |
| `confirmedDirectly` | Survivors confirmed in a new process started by the tool; not counted in `alone` |
| `pausedAlone` | Mutants run alone while shared processes were paused |
| `killedInsteadOfAlone` | With several units: of `killed`, the mutants that one unit could not run (switch evaluated before the tests or unequally often there) and that another unit detected. Without that detection they would have been run alone against all tests |

With `--reuse` an entry that was not run has `reused: true` (always Killed; `killedBy` names the unchanged tests that killed it earlier, `detail` the run it comes from, and `narrowedOnly` and `selectedTests` are those of that run), and the report has `reuse`: `reusedCount`, `storedCount` (Killed results kept for later runs) and `refusal` (why nothing was taken over, when nothing was).

A mutant has two identifiers. The numeric `id` is only valid within one build. The stable key does not depend on line numbers; it is built from the file, the path of enclosing declarations and a hash of their signatures, the syntactic path inside the declaration, the operator, the original text of what is rewritten and the mutated text ([usage.md](usage.md#accept) says what changes it). Use the key for `--only`, `accept`, `--baseline-report` and `--retry-unresolved`. The report records the scheme of its keys in `keyVersion` (currently 2).

More fields, by what they describe:

| Topic | Fields |
|---|---|
| What `--confirm-kills` cost | `durations.confirmation`: `controlRuns`, `controlSeconds`, `repeatedRuns`, `notConfirmed`, `runAgainAlone`. With `--confirm-kills restore`: `restoredStates` (runs without mutants replaced by putting the snapshot back) and `restoreFallbacks`. With `--select-tests reach`: `recheckedSurvivors` and `recheckedDetected` (mutants that passed their narrowed tests and were run against all selected tests, and how many of them that run detected). With `--confirm-kills full`: `detectionsRunAgainstAll` and `detectionsNotConfirmedByAll` |
| Where the time went | `durations.breakdown`, also one line at the end of the run and in the text report (`time of the mutant phase and the final baseline 3h32m: mutants run alone against all tests 1h58m (7: 4 evaluated before the tests, 3 evaluated unequally often); …`). The parts that are as long as runs of the tests: `startupRunSeconds` / `startupRunProcesses` (the two runs without mutants at the start of shared processes), `wholeSelectionSeconds` / `wholeSelectionMutants` / `wholeSelectionReasons` / `wholeSelectionStopped` (the last: those Killed by a run stopped at its first failing test; mutants run by themselves against all selected tests: `launch` = evaluated before the tests started, `uneven` = evaluated unequally often in two runs, `allSuites` = the suites of the tests that reach it are all the suites, so narrowing to them is the whole selection ("reached by every suite" in the line), `unnarrowed` = the tests that reach it are not known for certain ("tests not known"), `selection` = no narrowing asked for), `ownTestsSeconds` / `ownTestsMutants` (by themselves against their own narrowed tests: after a crash or a hang, for a confirmation), `recheckSeconds` / `recheckMutants` (survivors of narrowed tests, and `--confirm-kills full`), `controlSeconds` (runs without mutants between mutants), `finalBaselineSeconds`, `lostProcesses` (shared processes lost to crashes or hangs), and `otherSeconds` (the rest: mutants inside shared processes, starting processes). With several workers, `workers` is their number, and the part of each time that fell while they ran side by side is its time summed over the workers, divided by the time the workers were there for (their number, when none was dropped) and multiplied by the time side by side; what ran alone after them is taken as measured. The parts never add up to more than `totalSeconds` (the wall-clock time) |
| `--shared-process auto` | `durations.sharedProcessChoice`: `used` (whether shared processes were used), `mutants`, `launchSeconds`, `startupRunSeconds`, `secondRunSeconds` (when the second run at the start runs only the mutants' suites), `units` (the numbers the choice was made from) and `reason` (the choice in one sentence, also in the text report) |
| Runs stopped at the first failing test | `stoppedAtFirstFailure: true` on a Killed that comes from a run of all selected tests that the driver stopped at its first failing test (`--shared-process`, unless `--no-stop-at-first-failure`); its `detail` says how many of the tests had run ([usage.md](usage.md#running-faster)) |
| Shared processes | `durations.sharedProcess.withoutStartupRuns` (shared processes that did not repeat the two runs without mutants), `narrowedStartupRuns` (shared processes whose second run without mutants at the start ran only the suites of their mutants) and `timedOut` (mutants reported as Timeout from a shared process) |
| Results that rest on narrowed tests | `narrowedOnly: true` on a result: the verdict rests on the narrowed tests alone. On a Survived (only with `--no-recheck-survivors`), the mutant passed the tests that reach it and was not run against the others. On a Killed, Crash or Timeout (the normal case with `--select-tests reach`; not with `--confirm-kills full`), the tests that reach the mutant detected it |
| Test selection | `testSelection.mode` `impact` with `testSelection.impact`: `commit` (of the map), `changedFiles`, `suites` (how many were chosen; absent when the whole selection ran), `newSuites` (suites of changed test files that the map did not know), `fallbackReasons`. `testSelection.narrowedMutants` and `testSelection.unnarrowedMutants` (with `--select-tests reach`: mutants run against their narrowed tests, and against the whole selection), `testSelection.allSuitesMutants` (of the latter, those whose reaching suites are all the suites; their reaching tests are in `coveredBy`), `testSelection.skipTesting`, `testSelection.unmatchedFiles`, `testSelection.recheckSurvivors` (whether survivors of narrowed tests were rechecked), `testSelection.survivedNarrowedOnly` and `testSelection.detectedNarrowedOnly` (how many results of each kind are marked), `testSelection.detectedNarrowedOnlyShared` (how many of the latter were detected inside a shared process), `testSelection.reachUnavailable` (`true` in a run on Linux, where `--select-tests reach` is not available) |
| Compile errors | `collateral: true` on a CompileError that was removed with its whole declaration |
| Why a mutant survived | `infection` on a Survived: `notInfected` or `infected`, and `infectedBy` on some `infected` ([below](#why-a-mutant-survived)) |
| Scope | The scope `files` when the files were named on the command line |
| The change since an earlier run | `scoreChange` with `--history`, when the file has a comparable earlier run: `previous` (`finishedAt`, `commit`, `score`, `mutants`), `points` (this score minus that one, in percentage points), `mutants`, and for two samples `withinSampleNoise` ([ci.md](ci.md#the-score-over-time)) |
| Samples and time limits | `sampling` (`limit`, `candidates`, and `omittedKeys`: the stable keys of the mutants that were left out) when `--max-mutants` left mutants out, and `scoreInterval` (`low`, `high`, `confidence`): the range in which the score of the whole selection lies with 95 % confidence ([ci.md](ci.md#keeping-a-run-inside-a-time-budget)); absent when the sample was cut short. `timeLimitReached: true` when `--time-limit` cut the run short (`interrupted` is true as well, and `pendingKeys` lists what was not run) |

Columns in `text`, `json`, `agent`, `xcode` and `github` count UTF-8 bytes. The `stryker` and `html` formats use UTF-16 code units, as their schema requires.

### Why a mutant survived

A Survived says that no test failed. With `infection`, the report also says which of two things is missing:

| `infection` | What the tests did | What to do |
|---|---|---|
| `notInfected` | The tests run the expression, but its mutated version never had a value different from the original one | Add an input for which the two differ: the exact boundary, the operand that decides, the other case. If no input can make them differ, the mutant is equivalent |
| `infected` | In some test the mutated version had a different value, and no test failed | Assert on the result that the value leads to (return value, state, output). If the different value cannot change any result, the mutant is equivalent |

The text, `github`, `comment` and `xcode` reports put this into their next-step sentence ("No test input changes this value. …", "A test input changes this value and no test fails: …"), and the text and markdown reports count both kinds. The `agent` report has `infection` on the gap and `fixes.notInfected` / `fixes.infected`, the `html` and `stryker` reports put it into `statusReason`.

How it is known: after every verdict and the final baseline, the tests that reach these survivors run once more with every mutant off, and the switch of such a mutant computes the mutated value next to the original one and records whether they differ ([how-it-works.md](how-it-works.md#infection-after-the-verdicts)). Up to the first evaluation in which they differ, a run with the mutant on does what a run without mutants does, so this run answers the question for the mutant's run too. Nothing that decides a verdict, a time limit or a selection of tests comes after it, so the verdicts are the same with and without it.

It is known for mutants whose value always differs (`==` ↔ `!=`, a removed `!`, a flipped `true`), which are `infected` once they survive, and for expression mutants whose mutated version can be computed once more without effects: names, member accesses, literals, comparisons, `&&`, `||`, `!`, `?.` and `min` / `max`. It is absent for statements, for expressions with other calls, subscripts, `!` unwrapping, `try`, `await`, arithmetic or closures, for `&&` ↔ `||` and the removal of a right operand (the mutated version evaluates an operand that the original may skip, which can unwrap a nil implicitly unwrapped optional), for a kept left operand or another non-constant mutated version when the original has calls (they run before the mutated version is computed and may change what it reads), for values that cannot be compared exactly (the comparison takes `Bool`, the integer types, `Double` and `Float` by bit pattern, so that -0.0 and 0.0 differ, `String` by its UTF-8 bytes, and optionals of these; a value of another type leaves the mutant unknown), for a returned value whose type cannot be copied as far as the file shows (the return type spells `~Copyable`, or names a type or associated type that the file declares `~Copyable`, a type alias of one, a generic parameter constrained `~Copyable`, or `Self` in such a type; the comparison needs a copyable value), inside initializers, with `--time-limit` (the extra run could exceed it), and with `--no-record-infection`. A computed property with effects of its own, or one that gives another value each time it is read, is read once more in that run; it can then record a difference that comes from the second read, and such a mutant is reported `infected` where it may not be. If the run does not pass, the survivors carry no `infection` and the warning `infectionCheckDropped` says so. It costs one run of the tests that reach the observed survivors.

`infectedBy` names, on an `infected` Survived whose value was compared (not one whose value always differs), one test while which the difference was observed: the test was running when the comparison first found another value. That test already gives the code an input for which the change matters, so it is the place to add the assertion. It does not say that a result the test checks changed. It is there only with `--select-tests reach` and the xcodebuild runner (not `--runner swiftpm`): that run then writes the lines of the tests and a mark of the first difference of each switch into one trace, in the order in which they happened, as the baseline of `--select-tests reach` does (the baseline passed with that trace, and no test runs more often for it). The comparison stops at the first difference, so the field names that test and no other, and it is not a list of every test that would show one. It is absent whenever the trace does not show the test for certain: when the difference came before the first start line in the trace (the trace begins at the first switch that a process evaluates, so the start of the test running then is missing) or between tests, when a test's end line is missing or another test's line is inside it, when something was printed onto a test's line, when a test name starts more than once in the trace, when the Swift Testing run of the process may have overlapped its XCTest tests (a line of Swift Testing before XCTest's outermost suite ended, or a Swift Testing run whose start line is missing), when a second process began to write before the tests of the first had ended or an earlier process wrote again while a later one ran (then neither, nor any later one, names a test), when the mark came from another process than the test's (each mark carries the process ID), and when the run did not pass. A test that leaves work running after it ends (a timer, a background queue) can make that work's difference fall into the next test, which is then named. If the run with that trace does not pass (a test that reads its own standard error can fail when the trace starts inside it), it is made once more without the trace, and no test is named. `infection`, the verdicts and `coveredBy` do not depend on it.

### Files of macro targets

A macro target of a Swift package (`.macro(...)` in `Package.swift`) is run by the compiler as a plugin when it expands the macros of the code under test. That plugin is a build of its own in which every mutant is off, so a mutant in the target changes nothing in the expanded code of the library or the tests. It takes effect only where a test calls the macro implementation in the test process, which is what macro-expansion tests do (`assertMacro` of swift-macro-testing, `assertMacroExpansion`). Its verdict therefore says whether the expansion tests detect the change:

- Killed: an expansion test failed. Survived: the expansion tests ran the mutated code and none failed; a test of the code that uses the macro could still have failed on the changed expansion, but it never sees it.
- NotReached: no expansion test runs this code. Tests that only use the macro do not reach it. Expansion tests usually run only on the host platform: the test target of Xcode's macro template compiles them only where it can import the macro target and skips them elsewhere, so on a simulator destination the mutants of the target are NotReached although such tests exist. Run them with a macOS destination or `--runner swiftpm`.
- A change whose expansion would not compile is judged by the expansion tests, not reported as CompileError.

The tool finds these files without running anything: a mutated file belongs to the package of the nearest directory above it that holds a `Package.swift`, and a macro target is a call `.macro(name: "…")` in that manifest or a `Package@swift-….swift` variant, whose sources are in its `path:` or in `Sources/<name>` (also `Source`, `src`, `srcs`), narrowed by `sources:` and `exclude:`. A target whose name, path, sources or exclusions are not string literals is not found, nor a library target that a macro target uses for its implementation.

The reports mark them: the warning `macroTarget` names the targets, their files and how many mutants they have; the per-file lines of `text` and `markdown` add "macro target <name>: expansion tests only"; `json` has `macroTargetFiles` (file to target) and `macroTarget` in `fileScores`; `html` and `stryker` add it to `statusReason`; `agent` has `macroTarget` on the scope and `fixes.macroTarget`. The next step of a gap asks for an expansion test. To leave the files out, add the target's directory to `exclude` ([configuration.md](configuration.md#which-files-are-mutated)).

### Status mapping for `stryker` and `html`

| xcmutate | mutation-testing-elements |
|---------------|---------------------------|
| Killed, Crash | `Killed` (Crash is noted in `statusReason`) |
| Timeout | `Timeout` |
| Survived | `Survived` |
| NotReached | `NoCoverage` |
| CompileError | `CompileError` |
| RunnerError, NotActivated | `RuntimeError` (could not be run; not in the score; the status and its detail are in `statusReason`) |
| Accepted, ignored candidates | `Ignored` (not in the score; the reason is in `statusReason`) |
| Not run because of an interrupt | `Pending` |

Every status of the schema can occur, and the report validates against [mutation-testing-report-schema](https://github.com/stryker-mutator/mutation-testing-elements/tree/master/packages/report-schema) 3.9.0: on 2026-12-21 a report with each of the statuses above, and the report of a run of `Fixtures/LogicKit` (`--runner swiftpm`), were validated with Ajv against the JSON Schema of that package. Any tool that reads the schema can read the report, the [Stryker Dashboard](https://stryker-mutator.io/docs/General/dashboard/) included. Uploading it to the dashboard needs an account and an API key of the dashboard, and has not been tried.

## The progress file

`--progress-file <path>` writes what the run is doing while it runs, one JSON object per line ([JSON Lines](https://jsonlines.org)). A program, a CI job or a coding agent can follow it without reading the lines meant for people. The file is new for every run; with `--resume` the lines are appended. The action writes it as `progress.jsonl` next to the reports and uploads it with them.

Every line has `version` (currently 1), `event` and `time` (ISO 8601, UTC). Within a version, fields may be added; a field is not removed or given another meaning without a new version. The version is that of this file only: the report for agents (`--reporter agent`, version 7) and the JSON report (version 2) have their own.

| `event` | When | Other fields |
|---|---|---|
| `phaseStart` | A phase begins: `work copy`, `build` (again for a rebuild without mutants that do not compile), `baseline`, `workers` (creating the simulators of `--workers`, and preparing the runs of mutants after them), `mutants`, `final baseline` (once the runs of the mutant phase are over: the run without mutants on each destination where the last run did not pass, and the baseline again on the others), `infection` (the run that records [`infection`](#why-a-mutant-survived)) | `phase` |
| `phaseEnd` | A phase ends (when the next begins, or at the end of the run) | `phase`, `seconds` |
| `heartbeat` | Nothing has been printed for a minute; the same line goes to standard error (`build: still running after 3m00s (812 source files compiled so far)`) | `phase`, `seconds` (since the phase began), `hint` when something can be seen of its progress: the source files compiled so far (with `--runner swiftpm`, the build steps of `swift build`'s last `[n / m]` line), the tests that ended so far, the mutants that have a result, how far a shared process is in its runs without mutants at the start, and what still runs: a run without mutants, a shared process that has not ended after its last result, or the runs alone of the mutants that timed out or were detected while several workers ran side by side (`mutants: still running after 70m08s (76 of 76 mutants have a result; shared process 12 has not ended yet)`) |
| `mutant` | A mutant has its result | `index` and `total` (as in `[3/33]`), `id`, `key`, `file`, `line`, `operator`, `status` (as in the JSON report), `seconds`, `how` (where the verdict came from, as in the line on standard error: `shared process 1`, `alone: …`, or empty), `remainingSeconds` and `remainingReliable` (the estimate of the time left; false when it is still partly a guess, printed as "roughly") |
| `message` | Every line that the tool prints to standard error while it runs, warnings among them | `text` |
| `runEnd` | The run is over, also when it stopped early | `exitCode` ([Gates and exit codes](#gates-and-exit-codes)); `message`, when the code is not 0: why (wrong options, the gates that failed, what made the report incomplete, why the run stopped) |

A file that ends without `runEnd` belongs to a run that is still going, or to a process that was killed.

The heartbeat comes after a minute without any other line: often enough that a run does not look stopped (the build of a large app printed nothing else for eight minutes), and at most sixty extra lines in an hour.

## Warnings

Warnings appear on stderr, in the text report and in `warnings` of the JSON reports. Read them before the score: a run with many unevaluated mutants has a score that means little.

| Kind | Meaning |
|------|---------|
| `testSelectionFallback` | `--select-tests auto` found no test file for at least one mutated file (the message names them) and ran all tests (or `--only-testing`) |
| `reachSelectionUnavailable` | `--select-tests reach` could not attribute reach to tests with certainty; nothing was narrowed. Results are valid, the run was slower |
| `noReach` | The baseline reached no switch at all: the tests do not run the code, or the test process cannot write the trace file |
| `runnerError` | Some mutants could not be evaluated |
| `notActivated` | Some mutants passed without an activation record |
| `stateLeak` | After the run of the mutant named in the message (`key`: the mutant of the last run that did not pass), the tests failed once without mutants: that run left state behind (a file, UserDefaults, a database). The tests were run again without mutants until they passed, so the state was not counted as a detection of the next mutant; make the test clean up also when it fails. When files had appeared in the work copy since the baseline, the message names them and says what was seen: with one worker, that they were removed, that they could not be removed, or that they appeared after the last removal; with several workers, that they are still there (nothing is removed). Also: the final baseline failed or ran a different number of tests (with `--confirm-kills none`, or after a mutant whose tests passed) |
| `dependentTests` | With `--select-tests reach`: the named suites do not pass when they are run by themselves without mutants, although they pass in a run of all tests (they need what other tests leave in the process). Their mutants were run against all selected tests, and no failure of these suites alone was counted as a detection. The results are valid; the run was slower for those mutants |
| `unconfirmedKill` | A mutant failed once and passed when run again right after the tests had passed without mutants. It is reported as Survived. The run is repeated for a Crash, for any failure with `--confirm-kills all`, and for a recheck of a survivor (`--select-tests reach`) in which only tests of suites that do not reach the mutant failed |
| `sharedDestination` | Several workers run on one destination (macOS); what they detect side by side is run again alone at the end |
| `workersAboveMachine` | `--workers` asks for more simulators than the Mac carries at once (one per four cores and eight GB); the verdicts are not affected, but the run can take longer than with fewer workers |
| `workerPrivacy` | `--workers` created simulators, and the privacy settings of the first simulator for the app under test could not all be given to them (what `simctl privacy` cannot set, or a database that could not be read). A permission dialog there can stop shared processes and fail tests; a worker whose tests do not pass without mutants is not used |
| `testFilterUnmatched` | An `--only-testing` or `--skip-testing` value matches no test, as far as the baseline shows: its first part is not a test target of the run (the message names them), an `--only-testing` value matches no suite that ran, or the tests of a `--skip-testing` target or suite still ran. `xcodebuild` and `swift test` pass over such a value without a word, so the run used more or fewer tests than meant. An `--only-testing` value that a `--skip-testing` value overlaps is not checked, since the skip may have left its tests out: `Target/Suite/test()` and `Target/Suite/test` count as the same test, and so do `Target/check()` and `Target/check` for a Swift Testing function outside a suite with `--runner swiftpm` only (the pattern of `swift test` for `Target/check` matches `check()`; `-skip-testing:Target/check` of `xcodebuild` leaves `check()` in). When the baseline fails, times out or runs no test, its error names these values (after one that broke off, only the targets are checked). Not checked: a `--skip-testing` suite or test that does not exist in a target that does (what was left out is not in the result), a `Target/Suite/test` whose suite exists, and the suites of a target whose tests xcresulttool does not assign to suites or that ran under a bundle name the `.xctestrun` file does not give |
| `testPlanChoice` | The scheme has several test plans and `--test-plan` was not given: which `.xctestrun` file was used, and which were not |
| `launchDirectlyUnavailable` | `--launch-directly` was not used, with the reason (more than one destination, workers sharing one simulator, not an iOS simulator, not one app-hosted unit-test target, tests in random order, or shared processes in use). Results are valid; every mutant ran under `xcodebuild` |
| `sharedProcessUnavailable` | Shared processes were not used, with the reason (a UI test target in the selection, tests that do not pass twice in one process, test counts that do not add up to the baseline's, a driver that did not start). Results are valid; every mutant ran in a separate process |
| `restoreCalendarNotPassed` | `--confirm-kills restore`: tests failed in the run without mutants right after putting the snapshot back, when the only difference from the snapshot that the comparison saw was a calendar of holidays that the system added later; with the tests that failed. The cause may be that calendar, state that the last run left outside what is put back and compared (the warning names its mutant), or a test that does not give the same result from the same state. The calendar is not taken into the snapshot for the rest of the run, and while it is there, the runs without mutants after failing runs are made as with `auto`. Results are valid. A snapshot taken on a simulator that has had its calendar of holidays for a while avoids this |
| `restoreUnavailable` | `--confirm-kills restore` cannot be used (macOS, tests without a host app, several workers, the snapshot could not be taken), with the reason; the runs without mutants are made as with `auto`. Results are valid |
| `restoreFellBack` | `--confirm-kills restore`: how many times putting the snapshot back could not stand for a run without mutants (it failed, or state that it does not cover differed), with the reasons; the tests were run instead. Results are valid. `pasteboard` means that a test (or a program in the simulator) changed it: what the simulator takes from the Mac's pasteboard is not compared, and a reading that differs is read again after waits of 7 seconds in all before it counts (once per value in a run; [usage.md](usage.md#failures-caused-by-state-left-behind) says which later reading stands for the snapshot). The warning then ends with what was on the pasteboard when it still differed (up to three different ones), without its text: the number of items, how many came from the Mac, the types of the others (not those of the Mac's items), and whether `simctl` answered. `the system added a calendar of holidays after the snapshot` means that all the tests were run once in that state, after which the calendar is part of the snapshot when they passed. When Calendar differed otherwise, the warning ends with its numbers in the snapshot and then (`The Calendar when it differed: items 3 → 4, calendars of holidays 1 → 1, other subscribed calendars 0 → 0`, up to three) |
| `impactSelection` | `--select-tests impact`: how many suites the map chose, from which commit, for how many changed files. The results hold among these suites |
| `impactFallback` | `--select-tests impact` ran the whole selection, with the reasons (a changed file that the map does not cover, a test helper, a map that cannot be used) |
| `impactMapDirty` / `impactMapNotWritten` | `--write-impact-map`: the map was written from a working tree with uncommitted changes (it names up to three of the changed paths) / could not be written, with the reason |
| `randomTestOrder` | With `--shared-process`: the `.xctestrun` file asks for the tests in random order (`TestExecutionOrdering`), so a mutant that runs by itself against all selected tests is run to the end under `xcodebuild`, not stopped at its first failing test by the driver, which runs the tests in an order of its own. Results are valid |
| `directLaunchUnavailable` | With `--shared-process` or `--launch-directly`, the tool stopped starting the test host itself and let `xcodebuild` start it, with the reason (the process ended or ran out of time before or during the runs without mutants, the tests did not pass, or ran in another number, in a host that the tool started), that the results are not affected, the lines of the host's output that say why it stopped (the reason that `xctest` gives, the dynamic loader's, an uncaught exception's; otherwise its last lines), the test that had started last, the cause when it is a known one (tests that use `XCTContext.runActivity` where XCTest does not let the tool allow activities; a test that sent the app to the background, where a host started by the tool is suspended and ended; such a host is stopped once the app has stayed in the background for 10 s, not at the time limit), how the process ended according to the simulator's log, with the meaning of the termination code where Apple documents it (`0x2182bad2`: a background task did not complete in time), and the directory under `<work-dir>/logs` that holds the host's output and the launch record ([usage.md](usage.md#running-faster)). Results are valid, the run was slower |
| `reuseStore` | The results for `--reuse` could not be written; the next run takes nothing over |
| `workerDropped` | A destination (the only one, or a worker of `--workers`) was not used, or not used any further: the tests did not pass on it without mutants (at the start, or after a mutant's run, three times in a row). The message says what each of those runs showed (the tests that failed; for a run without a result, the test that was running when it ended), where the logs are, where a picture of the simulator's screen was saved, files that appeared in the work copy since the baseline (removed, or still there), and what to check (first: a system dialog on the simulator, such as a permission request). The results that exist are valid; mutants that no destination could run are RunnerError, are not in the score, and make the run end with exit code 7 |
| `moreInFirstRun` | Mutants were run alone against all selected tests because the first run without mutants at the start of a shared process evaluated their switches more often than the second, which evaluated them at least once. In an app-hosted test target this is usually the app's first rendering of a screen that calls the code; a root view that shows nothing while tests run lets these mutants be judged in shared processes ([speed.md](speed.md#a-host-app-that-draws-its-screen)). A value computed once per process from code that the tests also call looks the same. The verdicts are not affected |
| `hostEndsInTests` | Two or more processes started by the tool ended without a result while a test of the same class was the last that had started. The runs were made again and the verdicts stand; the message names the class and the records kept (`logs/direct-*`, with crash reports). Look for a crash in those tests themselves or in their set-up and tear-down |
| `possibleStateLeak` | A process ended without a result directly after a mutant's run that did not pass. That run may have left data of the app on the destination (files, a database, settings). The run was made again, and no verdict depends on it; the message names the mutant |
| `acceptedButKilled` / `staleAccepted` | An accepted mutant is detected now / no longer exists. Remove it from `xcmutate.accepted.json` (the warning names the key) |
| `unknownKey` | A key given to `--only` matches no mutant. Keeps a gate from passing |
| `onlyFileNotMutated` | `--only`: the file of a key is not mutated because its path goes through a symbolic link to a directory, it is a symbolic link to a file outside the root that git does not list, or it is not a regular file of UTF-8 text. Its keys get `unknownKey` |
| `excludedChangedFile` | A file in the diff was excluded from mutation |
| `excludedTestCode` | A file outside the test directories imports a test framework and was excluded as test code |
| `sinceWholeFile` / `sinceUnknownPath` / `sinceNothingMutated` | `--since`: a file whose changes git hides counts as changed in every line / the diff names a path that does not exist / Swift files changed and none is mutated, with the reason |
| `skippedFile` | A file was not mutated because the tool's parser rejects it (the message says what that means). Shown on stderr and in every report. Keeps a gate from passing |
| `disableComment` | A disable comment names an unknown directive or operator, or a known directive does not start its comment ([configuration.md](configuration.md#disable-comments)). Such a directive disables nothing. Also printed before the run |
| `config` | The config file has an unknown key |
| `interrupted` | The run was interrupted; results are partial |
| `gateDecided` | `--stop-when-gate-decided`: the run stopped because the gates' result could no longer change; the message says how. `pendingKeys` lists the mutants that were not run. Results are valid; the score is that of the mutants that were run |
| `timeLimit` | `--time-limit` was reached; results are partial, and `pendingKeys` lists the mutants that were not run. Keeps a gate from being confirmed |
| `shardStopped` | `merge`: a shard reached its time limit while another shard was interrupted. The merged run counts as interrupted (exit code 130); the message names the shard that reached its limit and how many of its mutants were not run |
| `shardBaselinesDiffer` | `merge`: the shards' runs without mutants did not run the same tests (shards on destinations that run other tests, or `--select-tests auto`, which chooses the tests of each shard for the files of its own mutants); the message gives each shard's counts and the cause. The merged report has no `baseline`, and the verdicts of each shard rest on that shard's own baseline |
| `sampled` | `--max-mutants` left mutants out: the report covers a sample, chosen by stable key |
| `survivorsNotRechecked` | `--no-recheck-survivors`: some mutants are reported as Survived after passing only the tests that reach them (`narrowedOnly`). A test that reads state left by another test could still detect them |
| `infectionCheckDropped` | The comparison that records `infection` made the build fail, and the build was repeated without it for the mutants named in the message (or for all); or the run that compares values did not pass. Those Survived carry no `infection`; the verdicts are not affected |
| `macroTarget` | Mutated files lie in macro targets (the message names the targets, the files and the number of mutants). Their mutants take effect only in macro-expansion tests, not in the compiler's expansions of the code under test, so their verdicts are those of the expansion tests ([Files of macro targets](#files-of-macro-targets)) |
| `limitsNotInUse` | The limit until the first test and the limit for one test are not in use, because no output of the baseline showed when its tests start. A mutant that hangs the start of the host or one test is waited for with the limit of the whole run. The stop at the first crash is in use |

## Gates and exit codes

Without a gate option, `run` exits with 0 when it completes, whether mutants survived or not. The exception is a run in which some mutants could not be run (RunnerError, NotActivated): it ends with exit code 7 even without a gate (below).

| Option | Fails when |
|--------|-----------|
| `--fail-on-survived` | Any mutant is not detected (Survived or NotReached; Accepted does not count) |
| `--fail-under <percent>` | The overall score is below the value (passes when there is no mutant to score) |
| `--baseline-report <earlier JSON report>` (alias `--baseline`) | A mutant is not detected now and was not among the undetected mutants (Survived, NotReached, Accepted) of the earlier report, matched by stable key. The rules are below |

`--stop-when-gate-decided` stops the run as soon as the result of the requested gates cannot change, whatever the mutants still to come give: the first mutant that `--fail-on-survived` counts, the first new gap of `--baseline-report` in a file that the earlier report examined, or a score that cannot reach `--fail-under` even if every mutant still to come is detected (failed), or stays at it even if none is (passed; only when `--fail-under` is the only gate). It counts the mutants that the final report scores: the Killed that `--reuse` took over and the results that `--resume` took from the run being resumed are counted with those of this run. Once no mutant is left to run, the run is not stopped; the gates of the final report decide. The run is cut short like one that `--time-limit` cut short: the report covers the mutants that have a result, `interrupted`, `gateDecidedEarly: true`, `gateDecision` (how it was decided) and `pendingKeys` say so, the warning is `gateDecided`, and `--resume` can go on. The exit code is the gate's result: 3, 4 or 5 when it failed, 0 when it passed. A pull request in CI often needs only that result; a failing one ends at its first gap, which is usually long before the last mutant.

`--baseline-report` suits pull requests better than a global threshold, because it fails only for new gaps. Its rules:

- Pass a JSON report produced on the main branch by a run of whole files. A report made with `--since` or `--only` is refused (exit code 64), because it knows nothing about any other mutant.
- A report of a sample (`--max-mutants`), or of a run that `--time-limit` cut short, is accepted, because it lists what it did not examine.
- Not counted as new: mutants in files that existed at the earlier report's commit and that the earlier run did not mutate (a warning says how many), and mutants whose state the earlier report does not know (not run because that run was interrupted, RunnerError, NotActivated; stderr says how many). Also the undetected mutants in the bodies of `@inlinable` declarations (`"inlinable": true` on the mutant), in files that the earlier run examined, when the earlier report has no `"inlinableBodies": true`: versions before it left those bodies out, so their report does not know these mutants (a warning says so). Make the earlier report again with the new version for the stricter gate.
- Counted as new: the gaps of a file that did not exist at the earlier report's commit, and, when the report names no commit, of any file that the earlier run did not examine. The gaps of a renamed file are new too, since a key holds the path. When the report's commit is not in this clone (a shallow clone, another repository), whether such a file is new cannot be told: the gate cannot be confirmed (exit code 7), and the warning says to fetch the history (`fetch-depth: 0` with `actions/checkout`).
- A file that is not a JSON report of this tool, or whose stable keys follow another scheme than the tool's (`keyVersion`), is refused with exit code 64.
- A mutant that the earlier sample left out keeps its key only while its code is unchanged. Once the code changes, it is a new mutant and counts.

Exit codes of `run`:

| Code | Meaning |
|-----:|---------|
| 0 | Completed; every mutant that was due could be run, and every requested gate passed. Also: `--time-limit` was reached and no gate was requested; or `--stop-when-gate-decided` stopped the run because `--fail-under` could no longer fail |
| 1 | An error that the tool did not expect (a report that cannot be written, a defect). The message says what |
| 2 | Stopped by an error of the tool or the infrastructure: the project does not build, `--prepare` failed, static verification failed, the canary failed, `--resume` was refused, the work directory is not usable or in use (`[work-dir]`), none of the `--only` keys names a mutant (`[only]`), a file cannot be read (`[read]`), `--time-limit` was reached before the first mutant (no report). stderr names the step (`[build]` …) and the log file |
| 3 | `--fail-on-survived`: undetected mutants exist |
| 4 | `--fail-under`: the score is below the threshold |
| 5 | `--baseline-report`: undetected mutants that the earlier report does not have |
| 6 | The tests fail without any mutant, or no test ran (`[baseline]`). Fix the project |
| 7 | Not everything could be examined. **With or without a gate**: mutants could not be run (RunnerError, NotActivated). **With a gate**, also: something the gate needs is missing. The details are below |
| 64 | Invalid options |
| 130 | Interrupted (Ctrl-C, SIGTERM). Once the first mutant has started, the reports for the finished part are written |

More on exit code 7:

- Without a gate, it means that mutants could not be run. The scores of such a report are those of the mutants that were judged. Every report shows the count beside its score: `INCOMPLETE: …` in the text report, `unevaluatedCount` in the JSON and agent reports, and the separate status `RuntimeError` in the Stryker and HTML reports.
- With a gate, it also means that the gate cannot be confirmed. The causes are mutants without a verdict (RunnerError, NotActivated), mutants removed with their whole declaration because the instrumented declaration does not compile (`collateral`), files that the parser rejects (`skippedFile`), `--only` keys that name nothing, mutants that were not run before `--time-limit`, and, for `--baseline-report`, files whose age cannot be told because the earlier report's commit is not in the clone. The message lists which.

**A gate and a sample.** With `--max-mutants` the gates look at the mutants of the sample only. A gate that fails names a real gap; a gate that passes says nothing about the mutants that were left out, and the exit code does not show the difference (the `sampled` warning and `sampling` in the report do).

**What a gate does not count.** A mutant that does not compile by itself (CompileError without `collateral`) is a property of the mutant, not a gap, and does not fail a gate. `--fail-under` passes when there is no mutant to score; that is why "nothing could be examined" has its own exit code (7) and not a pass.

When several gates fail, all are printed to stderr and the smallest code is used. `instrument` exits with 2 when static verification fails.
