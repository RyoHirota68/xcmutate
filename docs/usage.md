# Usage reference

This page describes every subcommand and option. If you are new to the tool, start with [getting-started.md](getting-started.md). All examples assume that the executable is on your `PATH` as `xcmutate` ([install.md](install.md)). `xcmutate <subcommand> --help` also describes every option.

| Subcommand | Purpose |
|------------|---------|
| [`run`](#run) | Run mutation testing: build once, then test once per mutant |
| [`plan`](#plan) | Show what a run would mutate and how it would run, and the command for it, without building or changing anything |
| [`merge`](#merge) | Combine the JSON reports of the shards of a run (`run --shard`) and check the gates |
| [`test-scope`, `compare`](#pull-requests-that-change-only-tests-test-scope-and-compare-experimental) | Experimental: for a change that adds or edits tests only, choose the production files and tests for a run, and compare the runs with the tests before and after the change |
| [`init`](#init) | Try the project and write the run options of `xcmutate.yml` (`run` and the profiles `pr` and `nightly`) |
| [`accept`](#accept) | Record equivalent mutants in `xcmutate.accepted.json` |
| [`clean`](#clean) | Remove work directories |
| [`list`](#list-and-instrument) | List mutants and ignored candidates without writing files |
| [`show`, `apply`](#show-and-apply) | Print a mutant as a diff, or write it into its file to try a test against it |
| [`instrument`](#list-and-instrument) | Only embed the mutants into source files |
| [`agent-guide`](#agent-guide) | Print the procedure for coding agents |

## Glossary

| Term | Meaning |
|---|---|
| Mutant | A copy of the code with one mechanical change, for example `>` turned into `>=` |
| Operator | One kind of change (`boundary`, `guard-removal`, …). The JSON report calls it `operator`; the report for agents calls it `mutator` |
| Switch | The code that the tool embeds for a mutant: `isOn(3) ? mutated : original`. All switches are off unless a run turns one on |
| Baseline | A run of the tests with every mutant off. It must pass, and it records which switches the tests evaluate |
| Reached | A mutant is reached when the baseline evaluated its switch, that is, when some test ran the code. A mutant that is not reached is not run (NotReached) |
| Detected | Killed, Crash or Timeout: the tests noticed the mutant |
| Selection, selected tests | The tests that the run uses: all tests of the scheme, or what `--only-testing`, `--skip-testing` and `--select-tests auto` leave of them |
| Narrowed tests | With `--select-tests reach`: for one mutant, only the suites whose tests reached it |
| Suite | An XCTest class, or an outermost Swift Testing suite |
| Shared process | With `--shared-process`: one test process that runs several mutants one after another |
| Separate process | A test process that runs one mutant only. The progress lines call such a run `alone` |
| Driver | A small test bundle of the tool that runs your tests inside a shared process |
| Unit | One unit-test target in one test-plan configuration. A shared process serves one unit |
| Recheck | With `--select-tests reach`: the run against all selected tests that a mutant gets after it passed its narrowed tests |
| Canary | The first mutant of a run. If no record arrives that it was switched on, the run stops |
| Stable key | The identifier of a mutant that does not depend on line numbers. Used with `--only` and `accept` |
| Work directory, work copy | The directory outside your repository where the tool keeps its copy of the sources (the work copy), the build and the reports |

## run

```bash
# Mutants on the lines changed since the merge base with origin/main, on one simulator
xcmutate run --since origin/main \
  --project App.xcodeproj --scheme App \
  --destination 'id=<SIMULATOR-UDID>' \
  --only-testing AppTests \
  --reporter text --reporter json

# A SwiftPM package on macOS
xcmutate run --package . --scheme MyPackage --destination 'platform=macOS'

# Re-run chosen mutants only (keys come from a report)
xcmutate run --workspace App.xcworkspace --scheme App --destination 'id=<SIMULATOR-UDID>' \
  --only 'Sources/Cart.swift::Cart.total(of:)::boundary::3b1155b105444109'
```

Exactly one of `--project`, `--workspace` or `--package` is required. Under `xcodebuild` (the default runner), `--scheme` and `--destination` are required too; [`--runner swiftpm`](#running-the-tests-with-swift-test) needs neither. `run` copies the files that git knows. Outside a git repository, name the Swift files to mutate as arguments.

Before a run on a simulator:

- Name the simulator by id (`id=<UDID>`, from `xcrun simctl list devices`). The tool does not choose the simulator.
- **A simulator that is shut down is booted once for the run.** A simulator that `xcodebuild` has to boot itself is shut down again when the test run ends, so every mutant would include a boot ([speed.md](speed.md)). `run` therefore boots a destination that is shut down (`xcrun simctl boot`, then `bootstatus -b`) while the build runs, and shuts it down again when the run ends, also after a failure or an interrupt (Ctrl-C). It says so on standard error. A simulator that is booted, or in any other state, is left as it is, and so is one that you boot yourself beforehand (`xcrun simctl boot <UDID>`), which saves the boot at the start of each run. When the boot fails, `run` warns and goes on, and `xcodebuild` boots the simulator for each test run. When several runs of the tool use the simulator at the same time, the last of them to end shuts it down (each run records itself under `~/Library/Caches/xcmutate-simulator-users`). A simulator that the run booted is shut down at its end also when you started to use it during the run; boot it yourself beforehand to keep it running. A second interrupt, which exits at once, leaves the simulator booted.
- **Grant on the simulator what the app asks for.** On a new simulator, the first use of the camera, of notifications or of the location makes the system show a dialog over the app, and the tests wait behind it. The tool then sees its runs without mutants fail, gives the destination up after three of them, and the remaining mutants are not run. Grant the permissions beforehand: `xcrun simctl privacy <UDID> grant camera <bundle id>`.


### Run options in the config file: `run` and `profiles`

The config file `xcmutate.yml` (YAML, at the root; [configuration.md](configuration.md) has its other keys) can hold the options of `run`: those under `run` apply to every run, those under `profiles.<name>` with `run --profile <name>`. The command line wins over the profile, the profile over `run`, `run` over the defaults; an option given on the command line replaces the file's value of that key (all values of a repeatable one). Only the options before a standalone `--` count: what follows it are files, so a file named `--since=Example.swift` replaces nothing. `xcmutate init` writes such a file, with the reason for each choice as a comment.

```yaml
run:
  workspace: App.xcworkspace
  scheme: App
  destination: "platform=iOS Simulator,name=iPhone 17,OS=27.2"
  onlyTesting: [AppTests]       # UI test targets are not supported
profiles:
  pr:
    since: origin/main
    selectTests: reach
    sharedProcess: auto
    failOnSurvived: true
    stopWhenGateDecided: true
  nightly:
    selectTests: reach
    sharedProcess: true
    writeImpactMap: .build/xcmutate/impact.json
    timeLimit: 3h
```

| Key | Option | Value |
|---|---|---|
| `workspace / project / package` | [`--workspace / --project / --package`](#options) | string |
| `scheme` | [`--scheme`](#options) | string |
| `runner` | [`--runner`](#running-the-tests-with-swift-test) | `xcodebuild`, `swiftpm` |
| `destination` | [`--destination`](#options) | string or list of strings |
| `testPlan` | [`--test-plan`](#options) | string |
| `onlyTesting / skipTesting` | [`--only-testing / --skip-testing`](#--only-testing) | string or list |
| `onlyTestConfiguration` | [`--only-test-configuration`](#options) | string or list |
| `buildArg` | [`--build-arg`](#options) | string or list (a value that starts with `-` is passed as `--build-arg=<value>`) |
| `packageCache` | [`--package-cache`](#options) | path |
| `since` | [`--since`](#what-a-run-does) | string, or `null` to ask for a base ([below](#a-profile-that-asks-for-a-base)) |
| `selectTests` | [`--select-tests`](#selecting-tests) | `none`, `auto`, `reach`, `impact` |
| `impactMap / writeImpactMap` | [`--impact-map / --write-impact-map`](#choosing-the-tests-from-an-earlier-run---select-tests-impact) | path |
| `sharedProcess` | [`--shared-process`](#--shared-process) | `true`, `false` (`--shared-process off`) or `auto` ([`auto`](#--shared-process-auto), the default) |
| `workers` | [`--workers`](#--workers-n) | number |
| `confirmKills` | [`--confirm-kills`](#failures-caused-by-state-left-behind) | `auto`, `all`, `full`, `restore` |
| `failUnder` | [`--fail-under`](reports.md#gates-and-exit-codes) | number |
| `failOnSurvived` | [`--fail-on-survived`](reports.md#gates-and-exit-codes) | `true` / `false` |
| `baselineReport` | [`--baseline-report`](reports.md#gates-and-exit-codes) | path |
| `history` | [`--history`](ci.md#the-score-over-time) | path |
| `stopWhenGateDecided` | [`--stop-when-gate-decided`](reports.md#gates-and-exit-codes) | `true` / `false` |
| `timeLimit` | [`--time-limit`](#interrupting-and-resuming) | string (`45m`) |
| `maxMutants` | [`--max-mutants`](ci.md#keeping-a-run-inside-a-time-budget) | number |
| `reporter` | [`--reporter`](reports.md) | string or list |
| `report` | [`--report`](reports.md) | string or list (`json:out/m.json`) |
| `workDir` | [`--work-dir`](#options) | path |
| `cleanUnusedAfter` | [`--clean-unused-after`](#options) | number |

- A value is turned into its option and read by the same parser as the command line, so it is checked the same way, and it is part of what `--resume` compares.
- Values have the types of JSON (YAML 1.2; [configuration.md](configuration.md#xcmutateyml)): `failOnSurvived: yes` is a string and stops the run; `timeLimit: 3h` is a string, while `timeLimit: 90` is a number and stops the run with a hint to write `"90"`. A key whose children are all commented out (`run:` alone) counts as empty.
- The run prints which keys came from the file and from where (`settings from xcmutate.yml: scheme=App (config), sharedProcess=auto (profile pr)`), and the JSON report keeps it as `settings` ([reports.md](reports.md#the-json-report)). A value that came from neither the command line nor the file, such as the action's default destination, is printed after `defaults:` and kept apart from the file's values.
- An unknown key raises a warning (kind `config`); a value of the wrong type, or a profile that does not exist, stops the run with exit code 64. The messages end with a link to this section.
- The path keys (`packageCache`, `impactMap`, `writeImpactMap`, `baselineReport`, `history`, `workDir`) are relative to the directory of the config file, wherever the run is started from, and a leading `~/` is the home directory. (On the command line, paths are relative to the current directory.)
- `--no-recheck-survivors`, `--trust-shared-survivors` and `--confirm-kills none`, which make verdicts weaker, cannot be set in the file (`confirmKills: none` stops the run with exit code 64). They can be given on the command line. Neither can `--prepare`, which runs a shell command: a file in the repository cannot make the tool run one ([SECURITY.md](../SECURITY.md)). A `prepare` key in `run` or in a profile stops the run with exit code 64 before anything runs, with the command to give as `--prepare` instead. `init` of versions 0.19.0 to 0.21.0 wrote that key, and those versions ran it: remove it from the file and pass the command on the command line (in the action, through `args`).
- In the action: `profile: pr`. The action's inputs are options on the command line, so they win over the profile. Its input `destination` works the same way; without it the destination of the file is used (else `platform=macOS`) and not booted by the action, so a file that names a simulator of your Mac needs the runner's simulator in `destination` ([ci.md](ci.md#profiles-and-the-destination)).
- The tool reads `xcmutate.yml` or `xcmutate.yaml` at the root. `xcmutate.config.json`, the JSON file of versions up to 0.14, is still read, with the same keys; there, keys that start with `_` are explanations and are not read. When more than one of the three is at the root, the tool stops with exit code 64 and names them. With a YAML file and `xcmutate.config.json`, `xcmutate init --force` moves the settings of the JSON file into the YAML file and removes it; with two YAML files, keep one. `--config <path>` reads a path that ends in `.json` as JSON and any other as YAML.

#### A profile that asks for a base

`since: null` asks for a base without naming one. `init` writes it into the `pr` profile when it finds no default branch (no `origin/HEAD`, `origin/main`, `origin/master`, `main` or `master`), so that someone who runs the profile later does not start a run of every file by mistake. Without `--since` on the command line (the action passes the pull request's base), `run` stops with exit code 64 before it writes a progress file, locks a work directory or builds anything, and `plan` returns `needsInput` with one `base` question and no command; both say how to give the base and how to keep it in the file. File arguments, `--only` and `--retry-unresolved` choose the mutants themselves and are not stopped. A profile without the key keeps its meaning (no `--since`), as do `run` without a profile and `nightly`; to mutate every file on purpose, run without the profile or name the files.

### What a run does

1. It selects files and makes mutants. The files are the ones given as arguments, or else the Swift files known to git minus tests, generated code and the `exclude` patterns ([configuration.md](configuration.md#which-files-are-mutated)). With `--since <ref>`, only mutants on lines changed since `git merge-base <ref> HEAD` are kept. Uncommitted changes and untracked files count as changed.
2. It makes a work copy. Files that git tracks, and untracked files that are not ignored, are cloned (APFS clones) into `<work-dir>/src`, uncommitted changes included. `run` does not modify your working tree, so nothing has to be restored after Ctrl-C or a crash.
3. It runs `--prepare` (a shell command such as `xcodegen generate`) in the copy, embeds the mutants and verifies the result statically.
4. It builds once with `xcodebuild build-for-testing`. Mutants that the compiler diagnostics point to are marked CompileError and removed, and the build is repeated ([Mutants that do not compile](#mutants-that-do-not-compile)).
5. It runs the baseline: the tests with every mutant off. A failing baseline stops the run (exit code 6). The baseline also records which switches were evaluated.
6. It runs each reached mutant with `xcodebuild test-without-building`, with one mutant switched on through an environment variable. Mutants that the baseline did not reach are not run (NotReached). When a mutant has its result, the runs it rests on are appended to `<work-dir>/journal/observations.jsonl` as one line.
7. It runs the baseline once more. If it fails now, state left behind by a mutant or a flaky test may have influenced the results: warning `stateLeak`.
8. It judges and reports ([reports.md](reports.md)).

When mutants could not be run (RunnerError, NotActivated), the run ends with exit code 7, with or without a gate ([reports.md](reports.md#gates-and-exit-codes)). The usual cause is a destination on which the tests stopped passing without mutants. The warning `workerDropped` says what those runs showed, where their logs are, where a picture of the simulator's screen was saved, and what to check.

Every run of a mutant under `xcodebuild` keeps its log in `<work-dir>/logs` (`mutant-<id>.log`, then `mutant-<id>-run2.log` and so on). What a process started by the tool left when it failed is in `logs/direct-*`, with the crash report of the host if one was written. The next run in the same work directory moves `logs` to `logs-previous`.

`caffeinate -i` runs for the duration of the run, because sleep would turn wall-clock timeouts into false Timeouts. `--no-caffeinate` turns that off.

### Options

Target and build:

| Option | Meaning |
|--------|---------|
| `--root <dir>` | Directory to copy and mutate. Default: the git top-level directory of the current directory |
| `--project <path>` / `--workspace <path>` | Xcode project or workspace, relative to the current directory |
| `--package <dir>` | SwiftPM package directory. `xcodebuild` runs there without `-project` / `-workspace`. When it is a subdirectory of the repository and neither `--root` nor file arguments are given, only the Swift files below it are mutated (also with `--since`); the root, and with it the paths, the keys, the accepted file and the config file, stays the top of the repository. `xcodebuild` has no option that names a package and builds an `.xcworkspace` or `.xcodeproj` in that directory instead of `Package.swift`: with `--package`, the tool removes those from the top of the package directory in its copy (after `--prepare`), and says so in its progress. The checkout is not changed |
| `--runner swiftpm` | Build with `swift build` and run the tests with `swift test` instead of `xcodebuild`, for a Swift package on this machine ([below](#running-the-tests-with-swift-test)). No `--scheme`; `--destination` only `platform=macOS`, and on Linux `platform=Linux` |
| `--scheme <name>` | Scheme to build and test (required, except with `--runner swiftpm`). `xcodebuild -list` shows the schemes. For a Swift package it is usually the product's name when the package declares exactly one product, and `<package name>-Package` when it declares none or several |
| `--destination <value>` | `xcodebuild -destination` value: `'id=<UDID>'`, `'platform=macOS'`. Without `=`, which some agents' permission checks hold for approval: `macOS`, or a simulator's UDID alone; another value without `=` is refused. Repeatable: one worker per destination; the build and the baseline use the first |
| `--test-plan <name>` | Test plan |
| `--prepare <command>` | Shell command run in the work copy before building. It receives the original `--root` in `XCMUTATE_ORIGINAL_ROOT` |
| `--build-arg=<arg>` / `--test-arg=<arg>` | Extra argument for `build-for-testing` / `test-without-building` (repeatable) |
| `--keep-warnings-as-errors` | By default the build gets `SWIFT_TREAT_WARNINGS_AS_ERRORS=NO` and `GCC_TREAT_WARNINGS_AS_ERRORS=NO`, because mutated code produces warnings. This flag stops that |
| `--package-cache <dir>` | An existing `SourcePackages` directory, cloned into `<work-dir>/DerivedData/SourcePackages` before the first build. Avoids fetching packages again |
| `--work-dir <dir>` | Work directory. Default: `~/Library/Caches/xcmutate/<hash>.noindex`, one per repository and root, shared by the repository's worktrees. `run` deletes `src`, `logs`, `results` and `traces` inside it, so it only accepts a directory that does not exist, is empty, or is a work directory of the tool ([configuration.md](configuration.md#the-work-directory)) |
| `--clean-unused-after <days>` | At the start of the run, remove the default work directories that no run has used for more than this many days. Default 14; `0` never removes. Directories in use are kept ([configuration.md](configuration.md#the-work-directory)) |
| `--copy-scope git-root\|root` | What is copied. Default `git-root`: the whole git repository that contains `--root`, so that references such as `../Shared/Base.xcconfig` still resolve |

Which mutants:

| Option | Meaning |
|--------|---------|
| `<files>…` | Swift files to mutate, instead of the default selection |
| `--since <ref>` | Only lines changed since the merge base with this ref |
| `--only <key>` | Only the mutants with these stable keys (repeatable). A key that names no mutant is a warning (`unknownKey`) and keeps a gate from passing. When none of the keys names a mutant, the run stops with exit code 2. The file of a key is checked as those of [`--retry-unresolved`](#rechecking-the-gaps-of-an-earlier-report---retry-unresolved) are: a file that is not a path inside the root (absolute, or with a `..` component), one whose path holds a line break, another control character or an invisible format character (a joiner, a non-joiner and a soft hyphen are taken), and one file named in two spellings are refused (exit code 64); a file whose path goes through a symbolic link to a directory, that is a symbolic link to a file outside the root that git does not list, or that is not a regular file of UTF-8 text is not mutated (warning `onlyFileNotMutated`), and its keys name no mutant |
| `--retry-unresolved <report.json>` | Run again the Survived and NotReached mutants of an earlier JSON report, and report what became of each ([Rechecking the gaps of an earlier report](#rechecking-the-gaps-of-an-earlier-report---retry-unresolved)). Not with file arguments, `--since`, `--only`, `--max-mutants` or `--shard` |
| `--exclude <pattern>` | File pattern to exclude, in addition to the config file (repeatable) |
| `--arid <pattern>`, `--disable-operator <name>`, `--enable-operator <name>` | Added to what the config file says (repeatable) |
| `--max-switches-per-expression <n>` | Default 12, or the config file |
| `--config <path>` | Config file. Default: `<root>/xcmutate.yml` (or `xcmutate.config.json` of versions up to 0.14). A path that ends in `.json` is read as JSON, any other as YAML |
| `--profile <name>` | Use the options of `profiles.<name>` of the config file on top of its `run` options; the command line wins ([Run options in the config file](#run-options-in-the-config-file-run-and-profiles)) |
| `--accepted <path>` | Accepted mutants file. Default: `<root>/xcmutate.accepted.json` |
| `--max-mutants <n>` | Examine at most `n` mutants, chosen by their stable keys and spread over the files. The score and the gates are those of the sample; the reports add a 95 % interval for the score of the whole selection ([ci.md](ci.md#keeping-a-run-inside-a-time-budget)) |
| `--shard <k>/<n>` | Run only share `k` of `n` of the mutants, by a hash of their stable keys, for one job of a CI matrix. Takes no gate; [`merge`](#merge) combines the shards ([ci.md](ci.md#splitting-a-run-across-machines)) |

Which tests:

| Option | Meaning |
|--------|---------|
| `--only-testing <id>` / `--skip-testing <id>` | Passed as `-only-testing:` / `-skip-testing:` (repeatable). UI test targets must be left out this way: the variable that switches a mutant on does not reach the app that a UI test launches. A value that matches no test, which `xcodebuild` passes over silently, gets the warning `testFilterUnmatched` after the baseline ([reports.md](reports.md#warnings)) |
| `--select-tests none\|auto\|reach` | [Selecting tests](#selecting-tests). Default `none` |
| `--no-recheck-survivors` | With `--select-tests reach`: skip the recheck. Survivors are then marked and can be false ([Selecting tests](#selecting-tests)) |
| `--only-test-configuration <name>` | Run only this configuration of the test plan (repeatable). Otherwise `xcodebuild` runs the tests once per configuration for every mutant |

Execution:

| Option | Meaning |
|--------|---------|
| `--shared-process [auto\|off]` | Run several mutants in one test process ([Running faster](#running-faster)). Default `auto`: only when the baseline's times say that it saves time for the number of mutants. `--shared-process`: always. `--shared-process off`: one test process per mutant |
| `--trust-shared-survivors` | With `--shared-process`: report a mutant whose tests passed in a shared process as Survived without the run in a new process. Can report survivors that a clean process kills |
| `--no-direct-launch` | With `--shared-process`: let `xcodebuild` start every test process |
| `--remove-crash-reports` | At the end of the run, move the crash reports (`.ips`) that its own test hosts wrote from `~/Library/Logs/DiagnosticReports` to `logs/crash-reports` in the work directory, where they go with the run's logs: the second run after it in the same work directory, or `clean`, deletes them. Only hosts that the tool started on a simulator (`--shared-process`, `--launch-directly`) can be matched: a report is moved when its process ID, app, simulator, launch time and capture time fit exactly one of them. Reports of hosts that `xcodebuild` started, and every report that does not fit, stay. Off by default. The text report says how many were moved and how many of the same apps were left. A warning or a `launch.txt` written during the run names a moved report by its old path; the file has the same name in `logs/crash-reports` |
| `--no-record-infection` | Leave out the comparison of mutated and original values, and the run of the tests after the verdicts that makes it. Survived then carry no `infection`, and the next step does not say whether an input or an assertion is missing ([reports.md](reports.md#why-a-mutant-survived)). The verdicts are the same either way |
| `--launch-directly` | Experimental. Without `--shared-process`: the tool starts each mutant's test process itself instead of `xcodebuild` ([`--launch-directly`](#--launch-directly-experimental)) |
| `--select-tests impact`, `--impact-map <file>`, `--write-impact-map <file>` | Choose the tests from an impact map that an earlier run wrote ([Choosing the tests from an earlier run](#choosing-the-tests-from-an-earlier-run---select-tests-impact)) |
| `--no-stop-at-first-failure` | With `--shared-process`: run a mutant that runs by itself against all selected tests to the end under `xcodebuild`, not in the driver stopped at its first failing test ([Running faster](#running-faster)) |
| `--no-killer-suites-first` | With `--select-tests reach`: run a mutant that runs by itself against all selected tests against them at once, without first running the suites that detected other mutants of its declaration ([`--select-tests reach`](#--select-tests-reach)) |
| `--no-narrow-gate` | With `--shared-process` and `--select-tests reach`: run all selected tests in both runs without mutants at the start of a shared process, not only the mutants' suites in the second |
| `--workers <n>` | Number of destinations that run mutants at the same time ([Running faster](#running-faster)). Default: the number of `--destination` options |
| `--reuse` | Do not run mutants that an earlier run found Killed, while nothing that the result rests on has changed ([Reusing results](#reusing-results)). Off by default |
| `--confirm-kills auto\|all\|full\|restore\|none` | How far the tool goes to make sure that a failing run is caused by the mutant ([Failures caused by state left behind](#failures-caused-by-state-left-behind)). Default `auto` |
| `--timeout-factor <x>` / `--timeout-constant <seconds>` | [Timeouts](#timeouts). Defaults 3 and 30 |
| `--max-rebuilds <n>` / `--max-bisect-builds <n>` | Limits for compile-error handling. Defaults 5 and 16. The bisect builds are counted apart for the bisection among the mutants of a line and for the rest (each up to the limit), and a rebuild after a line's bisection is not one of `--max-rebuilds` |
| `--stop-when-gate-decided` | Stop as soon as the result of the gates can no longer change ([reports.md](reports.md#gates-and-exit-codes)). Needs a gate |
| `--resume`, `--time-limit <duration>` | [Interrupting and resuming](#interrupting-and-resuming). A duration is `90s`, `45m`, `2h` or `1h30m`; a bare number is seconds |
| `--keep-results` | Keep the `.xcresult` bundle of every mutant |
| `--no-caffeinate` | Do not keep the Mac awake |

Output and gates are described in [reports.md](reports.md): `--reporter <format>`, `--report <format>:<path>`, `--json-output <path>`, `--progress-file <path>` (the progress of the run, line by line, for a program or a coding agent), `--fail-under <percent>`, `--fail-on-survived` and `--baseline-report <path>`. `--history <file>` keeps one line per run and says how the score changed since the last comparable run ([ci.md](ci.md#the-score-over-time)).

One file cannot be an input and an output of a run, or two of its outputs: the run ends with exit code 64 before it builds or runs anything, and names both options (with the profile that gave one, if any) and the file. The inputs are the config file, the accepted file, `--baseline-report`, `--retry-unresolved` and `--impact-map`; the outputs are the reports (also at their default paths under the work directory), `--progress-file`, `--history` and `--write-impact-map`. Two inputs may share a file, as may two reports of one format (they write the same bytes), and `--history` is read and appended to by design. A report at `--baseline-report` is refused too, although the baseline is read before the run: a run that is interrupted or reaches `--time-limit` writes a report of part of its mutants, and a next run would take its mutants without a result as known gaps. The progress file is checked before it is opened; when the conflict is between other files, the progress file ends with exit code 64 as for any other early error. Paths are compared after `.`, `..` and symbolic links are resolved one component at a time (`..` after a link goes to the parent of its target), without case on a volume that ignores case, and an existing file also by its inode, so a hard link counts as the same file. `/dev/stdout`, `/dev/stderr` and `/dev/fd/<n>`, as typed, and an existing path that is not a regular file (`/dev/null`, a pipe) are never in conflict. Without `--work-dir`, the reports at their default paths are checked once the run has chosen its work directory, and a progress file at such a path in any work directory of the tool is refused before it is opened. `plan` refuses the same options, without choosing a work directory (the reports at their default paths count when `--work-dir` is given).

### Running the tests with swift test

`--runner swiftpm` builds and tests a Swift package with SwiftPM instead of `xcodebuild`:

```bash
xcmutate run --package . --runner swiftpm
```

- The build is `swift build --build-tests` in the package directory of the work copy, with its build directory in the work directory (`DerivedData/SwiftPM`). Every run of the tests is `swift test --skip-build --xunit-output …` (on Linux with `--parallel -v`) with the switch of one mutant set in the environment. `--build-arg` and `--test-arg` go to these two commands.
- The tests run on this Mac: no `--scheme`, no `--destination` (`platform=macOS` is the only one accepted).
- The verdicts rest on the same evidence as with `xcodebuild`: the run without mutants passes, a Killed needs a test that fails while the switch was evaluated as active, a Survived needs the same number of tests as that run, all passing. On macOS, XCTest runs its tests in one process, as `swift test` does without `--parallel`, and the result of each test is read from XCTest's own lines in the log (`Test Case '…' started.`, `… passed (…)`, `… failed (…)`, the counts after each suite). Swift Testing runs its tests in another process and writes SwiftPM's result file. On Linux, XCTest runs with `--parallel`, one process per test, and SwiftPM's result file for XCTest decides: there the test processes start fast and run side by side, so this is faster (below).
- On macOS those lines are read strictly. Every test that starts must end once before the next one starts, a line must name the test that is running, and the counts that XCTest writes after the last suite must equal the tests read. A failure that a suite counts and none of its tests had (an assertion in the class's `setUp()`) is a failure of that suite. A test that prints lines like XCTest's own breaks this order, because XCTest's own line follows as well. So does a failure message of several lines whose later lines look like XCTest's own (a test of a tool that formats test output): such a failure gives no verdict. When the lines of a mutant's run do not tell what ran, or its process ended in the middle without a signal (a test that called `exit`), the mutant gets no verdict: RunnerError, with the reason (`XCTest's lines do not tell what ran (…); no verdict without them`, followed by what the process printed last and the log). When the lines of the run without mutants (the first one, the baseline) cannot be read, the project's tests print such lines: that run is made again with `--parallel` (one process per XCTest test, with SwiftPM's result file for XCTest), whose result decides, and every later run uses `--parallel` as well. The same happens when the run without mutants fails in one process, for tests that pass only with a process of their own (state that one test leaves for another). Its log says so (`xcmutate: the run without mutants in one process did not pass (…): it runs again with --parallel`). `--test-arg --parallel` makes every run use `--parallel`.
- With `--parallel` (on Linux, with `--test-arg --parallel`, in the runs of `--select-tests reach`, and after a run without mutants that did not pass in one process), SwiftPM records an XCTest test by the status of its process alone: as passed when it exits with status 0, also when the test ended the process with `exit(0)` in the middle, as a library may after printing its help, and as failed when it exits with another status (`exit(1)`), without any line that the test failed. So the tool adds `-v`, with which SwiftPM prints what every test process wrote, in the order of its lines `[n/m] Testing <test>`, and checks that every process that did not crash wrote XCTest's line that its outermost suite ended (`Test Suite 'Selected tests' passed …`). The test of a process that did not is neither a pass nor a failure, and so is a failure that SwiftPM records while the test's process wrote nothing about one. A crash, and a failure that the process wrote (an issue line of XCTest that names the test, or its class for a failure in `setUp()`, the line that its outermost suite failed, or a sanitizer's report), decide first. Of the lines about a process that died, only one that names a test the result file lists as failed, or Swift Testing's process when its result file is cut off, is taken as SwiftPM's: the others are lines that a test printed. Swift 6.4 on Linux runs the Swift Testing tests of each test target in a process of its own, and SwiftPM's line about it names that process's result file (`xunit-<n>-<Target>.xml`); when one of them dies, the result file that SwiftPM makes from theirs is complete and holds the tests of the other targets only. Such a line is taken as SwiftPM's when the result file holds no test of that target, and the run selects at least one of its Swift Testing tests that ran in a run without mutants of the work directory (with `--only-testing`, `--skip-testing` and the narrowed tests of `--select-tests reach`): a target whose tests the run does not select would be missing from the result file anyway. When no other test failed, the run gives no verdict: RunnerError, with `XCTest's lines do not tell what ran (the process of <test> ended before the test did, without a signal, …)`, what that test printed last and the log. A test that failed with XCTest's line is evidence of its own, and such a run keeps its verdict. A run without mutants with such a test stops with that reason. In the run of `--select-tests reach` that records the tests, XCTest's lines go to its record from the first switch on: the record is read as well, and the reason then says how many processes did not end, not which. When SwiftPM's lines do not tell which process wrote what, or a test prints XCTest's lines of the outermost suite itself (they could stand for those of a process that ended in the middle), a run that would pass gives no verdict either, and its failures are taken from the result file. `-v` makes the logs longer by the lines of every test.
- Swift Testing ends its result file at a NUL character in a failure's message (a test that puts the output under test into the message, `#expect(…, "output was: \(text)")`), and its console loses the rest of that line. On macOS the file stops there; on Linux SwiftPM merges the file of each target, and the target whose file was cut keeps its counts and only the tests before the cut. Each `<testsuite>` of the file counts its tests (`tests`, without the skipped ones, and `skipped`) and issues (`failures`, without known issues and warnings), so such a file is known to be incomplete (it stops before its end, or a `<testsuite>` holds fewer tests than it counts and Swift Testing's lines count more). When SwiftPM's log has no line that Swift Testing's process died, the tool rebuilds the results from those counts and the console, and only when they agree: the tests that Swift Testing's lines `Test run with N tests … after` count are those of the counts, the issues of its lines `✘ Test <name> failed after … with k issues` are those of the counts, and every failed test that the file lost is named by its name alone, as exactly one of the Swift Testing tests that a run without mutants listed. The mutant then gets its verdict as usual (Killed). When the counts agree and a failed test cannot be named (its name matches no test of a run without mutants, or only tests that the file holds as passed or skipped, or two suites have a test of that name, or another failed test that the file lost has the same name, or it has a display name without its function; or a failed test of the file has no line under its function's name, so that the lines cannot be matched), the number of tests and of failed tests is still known: the mutant gets its verdict as usual from them, and a Killed names only the failed tests that can be named. Its `detail` then says that not every failed test is named, and why, and its entry in the JSON report has `killedByIncomplete: true`; the comparison of `--test` ([compare](#compare)) counts such a mutant with those for which detection by a selected test cannot be told, unless a named test is a selected one, and `--reuse` does not take it over. When the counts differ, the run gives no verdict: RunnerError, with `Swift Testing's result file is incomplete, and … ; no verdict without it` and the log. A crash of Swift Testing's process is read as before.
- A test process that dies is a Crash: SwiftPM writes `error: Process '…' exited with unexpected signal code <n>`. The XCTest test that crashed is the one that started and did not end; the tests after it did not run, which does not matter for a Crash. Before a run with `--parallel` (on Linux), SwiftPM lists the XCTest tests with `<package>-test-runner --dump-tests-json`, and XCTest makes an object of every test class for the list, so the initializers of the tests' stored properties run there. When a mutant makes that process die from a signal, SwiftPM writes `error: signalled(<n>): …-test-runner --dump-tests-json output:` with the process's output indented below it, and runs no test: that is a Crash as well (it needs the record that the switch was on, as every Crash does), whose detail quotes the first message of the trap, and `killedBy` names no test. When that process exits with a status instead (`terminated(<n>)`, a test that calls `exit`), the mutant is RunnerError, and its detail quotes that line of SwiftPM instead of what SwiftPM printed after it. For Swift Testing, which runs its tests side by side in one process, many tests may have started and not ended: the one that crashed is the test function that Swift Testing called on the thread that crashed, in the backtrace that Swift prints for a crash (on Linux by default), or, when no backtrace shows a test (or the only test that was running has a display name without its function), that test. Otherwise `killedBy` names no test, and the detail gives how many tests were running and the first three of them. No test is named either when a backtrace shows a test that was not running; when the frames that the `@Test` macro adds name another test than the function above them (the test's own frame is missing, and that frame is the code under test), a test that is not running, or two running tests (`reset()` and `reset(x:)`); when those frames name no test of the run (a name that is not read, such as one in Punycode) and more than one test is running; when two tests of the run have the same name; when a running test has a display name without its function; or when the log holds more backtraces than SwiftPM's lines about a process that died. SwiftPM writes no such line for a process that ends from SIGKILL, SIGTERM or SIGINT, for example one that the out-of-memory killer ends: such a run reads like one in which a test called `exit(1)`, and when no other test failed, the mutant is RunnerError ([limitations.md](limitations.md#known-issues)). A failure's message is taken from the log (`XCTAssertEqual failed: …`, `Expectation failed: …`). When Swift Testing's process ends with a nonzero status and SwiftPM writes no such line, nothing says that it crashed: a test that calls `exit` ends it that way, and on Linux so did a test that overflowed the stack ([limitations.md](limitations.md#known-issues)). No test is known to have failed, so the mutant is RunnerError, and its detail names the Swift Testing tests that had started and not ended.
- On Linux the kernel may hand every test process that crashes to a crash handler of the host (`systemd-coredump`, `apport`), and the process does not end before the handler has read it. With `--parallel`, a mutant that crashes the code under test crashes many test processes at once; on a GitHub runner the handlers then took the machine's memory, held crashes past the time limit (Timeout instead of Crash) and made the runs without mutants give no result. The tool says so in the warning `hostCrashHandler` and in the messages of `workerDropped` and `possibleStateLeak` ([limitations.md](limitations.md#known-issues)); [ci.md](ci.md#crash-handlers-of-the-host) says how to turn the handler off on a GitHub runner.
- On macOS every test process is started through `xctest`, which takes long. On a 3-core GitHub runner (macOS 26, Swift 6.3.3), 1,066 of SwiftFormat's XCTest tests took 30 s in one process, and 416 s, 387 s and 502 s with `--parallel` and 3, 6 and 12 workers; its 8,321 tests took 264 s in one process, where `--parallel` ran about 1.6 tests a second and its run without mutants did not end within the limit of 30 minutes. On Linux (`swift:6.3` on a 4-core GitHub runner) it is the other way round: 517 XCTest tests of swift-argument-parser took 11 to 12 s in one process and 3 to 4 s with `--parallel` and 4, 8 or 16 workers. The progress lines count the tests that ended (`4743 of 8321 tests ended so far`), and say `no test is named in the log yet` until the first one. When the run without mutants does not end in time, the tool says how far it got, the `swift test` command and the log.
- Only the limit of the whole run applies to a mutant (`--timeout-factor`, `--timeout-constant`): the limits until the first test and for one test need the lines that `xcodebuild` writes per test. After a timeout the test processes of the run are stopped as well.
- `--only-testing` and `--skip-testing` take the identifiers of `xcodebuild` (`Target`, `Target/Suite`, `Target/Suite/test()`) and become `swift test --filter` and `--skip` patterns, for XCTest and Swift Testing alike. SwiftPM names a Swift Testing test `Target.Suite/test(label:)` followed by its source location (`/File.swift:12:5`), and an XCTest test `Target.Suite/test`: `Target/Suite/test()` becomes `^Target\.Suite/test(\(\)(/|$)|$)`, which matches the XCTest method and the Swift Testing function without arguments but not `test(x:)`; `Target/Suite/test(x:)` becomes `^Target\.Suite/test\(x:\)(/|$)`; and a name without parentheses, `Target/Suite/test`, matches every function of that name. The first part is the test target, not the suite: `--skip-testing FileTests` names a target called FileTests. A value that matches no test gets the warning `testFilterUnmatched`, with the test targets of the package.
- `--workers <n>` runs that many `swift test` side by side on this Mac. SwiftPM locks its build directory while it tests, so every worker but the first tests from an APFS clone of the build (`DerivedData/SwiftPM-w<n>`, which takes no space until it changes). As with several workers on one Mac under `xcodebuild`, a mutant that is detected while they run side by side is run again alone at the end.
- `--select-tests reach` works as with `xcodebuild`. The run without mutants that records which tests reach which switches is made in two parts, so that the record shows one test at a time: XCTest with `--parallel --num-workers 1` (one test process after the other), then Swift Testing alone with `--no-parallel`. The suites come from SwiftPM's result files. That run keeps `--parallel` for XCTest, and it cannot show whether XCTest's lines can be read in one process, so on macOS the runs of the mutants keep `--parallel` as well: on a large XCTest suite `--select-tests reach` is as slow as before. On `Fixtures/LogicKit` both runners narrow the same mutants to the same suites.
- `--shared-process` works as for a package under `xcodebuild`: after the build the tool writes an `.xctestrun` file for SwiftPM's test bundles (`xcmutate-swiftpm.xctestrun` next to them), starts the `xctest` agent with its driver itself, and runs mutants that leave a shared process alone with `swift test`. On `Fixtures/LogicKit` it took 14 s instead of 43 s with the same verdicts. If the tool cannot start the agent, `xcodebuild` starts it from that file, as in a run without `--runner swiftpm`.
- Not yet: `--select-tests auto` and `impact`, test plans, `--confirm-kills restore` and `--package-cache` (refused with exit code 64). On Linux the tool runs with `--runner swiftpm` too (a release archive for each supported Swift toolchain, or a build from source: [install.md](install.md#on-linux)), without `--shared-process` (it needs Xcode's `xctest` agent) and `--select-tests reach` (XCTest on Linux writes the lines that start and end a test to standard output, which the record of reached switches does not hold; the reports then say that which tests execute a mutant was not recorded, and why). On `Fixtures/LogicKit` it gives the verdicts of a run on macOS.
- `#if` is evaluated for macOS by default, on Linux as well: a run there makes the mutants of a run on macOS, key for key, so that its keys work with `--only`, `--baseline-report` and the accepted file of a run on macOS. Code under `#if os(macOS)` then gets mutants that no test on Linux reaches (NotReached), and code that only Linux compiles (`#if os(Linux)`, `#if !os(macOS)`, the `#else` of `#if os(macOS)`) gets none: it is ignored with the reason `inactive-if-config`. On Linux, `--destination 'platform=Linux'` evaluates `#if` for Linux instead: the branches that Linux compiles get the mutants, and those it does not compile are ignored. A mutant of code that both compile has the same key either way. On macOS that destination is refused (exit code 64): the tests run on the Mac, where Linux's branches are not compiled.

`scripts/verify-swiftpm-runner.sh` compares the two runners on `Fixtures/LogicKit` and checks each kind of result.

### Selecting tests

By default every selected test runs for every mutant, which is slow in a large app. There are four ways to run fewer.

#### `--only-testing`

You name the tests: `--only-testing <Target>/<Class>`. The results then hold "among the selected tests". A test that was not selected might still reach or detect a mutant.

#### `--select-tests auto`

The tool selects tests by naming convention. For a mutated file `Foo.swift` it looks in test files for types named `FooTests`, `FooTest` or `FooSpec` (XCTest classes and Swift Testing `@Suite` types). Symbols such as `+` are ignored, so `UIView+Layout.swift` matches `UIViewLayoutTests`.

It narrows only when every mutated file has a test file of its name. When one has none, or the test target cannot be decided, all tests (or the `--only-testing` tests) run for every mutant, and the warning `testSelectionFallback` names the files. The report's `testSelection` says what was used. As with `--only-testing`, a mutant that only an unselected test would reach or kill is reported as a gap "among the selected tests".

#### `--select-tests reach`

The tool selects tests by what they executed.

1. The baseline runs all selected tests once and records which test was running when each switch was evaluated.
2. Each mutant is run against only the suites of the tests that reached it. Each result carries the suites that were run (`selectedTests`) and the tests that reached the mutant (`coveredBy`).
3. A mutant that passes its narrowed tests is run once more against all selected tests, in a new process, before it is reported as Survived. This is the recheck.

Use `reach` together with `--shared-process`. Without it, a mutant that only one test reaches is not narrowed (see below).

`reach` costs two runs of all selected tests (the two baselines), so it helps when that run is long. [speed.md](speed.md) has measurements.

A mutant is narrowed only when it is certain which tests reached it. It is run against all selected tests instead in these cases:

- It was reached outside any test (app launch, between tests).
- A suite name does not map to exactly one suite of the result bundle, or the test counts of the suites do not add up.
- The record shows tests overlapping (parallel execution). Then nothing is narrowed, and the warning `reachSelectionUnavailable` is raised.
- Only one test evaluated its switch, and `--shared-process` is off. The switch may be in code that runs once per process, such as the initial value of a `static let`, a `lazy var` of a long-lived object, or the `init` of a singleton. The test that touched it first evaluated the switch, while the tests that can detect the mutant read the stored value, possibly in another suite. One run of the tests cannot tell such code from ordinary code that one test calls. A shared process can, because its driver runs the tests twice without mutants and compares how often each switch was evaluated.
- A shared process sent the mutant back, because its switch is evaluated before the tests start or not equally often in two runs without mutants.

Narrowing assumes that a test which does not run the mutated code is not affected by the mutant. That is false where one test leaves the mutant's effect in the process and a test of another suite reads it:

```swift
final class Limits { static let shared = Limits(); var limit = 10
    func reload(strict: Bool) { limit = strict ? 10 : 20 } }   // mutant: ? 20 : 10
func isValid(_ n: Int) -> Bool { n < Limits.shared.limit }

// LimitsTests:    Limits.shared.reload(strict: true); XCTAssertGreaterThan(Limits.shared.limit, 0)   ← the only test that runs reload
// ValidatorTests: XCTAssertFalse(isValid(15))   ← fails with the mutant on, when it runs after LimitsTests in the same process
```

With every test run for the mutant, it is Killed by `ValidatorTests`. Narrowed to `LimitsTests`, it passes. The recheck exists for this case: every Survived of the report is one that a run of all selected tests gives too. (`Fixtures/Regression/StateAcrossSuites` is this example.)

A test that does not reach the mutant can also fail in the recheck for its own reasons: a test that measures elapsed time fails now and then on a loaded machine. So when every test that failed in the recheck belongs to a suite none of whose tests reached the mutant (see `coveredBy`), the tool runs the tests once without mutants and the recheck once more. The mutant is Killed only when the recheck fails again. When that run passes, it is Survived, with the warning `unconfirmedKill` and a `detail` that names up to three of the tests that failed. A failure in a suite of the reach, or of a test whose suite cannot be told for certain, is a detection at once when the recheck came right after a passing run of the tests without mutants. Otherwise it is repeated in the same way, because the mutant's own run of its narrowed tests may have left state on the destination that fails an earlier test: a test that writes a file and removes it only when the mutated code says so, while a test of an earlier suite fails on the file. A single run of all tests never shows that failure (`Fixtures/Regression/OwnLeftover`). A leak like the one above fails every time and is still Killed. With `--confirm-kills none` the first failure counts as it is.

The same repeat applies to a mutant run against all selected tests for another reason (its code was evaluated unequally often in two runs without mutants, or its tests could not be narrowed): a failure only in suites that do not reach it is run once more right after a passing run without mutants. It is not repeated for a mutant whose code the baseline also saw evaluated outside every test, when the reach cannot narrow, and for the run of `--confirm-kills full` after a detection by narrowed tests (`Fixtures/Regression/FlakyOutsideUneven`).

The recheck costs one run of all selected tests per mutant that passes its narrowed tests. Mutants that their narrowed tests kill cost nothing extra. [speed.md](speed.md#what-the-recheck-of-survivors-costs) has measurements.

`--no-recheck-survivors` skips the recheck. A mutant that passed only its narrowed tests is then reported as Survived, which in the situation above is a false Survived. Such a result is marked in every report: `narrowedOnly: true` in the JSON report and in the report for agents, "not run against all tests" in the other reports, the count in `testSelection.survivedNarrowedOnly`, and a `survivorsNotRechecked` warning.

State of another suite can also work the other way and hide a mutant from the tests that reach it. Suppose a suite that runs first sets a custom threshold in a singleton, and the mutant changes the code that falls back to a default threshold. In a run of all tests the default is never used and the mutant survives. Run by itself, the suite that reaches the mutant has no custom threshold and fails: narrowed, the mutant is Killed. (`Fixtures/Regression/HiddenByOtherSuite` is this example.) So:

- A Survived is the verdict of a run of all selected tests. A Killed, Crash or Timeout with narrowed tests means that the suites which reach the mutant detect it.
- Such detections carry `narrowedOnly: true` in the JSON report. With narrowed tests this is the normal case: in one run on a large app, more than nine in ten detections carried it. The text report counts them in one line.
- `--confirm-kills full` runs every mutant that its narrowed tests detect once more against all selected tests, and that run decides. It costs one run of all tests per detected mutant, so it is meant for a nightly run or for numbers that are published.
- A shared process has run all selected tests before it runs a mutant's narrowed tests, so the state of the other suites is present there. It can still decide whether a mutant's effect shows.

A failure of narrowed tests is a detection only if those suites pass by themselves. A suite can pass in a run of all tests and fail when only it is run, because an earlier suite sets something up for it. So the first time a combination of suites fails with a mutant, the tool runs it once by itself without mutants. If it fails there too, the suites are named in a `dependentTests` warning and the mutants that they reach are run against all selected tests.

A mutant that is run against all selected tests for one of the reasons in the list above first runs other suites by themselves: those of the tests that detected other mutants of its declaration in this run, or this mutant in the run that `--reuse` keeps. Mutants of one declaration are often detected by the same tests, and in a run of all tests those can come late.

- A detection there is a detection by narrowed tests, under the same conditions: the suites pass by themselves without mutants, and the result carries `narrowedOnly: true`. Its detail says that it comes from those suites, and `killedBy` names only the tests of that run that failed.
- A pass there is not a verdict. The mutant is then run against all selected tests as before, so a Survived is still the verdict of a run of all selected tests. A failure of that run that did not come right after a passing run without mutants is repeated after one, whatever `--confirm-kills` says, as for the recheck above: the suites run first may have left state that fails an earlier test.
- The suites are run first only when the baseline's times say that this is likely to save time. In a run that would stop at its first failing test (`--shared-process`), the tests before the first of those suites must take longer than those suites plus the baseline's time outside the tests. In a run of every test, all the other suites must.
- With several unit-test targets, the suites run first belong to one target as a rule, and that target then runs before the targets that come before it in a run of all tests. Each target runs in a process of its own in both, so only state that outlasts a process (files, settings and the keychain of the app on the destination) could differ, and the condition above covers it: the suites must pass by themselves without mutants. A pass is not a verdict, and the run of all tests that follows runs the targets in their usual order.
- The order of the tests inside a run is not changed. The runs without mutants that a failure is compared with ran the tests in their usual order, and a test that depends on what an earlier test left in the process could fail or pass in another order.
- It is not done with `--confirm-kills full` (the run of all tests decides there), with `--confirm-kills none` (nothing would show that the suites pass by themselves), for a recheck, while several workers run side by side, or with `--no-killer-suites-first`. Without `reach` it is not done at all: a Killed there means that a run of all selected tests failed, and a suite run by itself can fail where all the tests together pass (the example above).

The time breakdown at the end of the run says how many mutants ran suites first and how many of them were detected there (`firstRuns` and `firstRunDetected` in `durations.breakdown` of the JSON report). The time of those runs is counted with the runs against all tests. `Fixtures/Regression/KillerSuitesFirst` is an example: a slow suite comes before the suite that detects the mutants.


#### Choosing the tests from an earlier run: `--select-tests impact`

With a long test run, every run of all selected tests in a run costs that time again: the baseline, the first run at the start of a shared process, the mutants that run alone against all tests, the recheck of survivors and the final baseline. `--select-tests impact` makes the selection itself small, from what an earlier run recorded.

1. A run of whole files (a nightly run on the main branch) with `--select-tests reach --write-impact-map impact.json` writes, for every mutated file, the suites whose tests evaluated a switch in it, and the commit. `wholeFiles` says whether the run had every mutant of its files: it is false for a run with `--since`, `--only`, `--max-mutants` or `--shard`, whose map records what a suite reaches only through the lines that had mutants (`test-scope` then says so). `wholeSuites` is false for a run with `--only-testing` of single tests, `--skip-testing`, a test plan or tests skipped at run time, `generator` holds the settings that made the mutants, as the JSON report's `generator` does, and `testCount` and `skippedTests` the tests of the baseline.
2. A later run with `--select-tests impact --impact-map impact.json` takes the files changed since that commit (committed, uncommitted and untracked) below the root, with paths relative to it as the map's are, and selects the suites that the map gives for them, and the test suites of changed test files. Those are the types that hold tests (marked `@Suite`, with an `@Test` function, or a class that XCTest runs, whose chain of superclasses reaches `XCTestCase`, with a method named `test…` in it or in an extension), the classes that inherit tests (from such a type, from a suite of the map, from `QuickSpec` or `AsyncSpec`, along any chain of classes in the test files), the types with tests that the file extends without adding tests (a helper in an extension), and the subclasses of these in any test file (also one that git ignores, such as a generated source) or Objective-C file, which run the tests they inherit under their own names. Only a type's own declaration shows that it holds no tests: a struct, enum or protocol, a class without an inheritance clause, and a class whose first inherited name is a protocol or class of the standard library, Foundation, UIKit or AppKit from a fixed list. A superclass that the test files declare may stand for a type of another target or of an imported module, so it can show that a class inherits tests but not that it holds none. Superclasses are followed through type aliases of the test files; a class that inherits through an alias name with two meanings counts as a subclass of every changed class. A changed test file whose methods named `test…` no suite runs (a helper's `testValue(_:)`, a protocol's extension) counts as a test helper, and so does one that adds methods named `test…` to `XCTestCase`, `NSObject` or another type of the fixed lists, which every suite may inherit. A suite is taken from the map when the map has a suite of that name and the suite was there when the map was made: one test file declares a type of that name, and that file declared it at the map's commit at file level and under the same name and is not private now, holding tests or inheriting them from a suite of the map, in a map of a tree without changes (`dirty` false) whose run left no tests out (`wholeSuites` true) and covered every test target of this run, when the tree declares no other type of that name. Any other suite is new to the map, and is selected as `<target>/<suite>` when the selection has one test target (UI test targets count, targets left out as a whole with `--skip-testing` do not) and the suite is declared at file level under its Swift name (backticks around a plain name are left out); the JSON report lists it in `testSelection.impact.newSuites`. Then it runs as with `--select-tests reach`, on that selection: its own baseline, narrowing, rechecks and final baseline.

The whole selection runs instead, and the warning `impactFallback` says why, when a changed file is not a Swift file (resources, storyboards, project settings; documentation and `.github/` do not count), is not in the map (a new file, or one without mutants when the map was made), has code that ran outside the tests (app launch) or was reached by a suite that cannot be named for certain, is a test helper that declares no tests, declares beside its suites something that other files can use, or did at the map's commit (a function, a variable, a type alias or protocol, a type that holds no tests, its members or an extension of it, unless private or fileprivate, and an `#if` block at file level, whose contents are not judged: a suite that is not selected may use it; a type that the file declares counts as a suite only when no other file of the tree declares its name, and that declaration or the changed file adds tests to it that run (`@Test`, or instance methods of the type named `test…` without parameters, generic parameters, a result, typed throws, `@nonobjc` or `@objc(name)`, in a class under `XCTestCase` that is not generic, and not in an extension when a class along its chain is generic, as Objective-C does not see those), or it is a class under such a class along classes of the test files, not through a type alias, or a Quick spec; a type that the file only extends, only when the file adds such methods to such a class; the map's suites of that name and tests that other files add do not count, and nothing counts when the file or the declaring one has `#if`, whose branches may not all be built), declares tests outside a type, or has a suite new to the map whose identifier cannot be told (the selection has several test targets or none, a type of that name is nested in another type or extended by a qualified name, it has an Objective-C name or a raw identifier as its name, it is private or fileprivate (the Objective-C runtime may know it by a mangled name), it is extended through a type alias, it gets Swift Testing tests in an extension in a file that does not declare it (the suite's identifier names the declaring module), or classes outside the test files may inherit its tests), or declares a class new to the map whose tests cannot be told (a superclass that does not lead to tests and is not in the fixed lists, such as a class of the app, of the test files, of a package or in Objective-C, a protocol of the test files, a superclass written with its module, or a subclass of `XCTestCase` without methods named `test…`, which may make its tests at run time), also when other changed files chose suites; and when the map cannot be read or its commit is not an ancestor of `HEAD`. With `--root` at a directory below the top of the repository, the whole selection also runs when a file outside the root changed (another package, also one that the root depends on, or settings above the root; documentation and `.github/` do not count, and neither do the map and what the run writes: its work directory, reports, `--progress-file` and `--write-impact-map`), since the map records only files of the root: `impactFallback` names those files. A path outside the root is never read as one of the root.

Only the choice of tests comes from the map. Every verdict comes from the run's own runs, so the map cannot give a wrong Killed. The results hold among the selected suites, as with `--only-testing`, and the warning `impactSelection` says so: a test outside them may still reach or detect a mutant. A suite is in the map for a file when it evaluated a switch in that file. One that runs only lines of the file without mutants is not, and neither is one that reads a value that code of the file stored (the reasons for the recheck in [`--select-tests reach`](#--select-tests-reach)). Keep the full run as the reference, and make a new map regularly.
### Running faster

[speed.md](speed.md) has the measurements and says when each option helps. [how-it-works.md](how-it-works.md#several-mutants-in-one-process---shared-process) explains the mechanism of the shared process. This section says what the options do.

#### `--shared-process`

The test host is launched once and runs many mutants. By default the tool decides after the baseline whether to do so ([`--shared-process auto`](#--shared-process-auto), below); `--shared-process` uses shared processes for every run, and `--shared-process off` gives every mutant a test process of its own. Shared processes need an iOS simulator or macOS as the destination, tests that pass twice in a row in one process, and no UI test target in the selection. When they cannot be used, the warning `sharedProcessUnavailable` says why, and every mutant is run in a process of its own, with the same verdicts.

```bash
xcmutate run --since origin/main --workspace App.xcworkspace --scheme App \
  --destination 'id=<SIMULATOR-UDID>' --only-testing AppTests --shared-process
```

The tool compiles a small driver and starts your test host with it. Nothing is added to your test target. The driver runs your tests twice without any mutant; both runs must pass with the baseline's number of tests. With `--select-tests reach` the second of them runs only the suites that the process's mutants reach when no mutants wait for a later shared process, and the run says so (`--no-narrow-gate` makes both runs of all tests; [how-it-works.md](how-it-works.md#several-mutants-in-one-process---shared-process) says why this does not change verdicts). Then, for each mutant, it switches the mutant on, runs its tests, and switches it off. After a failing run it runs the same tests once more without the mutant. A shared process takes at most 25 mutants; the confirmations of survivors (below) run between them, so survivors get their verdicts while the run goes on.

| In the shared process | Result |
|---|---|
| Tests failed with the switch evaluated as active, directly after the same tests had passed without mutants, and passed again without the mutant | Killed (final) |
| Tests failed after another mutant's passing run, passed without the mutant, failed again with it, passed again without it | Killed (final) |
| Tests failed after another mutant's passing run and passed when the mutant was run again | Run under `xcodebuild`, in a separate process: the first failure came from what the earlier mutant left in the process |
| Tests passed | Run again in a new process, with the mutant on from the start; that run decides. With `--trust-shared-survivors`: Survived without the second run |
| The switch is evaluated before the tests start (app launch), or not equally often in the two runs without mutants (a `static let`, a cache, anything computed once per process) | Run under `xcodebuild`, in a separate process |
| The tests did not end in time with the mutant on, its switch had been evaluated as active, and the same tests had passed without mutants in this process directly before | Timeout, provisional: run again alone at the end, and that run decides ([Timeouts](#timeouts)) |
| The tests did not end in time after another mutant's passing run | The mutant becomes the first one of the next shared process. A run that does not end there is a provisional Timeout, as in the line above |
| Crash, a different number of tests, no evaluation as active, tests that still fail after the mutant is switched off | Run under `xcodebuild`, in a separate process |

A Crash is therefore always the verdict of a run under `xcodebuild`.

A mutant that has to run by itself against all selected tests (its switch is evaluated before the tests start or unequally often, the tests that reach it are not known, or nothing is narrowed) runs in a process with the tool's driver, with the mutant on from the start, and the run stops at its first failing test. Up to that test it is the run of all tests in the driver's order, which the first run without mutants of every shared process has shown to pass, so the failure is the same evidence of a Killed as in a run to the end (the switch evaluated as active, the tests passed without mutants on the destination since the last run that did not pass). A run of all tests that passes is a Survived as before. Whatever else happens (a crash, a hang, another number of tests) goes to a run under `xcodebuild` to the end. Such a Killed says so in its detail ("the run of all selected tests was stopped at its first failing test (312 of 6904 tests had run)"), carries `stoppedAtFirstFailure: true` in the JSON report, and is counted in the text report and in the time breakdown. On an app whose tests take 15 minutes, this is what such a mutant costs when it is detected early. With several unit-test targets of one test-plan configuration, each target runs in a process of its own, as under `xcodebuild`, one after another in the order of the `.xctestrun` file, each with the mutant on from its launch: the run stops at the first target whose tests fail with the switch evaluated as active in that target, and the later targets are not launched. A Survived needs every target to pass with as many tests as it ran without mutants, and the switch evaluated in one of them at least. A failure in a target whose process did not evaluate the switch, a crash, a hang or another number of tests sends the mutant to a run under `xcodebuild` to the end. This is done only when the targets come from the test-plan configuration of the `.xctestrun` file (whose order is the order `xcodebuild` runs them in; a file without test-plan configurations lists its targets without an order), when the number of tests of every target is known from the runs without mutants of the shared processes and they add up to the baseline's, for runs of all selected tests, and not with `--launch-directly`. The suites run first (above) run in the process of the one target that holds them all, stopped at their first failing test, once that target's shared process has run its tests without mutants (the order of the targets does not matter here, so this is also done with an `.xctestrun` file without test-plan configurations); suites of several targets, or of a run with several test-plan configurations, run under `xcodebuild`. The time breakdown counts the targets that were not launched and the runs that went to `xcodebuild`, with their reasons. It is not done when the `.xctestrun` file asks for the tests in random order (`TestExecutionOrdering`; the warning `randomTestOrder` says so), with several test-plan configurations, or with `--no-stop-at-first-failure`. When the tool starts the test hosts itself, a run of this kind whose host ended without a result (it did not launch, crashed or hung) goes to `xcodebuild` after the tests passed once more without mutants under `xcodebuild`. After three such runs in a row on one worker, where the mutant's run under `xcodebuild` that followed neither crashed nor hung (a mutant that crashes at startup crashes there too, and says nothing about the destination), `xcodebuild` starts that worker's later runs of this kind, still stopped at the first failing test, with the warning `directLaunchUnavailable`. A run of this kind in a host started by the tool that gives a result starts the count again; shared processes do not count either way. Shared processes keep starting their hosts as before.

The progress line says where each verdict came from (`shared process 1`, `new process`, `alone`, `alone: <reason>`), and the report has `sharedProcess` and `directLaunch` per result.

With several unit-test targets or test-plan configurations, each unit gets its own shared process, and every mutant goes through each unit. A mutant is Killed if its tests fail in one unit. It is a candidate survivor if its tests pass in every unit whose tests evaluate its switch.

When crashes and hangs cost more shared processes than kills save, the tool runs the next mutants alone until that changes. So code in which most mutants crash costs about what it costs without the option.

By default the tool starts the test host itself, without `xcodebuild`. It does so for the shared processes and for the new process that confirms a survivor. The first process it starts on a destination is a control: the tests must pass in it without mutants, in the baseline's number. If they do not, the tool goes back to `xcodebuild` for the rest of the run and reports it with the warning `directLaunchUnavailable`. The verdicts are not affected, but each survivor's second run then costs a full `xcodebuild` launch.

The same happens when a process that the tool started ends while the app is in the background. A test that opens another app or a URL sends the app there. Under `xcodebuild` a test host keeps running in the background; a host started by the tool is suspended, and the system ends it when a background task of the app does not finish within about 30 seconds. The warning names the test that was running when the app went to the background.

Some XCTest features need the test session of Xcode, which such a host does not have. [how-it-works.md](how-it-works.md#hosts-started-by-the-tool) lists what is known to work and describes the files that are kept when the tool could not start your host.

#### `--shared-process auto`

This is the default. The tool decides after the baseline whether to use shared processes, and the run says which it chose and why (also in the text report and in `durations.sharedProcessChoice` of the JSON report). A shared process saves at least one launch of the test host per mutant. It costs, once per unit, a launch and the two runs of the tests without mutants at its start (with `--select-tests reach`, the second of them runs only the mutants' suites). A unit is one test target in one test-plan configuration, and its process runs only that target's tests. Shared processes are used when the launches that the mutants would save are at least that cost:

```
mutants × launch  ≥  units × launch + first runs + second runs
```

The launch is the time the baseline needed until its first test started. The first runs are, added over the units, the baseline's time of each unit's own target; the second runs are the same, or, with `--select-tests reach`, the time of the suites of that target that reach the mutants. With one unit, these are the tests of the whole selection. When the baseline gives no time per suite (as with the default `--select-tests none`) and there are several units, the tests of all units together, the baseline's time after its first launch, are counted once for the first runs and once for the second. When the baseline's suites cannot be put into the units' targets, each unit is charged all selected tests, as before, and the reason says why. A run that is continued with `--resume` keeps the choice of the run it continues. [speed.md](speed.md#letting-the-tool-decide---shared-process-auto) says where the rule comes from. When shared processes are chosen, everything above applies, including the warnings.

With `--baseline-report`, the rule also counts how many of the mutants the earlier report expects to be detected, because the two modes differ most there. A mutant that a shared process detects costs its run there (no launch, and only its suites when the reach narrows it with the evidence of the shared process) instead of its run in a process of its own (a launch in each unit it runs in, and the whole selection unless it is narrowed without a shared process). A mutant that passes in a shared process is run again in a process of its own (unless `--trust-shared-survivors`), so it costs its run in the shared process on top. The runs without mutants after a detection are charged the same in both modes. Shared processes are then used when, added over the mutants,

```
run alone − run in a shared process − (1 − chance of detection) × run alone  ≥  the start above
```

(without the last term with `--trust-shared-survivors`). A mutant's chance of detection is 1 or 0 when the earlier report has a verdict for its stable key (Killed, Crash or Timeout; Survived or Accepted), and otherwise the share of detected mutants of its file in that report, or of the whole report, from at least 20 verdicts. When a mutant has none of these, detections are not counted and the reason says so. The JSON report gives the expected number of detections and the saving in `durations.sharedProcessChoice`.

Without `--shared-process`, `--shared-process auto` or `--shared-process off`, a run uses `auto`, except with `--launch-directly` (one process per mutant, started by the tool) and on Linux (shared processes need Xcode's `xctest` agent), where it uses `off`. In the comparisons of [verification.md](verification.md), every mutant was detected, or not, in both modes; a few that one process per mutant reported as Crash were Killed with shared processes. Both count as detected.

#### `--launch-directly` (experimental)

With `--shared-process off`, each mutant runs in a test process of its own, which `xcodebuild` starts. With `--launch-directly` (which implies `--shared-process off`), the tool starts that process itself with its driver, as it does for shared processes. The mutant is on from the start, the driver runs all selected tests in the order of the `.xctestrun` file, and the run stops at the first failing test. No process runs more than one mutant, so the option also works for tests that do not pass twice in one process.

It is used with one app-hosted unit-test target (one test-plan configuration) on one iOS simulator given by id, also with `--workers N` (each worker on a simulator of its own), with the tests in a fixed order, and only for mutants that run all selected tests. With `--select-tests reach`, a mutant whose tests are narrowed runs under `xcodebuild`. In any other setup the warning `launchDirectlyUnavailable` says why, and the run goes on as without the option. It cannot be combined with `--shared-process` or `--shared-process auto` given explicitly, and `auto` does not choose it.

| What the process started by the tool showed | Result |
|---|---|
| Every test passed, as many as in the baseline, and the switch was recorded as evaluated while active | Survived |
| A test failed, the driver named it, and the switch was recorded as evaluated while active | Killed, with `stoppedAtFirstFailure: true` |
| Another number of tests, no record of the switch, a failure that names no test, a crash, a hang, or a launch that failed | The run is made again under `xcodebuild`, and that run decides |

Before the first such run, the tests must pass once without mutants in a process that the tool started, as many as in the baseline. Otherwise `xcodebuild` runs every mutant, with the warning `directLaunchUnavailable`. The runs without mutants after a detection ([Failures caused by state left behind](#failures-caused-by-state-left-behind)) also go to processes started by the tool once that check has passed. After three processes in a row that ended without a result, where the mutant's run under `xcodebuild` that followed neither crashed nor hung (a mutant that hangs in both says nothing about the destination), the tool stops starting them and leaves the rest of the run to `xcodebuild`. With `--workers`, each worker makes this check on its own simulator before it runs a mutant there, and the check, the three processes in a row and a host that stayed in the background count for that worker only: a worker whose simulator does not take hosts started by the tool goes on under `xcodebuild` (with the warning `directLaunchUnavailable` naming the worker), while the others keep starting them. A process started by the tool writes no `.xcresult` bundle; the failing tests come from the driver's report. A mutant that crashes or hangs costs two runs: one in the tool's process, then the run under `xcodebuild` that gives the verdict. Interrupting and `--resume` work as without the option.

What it costs is compiling the driver once and one run of the tests without mutants that checks the tool's process. Compiling the driver takes seconds on a Mac and can take minutes on a new CI runner. What it saves is the launch by `xcodebuild` of each mutant's run and of each run without mutants after a detection. With one or two mutants the two can cancel out, so **a run with few mutants, such as the run of a small pull request, can be slower than the default**. With many mutants it was faster in every measured run, and `--shared-process` was faster still where it could be used. [speed.md](speed.md#one-process-per-mutant-started-by-the-tool---launch-directly) has the numbers.

The progress line of such a mutant says `started by the tool`. The JSON report has `directLaunch: true` on its result and `durations.launchDirectly` for the run ([reports.md](reports.md#the-json-report)).

#### `--workers <n>`

Mutants run on `n` destinations at once. The default is the number of `--destination` options, usually 1.

```bash
xcmutate run … --destination 'id=<UDID-1>' --destination 'id=<UDID-2>'   # your own simulators
xcmutate run … --destination 'id=<UDID>' --workers 2                      # the tool creates one more
```

- With repeated `--destination`, nothing is created or deleted.
- With one simulator and `--workers <n>`, the tool creates `n − 1` simulators of the same device type and runtime, named `xcmutate-<pid>-w<n>`, boots them, gives them the privacy settings that the first simulator has for the app under test (read from its privacy database: what it allows is granted, what it denies is revoked), and deletes them at the end, also after Ctrl-C. What `simctl privacy` cannot set (the camera, a limited access, the location) is named in the warning `workerPrivacy`; a permission dialog on a worker can stop shared processes there. A destination by name (`platform=iOS Simulator,name=…`) must name one simulator on the Mac; otherwise the run stops before the build and lists the matching ones. If a run dies without cleaning up, the next `run --workers` and `xcmutate clean` delete worker simulators whose process no longer exists.
- On `platform=macOS` the workers share the destination, and their test processes can fail each other (a port, a lock file). So every mutant that is detected while they run side by side is run again alone at the end, and that run decides (`sharedDestination`). `--workers` saves time there only on mutants that survive.
- One simulator per four cores and eight GB of memory runs at full speed. With more workers than that, the warning `workersAboveMachine` says so: the verdicts are the same, but the run can take longer than with fewer workers ([speed.md](speed.md#two-workers-on-a-small-machine)).
- The build and the baseline run once, on the first destination. Every other worker first runs the tests once without mutants. A worker where that fails is not used (`workerDropped`).
- A Timeout is run again alone after the workers are done, as with one worker ([Timeouts](#timeouts)).
- After a RunnerError the destination is checked with a run of the tests without mutants. A destination where they no longer pass is dropped, and its mutant goes to another worker.

The two options combine: each worker runs its own shared processes.

### Reusing results

`--reuse` keeps the mutants that a run killed in `<work-dir>/reuse/killed.json`. A later run with `--reuse` in the same work directory does not run a mutant again when its Killed cannot have changed. Off by default. It is meant for the loop "run, write tests for the survivors, run again".

A stored Killed is taken over only if all of this holds:

| Condition | How it is checked |
|---|---|
| Same tool, same toolchain, same way of building and testing | Tool version, `xcodebuild -version` (with `--runner swiftpm`, `swift --version` and, on macOS, `xcodebuild -version` when there is an Xcode), `--runner`, the project or package, scheme, destination, test plan, build and test arguments in their order, build settings, `--prepare`, `--only-testing` / `--skip-testing`, `--select-tests` (`impact` and `reach` differ: a Killed confirmed among the suites of an impact map was not run against every test, so runs of the two modes in one work directory replace each other's results; give them separate work directories). The toolchain version is read in the directory the build runs in. When it cannot be read, nothing is reused and nothing is kept |
| No file outside the tests changed | Every file of the repository that is not on the test side, byte for byte. One change anywhere and nothing is taken over. The files that the run writes are left out: the reports and `--history` always, `--progress-file` and `--write-impact-map` while git does not track them, so that a tracked source or test at one of those two paths is compared like any other |
| No shared test code changed | The test-side files that declare no tests (helpers, mocks, resources), and every file with tests that also declares something other files can use: a function, a variable, a type or an extension at file level, or a static member, a computed property, a method that is not a test or a nested type of a suite, unless `private` or `fileprivate`; and, whatever their modifiers, type aliases, protocols, operators and `#if` blocks at file level. Such a file is compared whole, so a change of one of its tests also counts and the mutants that any test killed are run again. A file with tests whose other declarations are all `private` or `fileprivate` is not shared test code |
| The mutant is the same | Same stable key, and the same tokens in the declaration that encloses it |
| A test that killed it is unchanged and still runs | Every file that declares or extends the test's type, or one of its superclasses, is byte-identical, and the baseline of this run ran a test with that identifier |
| The Killed was confirmed as this run asks | The stored result records the `--confirm-kills` mode of its run and whether the detection rests on the tests that reach the mutant alone; the table below compares that with this run's mode |

| `--confirm-kills` of this run | Stored Killed that are taken over |
|---|---|
| `none` | Of every mode |
| `auto` | Of `auto`, `all` and `full` |
| `full` | Of `full`; of `auto` and `all` when the whole selection detected the mutant. A detection by narrowed tests (`--select-tests reach`) that the whole selection was not asked about is run again: `full` asks every test, and a run of all tests can pass where the suites that reach the mutant fail by themselves |
| `all`, `restore` | Of the same mode only |

A stored Killed that was written by a version that did not record the mode is not taken over. A result that is taken over keeps what its run had: a detection by narrowed tests stays marked `narrowedOnly`, with the suites it ran in `selectedTests`. A mutant that is run again replaces its stored result with that of the new run.

The worktrees of a repository share the stored results ([configuration.md](configuration.md#the-work-directory)): a run whose product code differs replaces them. To keep the results of two branches, give one of them its own `--work-dir`.

Survived, NotReached, Crash, Timeout and everything else are always run again. In the report, a result that was taken over has `reused: true`, and `reuse` at the top has `reusedCount`, `storedCount` and, when nothing was taken over, `refusal` with the reason.

The option assumes three things that it does not check: what a file with tests offers other files is seen from its declarations (a test that uses another file's code in a way the list above does not name, such as an instance of another suite, is not seen), tests do not depend on each other's order or leftovers, and nothing outside the repository changed (the toolchain version is checked; the operating system and the simulator runtime are not). So make a full run without `--reuse` regularly, and when a reused result surprises you.

### Rechecking the gaps of an earlier report: `--retry-unresolved`

A run of changed lines (`--since`) leaves gaps: Survived and NotReached mutants that a later change of tests is meant to close. A later `--since` run does not look at them again when their production lines did not change, and copying their keys into `--only` by hand is easy to get wrong. `--retry-unresolved <report.json>` takes them from the earlier JSON report:

```bash
# The pull request that changed production code; its report is kept (an artifact of CI, say)
xcmutate run --since origin/main --package . --scheme Shop --destination 'platform=macOS' \
  --report json:pr-1234.json
# Later, on a branch that adds tests for those gaps
xcmutate run --retry-unresolved pr-1234.json --package . --scheme Shop --destination 'platform=macOS'
```

- **What is run.** The Survived and NotReached mutants of the earlier report, each key once. Mutants that report gives as Accepted are not run. What the earlier run did not examine (mutants not run because it was interrupted or reached its time limit, left out of a sample, without a verdict, removed with a declaration or a line that did not compile, files it could not mutate, keys of `--only` that named nothing, the other shards of a `--shard` report) is not a gap of that report: the report of the recheck names it apart (`notExaminedThen`) and does not run it. A report of any scope is taken: a run of changed lines, of named files, of the whole project, or of `--only`. The report of an earlier recheck gives its gaps without a current match or without a verdict as gaps again, and a report of `--only` names its keys that named no mutant.
- **How the mutants are found.** By their stable keys in the current sources, mutated with the current configuration (`xcmutate.yml`, the operators), as with `--only`. A key is never matched by its line number. The files of the gaps are mutated as named files, as with `--only`: the earlier run mutated them. Two things leave such a file out, and its gaps then have no current match with that reason: an `exclude` pattern (of `xcmutate.yml` or `--exclude`) that matches it now, when the earlier report is of a run of the whole project or of changed lines (scope `all`, or `diff` with `filesGiven: false`; a run that was given its files or keys did not go by the patterns: scope `files` or `only`, or `filesGiven: true` for `--since` with files; a report of changed lines from an earlier version, without `filesGiven`, counts as given its files; the report of a recheck has `filesGiven` as its earlier report was taken), and a `--package <dir>` that it is outside of, since the run builds that package only. A renamed or moved file, or a changed mutated expression or declaration, gives new keys: the old key then has no current match.
- **What each gap became.** The report's `retry` lists every gap of the earlier report once, with its earlier status and line, its status and line in this run, and an `outcome`:

| `outcome` | Meaning |
|-----------|---------|
| `detected` | This run detected the mutant with the key (Killed, Crash, Timeout) |
| `stillUndetected` | Survived or NotReached in this run |
| `acceptedSince` | Undetected, and listed in the accepted file now |
| `inconclusive` | The key gives a mutant, but this run has no verdict for it (CompileError, NotActivated, RunnerError, or not run before the run was stopped), with the reason |
| `noCurrentMatch` | No mutant of the current sources has the key, with what can be observed: the file does not exist under this run's root (deleted, renamed or moved, or the earlier run had another `--root`; the report then names the earlier root), is left out by an `exclude` pattern or `--package` now, could not be mutated, or the operator is off. Otherwise the reason says that the expression, its declaration or the path changed, or the mutant is ignored now. A gap without a match is never counted as detected |

- **Scope and gates.** The report's `scope` is `retry`. It holds these mutants only: new gaps of a run of changed lines or of whole files are not looked for, and it does not replace such a run, the one before a release in particular. As a run of `--only`, a key without a current match is a warning (`unknownKey`) and keeps a gate from passing (exit code 7). Two things end the run with exit code 7 also without a gate, as a recheck that cannot answer whether the earlier gaps are closed: no gap gets a verdict (each has no current match or is inconclusive) in a run that was not stopped, and the earlier run did not examine everything (`notExaminedThen` is not empty: closing its gaps is not closing all of them). The agent report gives them as `retryNoVerdict` and `retryEarlierIncomplete` in `incompleteReasons`. A report with the scope `retry` is refused as a `--baseline-report`.
- **Not with other selections.** File arguments, `--since`, `--only`, `--max-mutants` and `--shard`, on the command line or from a profile of the config file, are refused (exit code 64). So are a report that is not JSON, one without `results` or `keyVersion`, a result without a key, a file that is not a path inside the root (absolute, or with a `..` component), a file whose path holds a line break, another control character or an invisible format character, one file named in two spellings, and keys of another scheme than this version's or a `keyVersion` that is not an integer ([the JSON report](reports.md#the-json-report)). `since`, `maxMutants` and `failUnder` of the config file's common `run` options, and `stopWhenGateDecided` also from a profile, are not used, with a warning (a `--fail-under` on the command line judges the score of the rechecked gaps). A gap file whose path goes through a symbolic link to a directory, that is a symbolic link to a file outside the root that git does not list, or that is not a regular file of UTF-8 text is not mutated, and its gaps have no current match.
- **The earlier report is kept.** A report of this run, `--progress-file`, `--history` or `--write-impact-map` at the same file is refused (exit code 64), as any output at the file of an input is ([Options](#options)).
- **The accepted file is not written.** To accept a gap that cannot be detected, use [`accept`](#accept).

The text report adds a section that starts with `Recheck of <n> earlier gaps`: the counts per outcome, the earlier report's scope, commit and version, and each gap with its key. The Markdown and comment reports give the counts in one sentence and say that the gaps without a current match or not run have no result and are not among their mutants; the GitHub annotations and the Xcode warnings add one warning with the number of gaps that have no verdict in the run; the other formats show only the mutants that were run.

### Failures caused by state left behind

A test can fail because of what an earlier run left behind, and not because of the mutant that is on. Reported as Killed, such a mutant hides a gap.

```swift
func testParseWritesAuditLine() throws {
    try append("parsed", to: auditFile)               // a file with a fixed name
    let value = try XCTUnwrap(Parser.parse("42"))     // mutant A returns nil: the test ends here…
    XCTAssertEqual(try lines(of: auditFile).count, 1) // …the next run finds two lines: this fails for mutant B, whatever B is
    try FileManager.default.removeItem(at: auditFile) // …and removes the file, so nothing is left to see afterwards
}
```

A failure is therefore attributed to the mutant only when every test of the mutant's run has passed without mutants on that destination since the last run there that did not pass. `--confirm-kills` says how far the tool goes to establish that:

| | One process per mutant | Shared process | Several workers |
|---|---|---|---|
| `auto` (default) | After a run that did not pass (failed tests, a crash, a timeout, a RunnerError), the tests of the next mutant are run once without mutants on that destination before it. A crash, and a run against all selected tests (the recheck of a survivor, or a mutant run alone for another reason) that failed only in suites that do not reach the mutant ([Selecting tests](#selecting-tests)), are repeated after a run without mutants | A failing run that did not come directly after a passing run of the same tests without mutants is repeated after one; only a second failure is Killed | What workers detect while they share one destination is run again alone at the end |
| `all` | As `auto`, and a failing run that came after another mutant's passing run is repeated after a run without mutants; it must fail again | Every failing run is repeated | What workers detect while running side by side is always run again alone at the end |
| `none` | A failing run counts as it is | The failing run and the run without the mutant after it | n/a |
| `full` | As `auto`, and with `--select-tests reach` a mutant that its narrowed tests detect is run once more against all selected tests ([Selecting tests](#selecting-tests)) | The same | The same |
| `restore` | As `auto`, but the run without mutants after a run that did not pass is replaced by putting the destination back (below) | The same, for the runs before a new shared process | As `auto` (one worker only) |

`--confirm-kills restore` is for an iOS simulator with app-hosted unit tests and one worker. Right before the baseline, the tool installs the host app and takes a copy (APFS clones) of the app's data container, its App Group containers and the simulator's keychain. After a run that did not pass, it stops the app and the simulator's preferences and keychain daemons (it finds them in a list of the processes by `ps`, asked once more when it did not answer within 30 seconds, ended with an error or did not list the simulator; a daemon that has not ended 10 seconds after it was asked to is killed, and the tool waits up to 20 seconds more), and puts the copy back instead of running the tests without mutants; the pasteboard's text is put back too when a test changed it (text that came from the Mac's pasteboard is not kept; the pasteboard is emptied instead). Then it compares what the copy does not cover with the state at the copy: the keychain by access group, the pasteboard (unless everything on it came from the Mac's pasteboard: a booted simulator takes what is copied on the Mac within seconds, without Simulator.app, and what a test wrote is then gone; a test that reads the pasteboard depends on the Mac, which the mode's assumption below excludes; a pasteboard that differs is read again after 1, 2 and 4 seconds (no wait starts that would end more than 15 seconds after the first, counting the time of the readings) before it counts, and a value that stayed through those waits once counts at once later in the run. After a first reading that `simctl` did not answer under load, which says nothing about what a test left, a later reading counts as a single reading would; after one that it answered (also the reading before the copy was put back), only the snapshot's own value stands for the snapshot, not an item from the Mac, which could be what a test wrote coming back from the Mac's pasteboard), the app's privacy permissions, its notifications, the App Groups of other apps that are neither Apple's nor only those of the apps that come with the simulator's runtime (`simctl listapps` names them as System; the system writes to them by itself, as to those of Shortcuts and the TV app), the number of records in Photos and Contacts, and in Calendar the number of items outside subscribed calendars and the number of subscribed calendars (apps cannot write to subscribed calendars, and the system refreshes the items of the holidays' calendar by itself). What the tests give those apps of the runtime through the system, such as Siri and Shortcuts donations, is not compared. The system adds the holidays' calendar a few minutes after a new simulator first boots, and on a loaded Mac more than ten minutes after: when it comes after the snapshot, with the same items and the same other subscribed calendars, it is taken into the snapshot, also when the Calendar database did not exist yet at the snapshot, after a run of all the tests without mutants passed in that state, since the baseline did not pass in it (a test that removes the calendar later is still noticed); when tests fail in that run, the warning `restoreCalendarNotPassed` names them, and the calendar counts as a difference for the rest of the run. When Calendar differs otherwise, the warning `restoreFellBack` ends with its numbers in the snapshot and then. When any of them differs, or putting back fails, the tests are run without mutants as with `auto`; the warning `restoreFellBack` counts such cases with their reasons. The mode assumes that the tests depend on nothing outside the simulator (a server, a file on the Mac) and give the same result from the same state; choose it only when that holds. It also puts back the keychain of the whole simulator, so use a simulator that serves only these tests. On macOS, for tests without a host app, and with several workers it is not used (warning `restoreUnavailable`), and the runs are made as with `auto`. The final baseline and the recheck of survivors are not replaced. `durations.confirmation` has `restoredStates` and `restoreFallbacks`.

A mutant whose tests are narrowed needs a run without mutants of its own suites only, and suites that have already passed since the last failing run are not run again. State that fails a test outside the next mutant's suites is noticed later: when a mutant with that test comes up, or by the run of all selected tests after the last mutant. It is never counted as a detection.

When the run without mutants fails, either the earlier run left something behind or a test that failed does not always pass (random inputs, the time, the order of tests); the tool cannot tell which. It reports the failure with the mutant of the earlier run and the tests that failed (`stateLeak`); when the test process crashed, the warning says so, with the test that was running when that is known, since a test that crashes now and then is as likely a cause. It then runs the tests again without mutants until they pass (three times at most) and goes on. A destination where they do not pass again is dropped. When none is left, the remaining mutants are RunnerError.

Files are a frequent case: a test writes next to its source or into the current directory (the work copy under `--runner swiftpm`) and removes the file at its end, which a test process that crashes never reaches. The work copy belongs to the tool, so with one worker the tool removes the files and directories that appeared there since the baseline after each run without mutants that does not pass, before the next try, and names them in the `stateLeak` warning. It also removes them before a mutant's run is made again after a run that gave no result. Files that existed after the baseline and were changed are left as they are, and so is anything outside the work copy. With several workers the work copy is shared and nothing is removed; the `workerDropped` warning names the files that appeared there. Either way a verdict still needs runs without mutants that pass.

State can also outlast the process. A new process does not clear the app's data on the simulator (files, a database, settings), so a mutant's run can leave something there that makes a test of the next process fail, or ends that process. Because the tool runs a mutant only after its tests have passed without mutants, this costs repeated runs and does not make a wrong verdict. A process that ends without a result right after a failing run is reported with the warning `possibleStateLeak`.

With one process per mutant, every detected mutant is followed by one more launch of the test host. In a shared process the checks add little ([speed.md](speed.md#what-the-runs-without-mutants-cost)). `--confirm-kills none` saves the time and brings back the wrong results above.

`auto` does not rule out three cases. `all` rules out the first two.

- With one process per mutant, a mutant whose tests pass leaves state on the destination. For example, the product code that removes a cache file is mutated away, no test notices, and the stale file fails a test of the next mutant. (When the next run is the same mutant's run against all selected tests, after its narrowed tests or the suites run first passed, every mode that confirms detections repeats a failure there after a run without mutants.)
- With several simulators as workers, tests share something outside the simulator, such as a port on the Mac.
- In a shared process, state that fails no test without a mutant does so together with a later mutant. Only a separate process tells, so the reference for a doubtful result is a run without `--shared-process` (with `--only <key>`).

### Timeouts

A mutant that turns a loop endless is detected by the clock, and the whole timeout is waited for. The timeout is taken from the baseline. "Factor" and "constant" are `--timeout-factor` (default 3) and `--timeout-constant` (default 30 s).

| Run | Timeout |
|---|---|
| All selected tests under `xcodebuild` | baseline duration × factor + constant. With `n` workers the first term is multiplied by 1 + 0.25 × (n − 1) |
| Narrowed tests under `xcodebuild`, or in a new process started by the tool | (what the baseline spent outside the tests + what these suites took in the baseline) × factor + constant, and never more than the line above |
| Under `xcodebuild`, until the first test starts | what the baseline needed until its first test started × factor + constant, and never more than the limit of the whole run |
| Under `xcodebuild`, once the first test has started | the limit of the whole run less factor × what the baseline needed to get to its first test; at least the constant |
| Under `xcodebuild`, one test | no test or suite starting or ending for longer than the longest such time of the baseline × factor + constant. Used only where it is at most half of the line above |
| One run inside a shared process, all selected tests | the longer of the two runs without mutants × factor + 10 s |
| One run inside a shared process, narrowed tests | what these suites took in the baseline × factor + 10 s + a tenth of the line above |

Notes on the limits under `xcodebuild`:

- The start of the first test is read from the log of `xcodebuild` and from the baseline's trace file. If neither shows it, the time the baseline spent outside its tests is used, and the longest suite stands in for "one test". A run prints the limits in use, and warns (`limitsNotInUse`) when the limit until the first test and the limit for one test are not.
- A run that is stopped before its first test, or by the limit for one test, is repeated once before it counts as a Timeout. A host can be slow to start for reasons that have nothing to do with the mutant.
- A run that is stopped counts as a Timeout only with the record that the mutant was evaluated while active. Otherwise it is a RunnerError.
- A Timeout is provisional, with one worker as with several: the mutant is run once more, alone, after every other mutant has had its run, and that run decides. A machine that something outside the run loads can make a mutant that would survive go past the limit, and a Timeout counts as detected. The mutant is a Timeout only when that run is stopped at a limit as well. A mutant that really loops forever therefore costs two limits. A run that is interrupted, or that reaches `--time-limit`, before that run leaves the mutant without a verdict (`pendingKeys`).
- A run is also stopped when `xcodebuild` writes that it restarts the host after an unexpected exit. The result is a Crash, confirmed by a second run like every Crash. It is named with the test that was running when the host ended, if the log shows exactly one. When that test had failed an assertion before the host ended, the mutant is Killed.
- `xcodebuild` writes the same line after it ends a test that went past the execution time allowance of a test plan (a test plan with test timeouts on, or `-test-timeouts-enabled YES`). When the log has, before that line, XCTest's `Test Case '-[…]' exceeded execution time allowance of …` or Swift Testing's `✘ Test … recorded an issue …: Time limit was exceeded: …` for a test that was running, that test did not end and no test or suite started after it, and the log has no line of a process going down (as in the next item), the run is not a Crash. It is stopped in that test, as by the limit for one test: it is repeated once before it counts as a Timeout, and the `detail` quotes the line. A crash report of the host, as in the last item below, still makes it a Crash. When that test had failed an assertion before the line, the run is a Crash in that test, and the mutant is Killed as above. The line itself is not taken as a failed assertion: when the run stays a Crash, it is not Killed for that line.
- When a limit is reached and the log shows a process going down with no test started after it (`Fatal error:`, `Precondition failed:`, `Assertion failed:`, `*** Terminating app due to uncaught exception` or `libc++abi: terminating`), the run is not stopped yet: it gets as long again as the limit that was reached, once in a run. A host that has trapped can take a long time to end, on a loaded machine longer than the limit, and that time is not the mutant's. If `xcodebuild` writes in that time that it restarts the host, and not after a test exceeded the execution time allowance of a test plan, the run is a Crash as above, and the `detail` quotes the line and says how long after the limit the restart came. Otherwise it counts as stopped where the limit was reached and is judged as below: when that time runs out, as soon as a test starts after the line, or when the run ends on its own in that time without the restart line. The line itself is not taken as evidence of a crash: it does not say which process wrote it.
- When a limit stops a run after its tests have started, the tool looks for a crash report that the host wrote during the run on that simulator. With one, the run is a Crash. Without one, the run is also a Crash when the log has the host's own line `*** Terminating app due to uncaught exception` (with the host's name and process ID before it) and no test started or ended after it. The `detail` of the result quotes the line.

A mutant that only makes a test slow can be a Timeout too: a test that takes 0.1 s in the baseline and 40 s with the mutant is stopped by a limit of 30 s. The `detail` of a Timeout says which limit stopped the run and with which numbers. The time reported for such a mutant includes the run that was stopped and the run that was made again. If you see a Timeout that you do not believe, run that mutant alone (`--only <key>`) and raise `--timeout-constant`.

The remaining time in each progress line is an estimate. While fewer than three runs of a kind that is still to come have been seen, the line says `roughly` instead of `about`. Mutants that crash or hang come last and cost many times what the others cost, so the estimate can go up. A run alone against the whole selection is counted apart from one against narrowed tests (before any was seen, as about one run of every test), and with `--confirm-kills` the run without mutants that follows a run that did not pass is counted with it.

### Mutants that do not compile

Mutation is syntactic, so some mutants do not type-check. When the build fails, the tool finds the mutants responsible, marks them CompileError and rebuilds without them. It widens the search step by step:

1. the mutated branch that contains the diagnostic's line and column: that mutant only;
2. the switches on the diagnostic's line: that mutant when it is the only one (when the error is in none of its branches, it is confirmed by the builds made anyway: if a later build without it fails on that line again, the error may come from another mutant, and it is kept with `collateral: true` instead, not examined. When the build passes and this mutant was the only one removed, it stays a CompileError of its own with no extra build; when others were removed with it, one build with all of them added back tells: it passes, they are run; it fails, they are added back one at a time, and one that fails is built with nothing else added: it fails, a CompileError of its own; it builds, its error needs mutants put back before it, and it goes with `collateral: true`. A mutant counts as examined only when a build that passes fails with that mutant alone added. These builds have a limit of their own, `--max-bisect-builds`; what is left when they run out is `collateral`); when there are several and the error is in none of their branches, bisection among them finds the one that fails (the others stay in the run). One that was shown to fail only with other mutants in the build is built once more without them; if it builds then, the error needs several of them together, and it goes as collateral. If the bisect builds run out (`--max-bisect-builds`) or the build fails without all of them and its errors pin no other mutant as in 1 to 3 (a mutant that they pin is removed first, as collateral, and the line stays in the build; a cause that would need its own bisection is not followed), the rest of the line is removed with `collateral: true` and the warning `compileErrorLineUnresolved` says why;
3. the declaration containing the line: all its mutants, with `collateral: true` in the JSON report;
4. no match (inside a macro expansion, another file): bisection, up to `--max-bisect-builds` builds.

The mutants with `collateral: true` (step 3, and what step 2 could not bisect) were not examined, so they keep a gate from passing ([reports.md](reports.md#gates-and-exit-codes)). Put `// xcmutate:disable` … `enable` around the declaration to leave it out knowingly, and please report the shape of code that caused it.

A build failure without any compiler error (a wrong scheme, a script phase, linking, signing), or one that persists with every suspect removed, is not caused by a mutant, and the run stops with exit code 2. The message shows the error lines of the log.

`xcodebuild` refuses the macros of Swift packages that have not been trusted on the machine ("Macro “…” from package “…” must be enabled before it can be used"), which is the case on a new CI machine. `--build-arg=-skipMacroValidation` builds them without that check, and with it every macro of the packages that the project depends on is trusted; `init` writes the option into `run.buildArg` when it is given to `init`. When the log has that error, the message of `init` and `run` names the option, and `run` stops with exit code 2 at once, without looking for a mutant in the compiler's errors that follow from it.

### When the build cannot find a file

The work copy contains what git tracks plus untracked files that are not ignored. Ignored files (generated sources, local `.xcconfig` or `.plist` files, `Pods`) and anything outside the repository are missing. When the build log has a "file not found" error, the tool points this out and suggests creating the file in `--prepare`:

```bash
--prepare 'cp "$XCMUTATE_ORIGINAL_ROOT/Config/Local.xcconfig" Config/ && xcodegen generate'
```

### Interrupting and resuming

- When a mutant has its result, one line is appended to the journal and synced. It holds every run the result rests on (exit code, test summary, activation record, duration), the test count they were compared with, and the fields of the report that the runs do not give (the detail, the narrowed tests, `stoppedAtFirstFailure`, an `unconfirmedKill` warning). `--resume` judges the verdict again from the last run. It takes a result over only from a whole line, and only when that verdict is the one that was recorded. A mutant whose line was cut off when the run stopped is run again, so a first failure is never read without the run that followed it. A journal written by an earlier version of the tool (one line per run) cannot be continued.
- Ctrl-C, SIGTERM or SIGHUP stops the child processes, writes the reports for what has finished and exits with 130. The report has `interrupted: true` and the keys that were not run in `pendingKeys`. A second Ctrl-C exits at once.
- `--time-limit <duration>` does the same when the time is up, counted from the start of the run. The report also has `timeLimitReached: true` and a `timeLimit` warning. The exit code is 0 without a gate. With a gate it is the code of a gate that the results so far already fail, and otherwise 7. `--fail-under` fails then only when the score could not reach it even if every mutant not run were detected. If the time is up during the build or the baseline, there is no report and the exit code is 2.
- A stop after the last mutant, while the destinations are brought back to a state without mutants or during the final baseline (the check for state left by earlier runs), leaves every mutant with a result and `pendingKeys` empty. The report then has `stoppedCheck` (`settlingDestinations` or `finalBaseline`), and the warning says that the check was not completed. With `--time-limit` and a gate that the results do not already fail, the exit code is 7, as when mutants are left. The journal is marked finished only when every mutant has a result and every check reached its outcome, so `--resume` can continue such a run: it takes the results over, builds, runs the baseline and the checks of its own. It cannot repeat the check that was stopped: it makes the work copy anew (files that tests left there are gone), the simulators that the tool made for workers are deleted when a run ends, and a destination may have run other work in between. The warning `checkNotRepeated` and `checksNotRepeated` in the report say so (also when the run ended in its checks without a report, as after a second Ctrl-C), the warnings `stateLeak` that the stopped run had given are reported again, a gate is not confirmed (exit code 7), and the results are not kept for `--reuse`. Run without `--resume` to have them checked. The start of the checks is written to the journal right after the last result; a process that is killed between the two writes is not told apart from a run stopped during its mutants. A run stopped while mutants were still pending is continued as described next.
- `--stop-when-gate-decided` does the same when the result of the requested gates can no longer change. The report has `gateDecidedEarly: true`, `gateDecision` and a `gateDecided` warning, and the exit code is the gate's result.
- `--resume` with the same options runs the mutants without a result and the detections of the earlier run (next item), and takes over the other results. The build and the baseline are repeated. The time limit is not compared, so a run that the limit cut short can be continued with another limit, or none.
- `--resume` runs every detection of the earlier run (Killed, Crash, Timeout) again from the start, as if it had no result, with every `--confirm-kills` level. A detection is checked for state left behind by the runs without mutants that follow it on its destination and by the final baseline ([verification.md](verification.md)), and the earlier run may have stopped before them; the resumed run gives it those checks as a run that is not stopped does, and its verdict may differ from the earlier one. Survived, NotReached and CompileError are taken over: no such check changes them, and a result that still waits for a run that decides it (the run of all tests for a survivor of its narrowed tests, a run without mutants that confirms a failure) is not in the journal yet, so that mutant runs from the start too. They run after the mutants without a result, so that each resumed part gets further. A detection usually stops at its first failing test, so running it again costs less than the survivors that are taken over; but each resume runs the detections of every earlier part again, so the part that completes a run cut into parts needs the time for all of them. A resumed run that is stopped before it ran a detection again lists it in `pendingKeys`. The results that a run stopped in its checks after the last mutant had written before those checks started are the exception above: they are taken over, with `checkNotRepeated` ([#491](https://github.com/RyoHirota68/xcmutate/issues/491)).
- `--resume` is refused (exit code 2), with a message that says what changed, when the tool version, the repository state (HEAD, uncommitted changes, contents of untracked files; the untracked files that the run writes, which are the reports, `--history`, `--progress-file` and `--write-impact-map`, are left out, also when their path goes through a symbolic link, while `--impact-map` and the other inputs count with their contents), the list of mutants, the baseline's test count, or an option that decides results has changed. Those options are `--runner`, the `xcodebuild` or `swift` arguments, `--prepare`, the timeouts, `--select-tests`, `--no-recheck-survivors`, `--max-mutants`, `--shard`, `--shared-process` (and `auto`), `--trust-shared-survivors`, `--no-direct-launch`, `--no-narrow-gate`, `--no-stop-at-first-failure`, `--no-killer-suites-first`, `--workers` and the destinations, `--confirm-kills`, `--reuse`, `--copy-scope`, `--max-rebuilds` and `--max-bisect-builds`. With `--select-tests impact`, the contents of the map are part of what is compared, and after the build the suites that the map comes to must be those of the run being continued, or its fallback to the whole selection: a map that changed in place is refused even when it selects as many tests. Changes to files that git ignores, and the Xcode version, are not covered.
- The journal is read without changing it, while another run may still be writing it, too. Only one kind of damage is repaired, and only by `--resume`: a last line without a line break, which a process that stopped while writing leaves. The line is cut off just before the resumed run writes its first record, so a resume that is refused for any of the reasons above leaves the file as it is; the mutant of that line has no result and runs again. If the cut fails, nothing is written to the journal, and the run stops with the error. A line that ends with a line break but cannot be read was written whole, so it is not a stopped write: `--resume` is refused with its line number and byte offset, does not skip it (a later result or the start of the checks may follow it), and leaves the file as it is for inspection. So is a journal whose first line cannot be read. To start anew, run without `--resume`: that replaces the journal (`journal/observations.jsonl` in the work directory) without repairing it first, so copy the file before if you want to keep it.
- `run` takes a lock on its work directory and holds it until its reports are written, also those that `--reporter` puts under the work directory (`report/`). A second run with the same `--work-dir` stops with exit code 2 and names the process that holds it, and `clean` skips the directory until then. Without `--work-dir`, the second run takes another default directory of the repository (`<hash>-2.noindex`), which starts without a build ([configuration.md](configuration.md#the-work-directory)).
- The worktrees of a repository share the default work directories. A run does not take a directory that holds an unfinished run of another `--root`; it takes the next one, so `--resume` in the worktree that was interrupted finds its run in the directory where it was left. `--resume` continues the latest run of the same `--root`. It stops with exit code 2 when no directory of the repository holds a journal of that `--root` (it names the directories it looked in), when that run finished, and when another process is using its directory (it names the process). A run without `--resume` gives up the unfinished runs of its `--root` in the other directories, with a note, when it starts its own journal; a run that stops before (a wrong option or config value, an unreadable `--baseline-report`, Ctrl-C while the mutants are made) leaves them. The journal is started before the build.

## init

`xcmutate init` finds out how the project is built and tested, tries it, and writes the run options into `xcmutate.yml` ([the keys](#run-options-in-the-config-file-run-and-profiles)).

```bash
xcmutate init                                   # a package: tests on macOS
xcmutate init --destination 'platform=iOS Simulator,name=iPhone 17 Pro' --scheme App
xcmutate init --yes --dry-run                   # print the file; take defaults instead of stopping at open choices
xcmutate init --path Sources/Cart               # take the sample of the trials from the files below Sources/Cart
xcmutate init --skip-testing AppTests/FlakyTests   # leave out tests that fail without mutants (written into `run`)
xcmutate init --runner swiftpm                  # a package, built and tested with SwiftPM (the default on Linux)
```

With `--runner swiftpm`, and on Linux, where it is the only runner, `init` sets up a Swift package that is built and tested with SwiftPM ([Running the tests with swift test](#running-the-tests-with-swift-test)). It takes the `Package.swift` at the top of the repository, or the directory given with `--package`, and refuses `--workspace`, `--project`, `--scheme`, `--package-cache`, and a `--destination` other than `platform=macOS` (on Linux, any `--destination`). There is no scheme to find and no build in the checkout (step 2): the build of the first trial is the first build. With `--prepare`, the package is looked for in a copy of the project after the command, which may create it. The file gets `runner: swiftpm` and neither a scheme nor a destination, and no `writeImpactMap`, since `--select-tests impact` does not work with SwiftPM yet. On Linux there is no second trial, because shared processes and `--select-tests reach` are not available there: the file gets `sharedProcess: false`, the profiles have no `selectTests`, and every mutant runs all tests. `--only-testing` and `--skip-testing` go to the trials and into `run` as with `xcodebuild`; their target names are not checked first, since there is no build to read the targets from.

1. It finds the workspace, project or package at the top of the repository and its scheme (with several schemes it stops and lists them, unless `--yes` takes the one named after the project; for a package, `<name>-Package` when there is one, since a product's own scheme has no tests), the default branch, and the cores and memory of the Mac. One workspace wins over a `Package.swift` beside it; when that workspace lists no scheme (it may refer to a project that is no longer there), the message says that `--package .` sets up the package.
2. It builds for testing and reads the `.xctestrun` file: the unit-test targets (UI test targets are left out with `onlyTesting`, unless `--only-testing` was given or `--skip-testing` names every UI test target), the test-plan configurations (with several, the first is chosen with `onlyTestConfiguration`), whether the tests are hosted by an app, whether they run in random order.
3. It runs a sample of mutants (`--sample`, default 10) twice with `run`: with one process per mutant (`--shared-process off`), and with `--select-tests reach --shared-process` (and `--confirm-kills restore` for app-hosted tests on a simulator). When the second trial's options are not written, a third trial runs the same mutants with `--select-tests reach --shared-process off`, and decides whether the profiles keep `selectTests: reach`. A third trial that does not complete does not stop `init`: every mutant then runs all tests, as in the first. No other trial runs: `init` makes at most three, and the third only when the second is not used. An interrupt (Ctrl-C) during a trial stops `init` without writing anything: a trial cut short decides nothing. The sample is taken from the Swift files given as arguments, else from those below `--path <directory>`, else from those below the current directory when it is inside the repository (tests, generated code and the `exclude` patterns left out), else, with `--package` below the root and `init` started where a run takes that root by itself (not with `--root` from elsewhere), from the files of that package as `run --package` takes them from the root (`init` says how many; a package without a file to mutate stops `init`, which does not take the other packages instead), else from the whole repository. A run in the default mode that does not complete stops `init` with the reason ([below](#when-init-stops)). On a simulator the trials use one of their own, created like the given one with its privacy settings for the app under test (as the worker simulators of `--workers` get them), and deleted at the end.
4. It compares each later trial with the first, mutant by mutant. A trial counts as giving the same verdicts only when it completed, its baseline ran the same number of tests, its report lists the same mutants of the sample (each once), every mutant has the same result in both (also CompileError, RunnerError, Ignored and NotActivated: a mutant that became CompileError in one trial is a difference, not a mutant to leave out), and at least one mutant was run. Only then is its time per mutant compared. Shared processes are chosen when the second trial agreed, started at least one shared process and was faster per mutant; `confirmKills: restore` in addition only when it put the simulator back at least once and never fell back to a run without mutants (a trial that never needed to put it back shows nothing). When the trial put the simulator back but restore is not written, its time does not show shared processes to be faster without restore, and the third trial decides as below. Otherwise the third trial decides: `selectTests: reach` stays when it agreed and was faster per mutant than the first; when it gave another result, did not complete, or was not faster, every mutant runs all tests, as in the first trial, and the nightly profile writes no impact map (the map needs `selectTests: reach`; its comment says what to add once a run with reach agrees). `init` says the choice, the number of verdicts compared, the trial the times come from and the first reason why a faster setting was not chosen, and writes the same above the run options. With `--profile` naming a profile that `init` wrote without `selectTests`, `plan` does not offer `--select-tests reach` again: it lists it under `deferred` and points to the comment in the file.
5. It writes a `run` object (container, scheme, destination, test targets, `sharedProcess: false` when the trial did not allow shared processes, and `buildArg`, `packageCache`, `workDir`, `onlyTesting` and `skipTesting` when they were given to `init`; a `--prepare` command only as a comment, since the file cannot hold it) and two profiles: `pr` (`since` the default branch, or `null` when there is none, which [asks for a base](#a-profile-that-asks-for-a-base); `selectTests: reach`, `sharedProcess: auto` and `confirmKills: restore` when the trials allowed them) and `nightly` (`selectTests: reach` and `writeImpactMap` when the trials allowed the selection, `sharedProcess`, `timeLimit`, `workers` by the cores and memory). `sharedProcess: auto` lets each run decide from its own number of mutants; when a small run chooses one process per mutant, that combination was not measured by the trials, and the comment says so, as it does for `workers`, which the trials (on one simulator) did not measure either. Each choice has its reason in a comment above it, and a comment says roughly how long a pull request with 50 mutants takes after the build, and which trial it was measured in (the one that ran as the `pr` profile: the second when its options are written, the third when the profiles keep its `selectTests: reach`, else the first): the time per mutant run, for the share of the sample's mutants that were run, plus what does not grow with the number of mutants (the baseline, the final baseline, the runs without mutants at the start of a shared process).

- The destination of a simulator is written by its name and OS version (`platform=iOS Simulator,name=…,OS=…`), unless another simulator has the same name and version; then it is the UDID. A CI machine or another Mac often has other simulators: give the destination there on the command line (or with the input `destination` of the GitHub Action, which boots the simulator), which wins over the file. For a simulator the file says so in a comment at the top.
- `workers` in `nightly` is the value for the Mac where `init` ran (its cores and memory), and its comment says so.
- `workers` is written only when the privacy settings of the simulator could be given to another simulator (read from its privacy database; a camera permission, for one, cannot be set with `simctl privacy`).
- The impact map goes outside what git tracks and outside any work directory (`clean` removes those): `.build/xcmutate/impact.json` when git ignores `.build`, else `~/Library/Caches/xcmutate/impact-<repository>-<hash of its path>.json`. A map inside the tracked tree would make the working tree dirty.
- Paths given to `init` (`--package-cache`, `--work-dir`) are written relative to the directory of the config file, unless they were given as absolute or from `~/`.
- The trials work in a directory of their own in the temporary directory (`xcmutate-init`), or in the `--work-dir` given, which `init` locks as a run does. When `init` stops on a failure, it removes its builds and copies and keeps only the logs that the message names; a full disk is said as such, with the free space. The next `init` removes what an earlier one left, and the simulators of trials that were killed. Versions up to 0.21.0 worked in the temporary directory itself: what an `init` of those versions left there when it was killed (`xcmutate-init-<pid>`) is not removed by later versions and can be deleted by hand.
- A value of `--only-testing` that names a test target of the scheme but no test that ran in the baseline of trial 1 (a misspelt suite, for one) gets the run's warning `testFilterUnmatched`, as does a `--skip-testing` value whose tests still ran. `init` shows these warnings after trial 1 and still writes the values into `run`: correct them and run `init` again, or change them in the file afterwards. When the trial ran no test at all, `init` stops: its message names the values that the run could tell matched no test, and lists the other causes (the test plan or the scheme, targets without tests). A `--skip-testing` suite or test that does not exist is not seen, by `run` either ([reports.md](reports.md#warnings)).
- The build of step 2 runs in the checkout itself. The trials, like every run, build a copy that leaves out what git ignores ([below](#when-the-build-cannot-find-a-file)). When the project needs files that git ignores (generated sources, a local `.xcconfig`), give `init` the same `--prepare '<command>'` that a run would take. The config file cannot hold it ([above](#run-options-in-the-config-file-run-and-profiles)): `init` writes it into `run` only as a comment, and its last line says to give it to each run (`xcmutate run --profile pr --prepare '<command>'`). With `--prepare`, the build of step 2 builds such a copy as well, after the command, and each trial runs the command in its own copy; the checkout is not changed. The command runs in the copy, with the original directory in `XCMUTATE_ORIGINAL_ROOT`.
- With `--package` and a workspace or project beside its `Package.swift`, steps 1 and 2 run in a copy of the project without them, as a run builds the package ([`--package`](#options)); the checkout is not changed.

### When init stops

The message names the phase that failed in brackets, as a run names its stage, and what it was working on:

| Phase | What failed | What the message adds |
|-------|-------------|-----------------------|
| `[discovery]` | Finding the workspace, project or package, the scheme (`xcodebuild -list`), a booted simulator, the files of the sample; after the build, the test targets that `--only-testing` and `--skip-testing` name | The error lines of `xcodebuild -list`, and the option that settles it (`--scheme`, `--destination`, `--path`); for a test target that the scheme does not have, a UI test target given to `--only-testing`, or no unit-test target left to run, the test targets of the scheme |
| `[prepare]` | The `--prepare` command in the copy for the build of step 2 | Its status and the last lines of its log, and the log |
| `[build]` | build-for-testing in the checkout (step 2), or with `--prepare` in a copy after the command (with `--package` and a workspace or project beside the package, in a copy without them), with the container, scheme and destination | The error lines of the build and its log. For a known cause, the next step: a destination that names no device, an unknown scheme, signing, packages that cannot be fetched, package macros that were not trusted (`--build-arg=-skipMacroValidation`, [above](#mutants-that-do-not-compile)), a file that was not found |
| `[trial 1 (one process per mutant): <stage>]` | A trial run, which stopped at the stage of `run` named after the colon (`prepare`, `build`, `baseline`, …) | What the run said, with the paths of its logs, which `init` keeps. For a file that the build in the copy did not find: `--prepare`. For a baseline that fails: the tests must pass without mutants, so fix them or leave them out with `--skip-testing`; under xcodebuild (not under `--runner swiftpm`, whose `swift test` passes them all), environment variables reach the tests only with the prefix `TEST_RUNNER_` ([below](#tests-that-read-environment-variables)); and the trial ran on a new simulator, so a test that depends on the state of yours can fail there. For a baseline that ran no test: the possible causes (the values given to `init`, the test plan or the scheme, targets without tests) and how to list the tests (`swift test list`, or `xcodebuild test -enumerate-tests`), not `--skip-testing`. Without a message from the run, the last lines of its output |
| `[write]`, `[disk]`, `[setup]` | Writing the file, a full disk, the work directory given | What was not written, or the free space |

#### Tests that read environment variables

`init` and `run` run the tests with `xcodebuild`, which does not pass the variables of its own environment to the test process. A variable reaches the tests only when its name starts with `TEST_RUNNER_`, and then without that prefix: with `TEST_RUNNER_CI=1` in the environment, the tests read `CI=1`. A test that skips itself on CI with `XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)` is skipped under `swift test` there, but runs, and may fail, under `xcodebuild`. Set `TEST_RUNNER_CI=1` in the job, or leave the test out with `--skip-testing` (to `init` as well, which writes it into `run`). Checked with Xcode 27.2 on macOS: `CI=1` and another variable did not reach the test, and `TEST_RUNNER_FOO=1` reached it as `FOO=1`. A test host that `--shared-process` starts itself gets the same environment ([how-it-works.md](how-it-works.md#several-mutants-in-one-process---shared-process)). With `--runner swiftpm`, `swift test` passes its whole environment to the tests as it is, so `CI` reaches them there.

A trial in the faster modes that does not complete does not stop `init`: one process per mutant is written (`sharedProcess: false`), and the message of that run and its logs are shown and kept until the next `init`.

At the end, and when it stops after the discovery, `init` prints the times it measured on this Mac apart from the estimate: finding the project, the discovery build (in the checkout, or in a copy with `--prepare` or without a workspace or project beside the package), and for each trial its whole time with the copy, the builds in the copy, the baseline, the mutants and the final baseline from its report. The estimate for a pull request of 50 mutants is computed from those numbers and is printed as "estimate, not measured".

A faster mode is written only when its trial gave the same verdicts as one process per mutant for every mutant of the sample, was faster per mutant run (the runs without mutants at the start of a shared process left out; `sharedProcess: auto` weighs them against the number of mutants of each run), and no warning said that it could not be used. `init` never writes an option that makes verdicts weaker (`--no-recheck-survivors`, `--trust-shared-survivors`, `--confirm-kills none`) and never a gate; the `pr` profile carries examples as commented-out keys.

The file it writes:

- It starts with comments that link to the description of its keys (for the version that wrote it).
- An existing `xcmutate.yml` keeps its other keys and its comments. When it already has `run` or `profiles`, `init` stops before it builds or tries anything, writes nothing and ends with exit code 1, so a second setup of a project that is set up costs no trials. Its message names what the file holds and how to check the profile `pr` without building (`xcmutate plan --profile pr`). `--force` measures and replaces those two keys; `--dry-run` runs the same trials and only shows what `init` would write, so running it before `--force` measures twice (to compare, copy the file aside before `--force`). (A file in flow style, `{…}`, cannot be edited by lines; it is then written anew from its values, without its comments, and `init` says so.)
- When `xcmutate.config.json` of an earlier version is at the root (alone, or beside the YAML file, or with `--config` naming a YAML file), `init` stops before it builds or tries anything, writes nothing, and ends with exit code 1; `--dry-run` runs the trials and shows the YAML file it would write. That file holds the settings of the JSON file that the YAML file does not have, its `_` explanations as comments, and the run options of `init` in place of the JSON file's `run` and `profiles` (the message names them). With `--force` it writes the YAML file and removes `xcmutate.config.json` (git still has it), so that the root has one config file. `--config xcmutate.config.json` keeps writing JSON instead, with the reasons under `_why`.
- Its last line gives the command for a pull request and the base of the profile `pr`. A pull request whose base is another branch than the default one needs `--since <base>` on the command line, which wins over the profile; without a default branch the profile has no `since`, and a run of it without `--since` mutates every file, not the changes of a pull request. `xcmutate plan --profile pr --since <base>` shows the files and mutants that the run would select, without building.
- Writing again replaces what `init` wrote before: the header, the paragraph with the estimate, `run` and `profiles`.

## merge

```bash
xcmutate merge shard-1.json shard-2.json shard-3.json shard-4.json \
  --report markdown:mutation.md --report json:mutation.json --fail-under 80
```

`merge` reads the JSON reports of the n shards of a run (`run --shard k/n --report json:…`), checks that they are the n shards of one split, and writes one report. The reports and the gates (`--fail-on-survived`, `--fail-under`, `--baseline-report`) are those of `run`, and so are the exit codes. Reports in a format with a default file go under `./report/`. With `--baseline-report`, git is asked in the root that the reports name (or `--root`) whether a file existed at the earlier report's commit.

One file cannot be an input and an output of a merge, or two of its outputs, by the rules of `run` ([Options](#options)): `merge` ends with exit code 64 before it reads a report or writes anything, and names both arguments and the file. The inputs are the shard reports and `--baseline-report`; the outputs are the reports (also at their default paths under `./report/`) and `--history`. So `merge a.json b.json --report json:a.json` is refused, and so are `--report json:out --report markdown:out` and `--history out.json --report json:out.json`. A report at `--baseline-report` is refused too, as by `run`: shards that were interrupted or reached `--time-limit` merge into a report of part of the mutants, and a next merge or run would take the mutants without a result as known gaps. Keep the baseline report at another path (copy the new report over it once the gate has passed). A shard report given twice, also through two paths of one file, is the merge error of a shard given twice (exit code 2). Every shard report is read before anything is merged or written: one whose stable keys follow another scheme than this version's, or name none (`keyVersion` missing or not an integer), is refused with exit code 64 and no report, whatever its place on the command line.

It refuses with exit code 2 a shard that is missing or given twice, a shard whose count, index or number of mutants no run writes, reports of another split, commit, scope or tool version, a mutant in a shard it does not belong to, shards that together do not hold exactly the mutants that were split, shards that ran their mutants against other tests (`--select-tests`, `--only-testing`, `--skip-testing`, `--no-recheck-survivors`; a shard of `--select-tests reach` that could not use its record of reach (the warning `reachSelectionUnavailable`) ran the whole selection and is accepted, its mutants counted as not narrowed. With `--select-tests auto` each shard chooses the tests for the files of its own mutants: when they differ, the merged report marks its test selection `chosenPerShard` and says that each mutant was run against the tests of its shard, and the `--only-testing` values that the shards were started with cannot be compared), and a file skipped for one reason in one shard and for another in a second. The merged report does not depend on the order of the reports on the command line. It numbers its mutants again (the numeric ids repeat across shards); it joins what the shards found (results, warnings, skipped and ignored files, accepted mutants now Killed or stale), adds up the counts of mutants and the times (machine time), and keeps one baseline: the tests of the run without mutants are those of one shard, not their sum. When the shards' baselines did not run the same tests (destinations that run other tests, or `--select-tests auto`, whose baseline in each shard runs the tests chosen for that shard), the merged report has no baseline and a warning `shardBaselinesDiffer` gives each shard's counts. [ci.md](ci.md#splitting-a-run-across-machines) has a workflow.

## Pull requests that change only tests: test-scope and compare (experimental)

A pull request can add a test that detects a defect in production code that the pull request does not touch. `run --since` keeps only the mutants on changed lines, so for such a pull request it selects nothing. Two experimental commands help with this case. Their output and options may change in a later version.

- `test-scope` finds the tests that a change adds or edits and chooses the production files for a run with them.
- `compare` compares two JSON reports of the same production code: one made with the tests before the change, one with the tests after it.

Neither command decides a verdict. Every verdict comes from `run`, with its own baseline.

### A run by hand

This is the [free-shipping example](https://github.com/RyoHirota68/xcmutate-action-test/pull/3): `shipsFree(total:)` returns `total > 50`, and its tests check only 120 and 10, so the mutant `>` → `>=` survives. A second commit adds one test and leaves the implementation as it is:

```swift
@Test func totalAtThresholdPaysShipping() {
    #expect(!shipsFree(total: 50))
}
```

On that commit, `--since` with the first commit finds nothing to mutate, and naming the production file works:

```bash
xcmutate list --since <first commit> --package Shop      # 0 mutants, 0 files
xcmutate run --package Shop --runner swiftpm Shop/Sources/Shop/Shipping.swift --report json:after.json
git switch --detach <first commit>
xcmutate run --package Shop --runner swiftpm Shop/Sources/Shop/Shipping.swift --report json:before.json
```

| Tests | Tests in the baseline | The mutant `>` → `>=` (same stable key in both runs) |
|-------|-----------------------|-------------------------------------------------------|
| Before the change | 2 | Survived |
| After the change | 3 | Killed, by `ShopTests/totalAtThresholdPaysShipping()` |

Both runs mutated the same file at commits whose `Shipping.swift` is the same. Each took 22 to 25 s on an Apple silicon Mac, 13 s of it for the first build, and 6 s with the build already in the work directory. `--only-testing 'ShopTests/totalAtThresholdPaysShipping()'` limits the run after the change to the new test and gives the same Killed.

### test-scope

```bash
xcmutate test-scope --since origin/main --package Shop
xcmutate test-scope --since origin/main --impact-map impact.json
xcmutate test-scope --test AppTests/CartTests --impact-map impact.json
```

1. It lists the test files changed since the merge base with `--since` (committed, uncommitted and untracked) below the root, by the rules with which `run` leaves test files out. It names their tests by the identifiers of `--only-testing`: `Target/Suite` for each type that holds tests (an XCTest class or extension with `test…` methods, a `@Suite` type, a type with `@Test` functions), and `Target/function()` for each `@Test` function outside a type. The target is the directory after `Tests/` (a Swift package) or the nearest directory whose name ends in `Tests`; give `--test-target` when it is neither. A changed file selects all the tests it declares, not only the edited ones. A parameterized test is selected as one function, with all its arguments. With `--since` it also reads each changed file as it was at the merge base and names the suites and `@Test` functions that the file declared there and no longer declares (`removedTests` in the JSON; all of them for a removed file, none for a new one, and no value when that version cannot be read): what they detected is not selected, which the output says. The JSON also lists what each changed file declares for other files besides its tests (`sharedDeclarations`: functions, variables, other types and extensions of them that are not `private`, static members, methods that are not tests, computed properties and nested types of its test types, and extensions of test types declared in other files; those of its version at the merge base that it no longer has are listed with "at the merge base") and its test classes without `final` (`openTestClasses`), whose change can change tests elsewhere.
2. With `--test`, the tests given are used instead, and the output says which tests of changed files were not given and which given tests no changed file declares.
3. It chooses production files. With `--impact-map` (written by a run with `--select-tests reach --write-impact-map`, [above](#choosing-the-tests-from-an-earlier-run---select-tests-impact)), they are the files in which the selected suites evaluated a switch, plus the files that the map cannot attribute (`*`), the files that the map does not know, and the files changed since the map's commit or in the range of `--since`. The output says that the other files are left out, and why each added file was added.
4. Otherwise it uses every file that a run of whole files would mutate (below `--package`), and says why. This fallback is taken when there is no map or the map's commit is not an ancestor of HEAD, when a test is a `@Test` function outside a type (the map records suites), a whole target or a suite that the map does not know (added after the map), when a changed file declares no tests (a helper that any test of its target may use; the whole target is then selected), when a file's target cannot be told, and, with `--root` below the top of the repository, when a file outside the root changed in the range of `--since` or since the map's commit (counted as for `--select-tests impact`, with its `--impact-map` left out, [above](#choosing-the-tests-from-an-earlier-run---select-tests-impact)).
5. It prints a `run` command with the files and `--only-testing`. Add the build options of the project. `--format json` writes the same as JSON.

The `run` with `--only-testing` has its own baseline of the selected tests, which must pass. A selected suite that passes only after another suite has run fails that baseline, and the run stops with exit code 6 (checked with the `DependentSuites` package of `Fixtures/Regression`: `--only-testing DependentSuitesTests/BPriceTests` stops with exit code 6). Add the suite it depends on with `--only-testing`, or run without it.

### compare

```bash
git switch --detach origin/main && xcmutate run Sources/Shop/Price.swift --report json:before.json
git switch my-branch            && xcmutate run Sources/Shop/Price.swift --report json:after.json
xcmutate compare before.json after.json --test ShopTests/PriceTests
```

Make both runs with the same files, options and test selection. A test that exists only after the change cannot be selected in the run before it, so select the whole suite or the target in both, or nothing. Mutants are matched by stable key, and two claims are reported separately:

- **A selected test detects a mutant**: the run after the change detected it and its `killedBy` names one of the tests given with `--test`. `killedBy` names a failing test without its target (`PriceTests/testDiscount()`, or `totalAtThresholdPaysShipping()` for a function outside a type), and two test targets can each hold a suite of that name. The first part of each test given is its target, as in `--only-testing`. When the report gives each failing test with its target (`killedByInTarget`), the tests given are compared with those. Otherwise a name is matched with a test given as `Target/Suite` only when the tests that ran put that suite in that target alone: the mutant's narrowed tests when its verdict rests on them (`narrowedOnly`), or the run's `--only-testing`; when they do not, whether a selected test detected the mutant cannot be told, and the output says so. A crash or a timeout names no test, and the output counts those apart. A Killed whose `killedBy` does not name every failed test (`killedByIncomplete`) and names no selected test is counted with the mutants for which it cannot be told. A selected whole target is matched in the same way.
- **The change adds detection**: the mutant was undetected (Survived or NotReached) before and is detected after. This needs identical production sources: git compares the file at the two reports' commits in the root that the after report names (or `--root`).

A mutant that cannot be compared is counted under one of three outcomes, each with its reason:

| Outcome | When |
|---------|------|
| unavailable | The production source of the file differs between the commits, or it cannot be compared (a report of a working tree with uncommitted changes, a commit that the clone does not have), or the runs selected tests differently |
| skipped | One run has no verdict for the mutant: CompileError, NotActivated, RunnerError, Accepted, or not run (left for `--resume`, left out by a sample) |
| unmatched | The stable key is in one report only: the code of the mutant changed, or one run did not mutate the file |

The other outcomes are added, kept (detected in both), lost (detected before, undetected after) and undetected (in both). Reports with stable keys of another scheme, or that name none (`keyVersion` missing or not an integer), are refused (exit code 64). `--format json` writes every mutant with its outcome.

For a lost detection, the text names the tests that failed on the mutant in the run before (`before: failed in …`), and for an added one, those that fail on it now (`by …`), at most five of each. For a Crash, the name is the test during which the test process crashed, and the text says so. A Timeout names no test, and the text then says that the run named none. These names come from the `killedBy` of each report. A result that `--reuse` took over from an earlier run was not run, and the text says that its names come from that earlier run. Otherwise the names show which tests failed in that run. They do not show which edit of the tests made the difference, or that no other test could detect the mutant. For a `boundary` mutant of a comparison of a name with an integer literal, a lost detection also gets the input at which the two operators differ (`hint: …`), as in the hints of `run`.

Each entry of `--format json` has these fields. The last seven are optional, and results written by earlier versions do not have them:

| Field | Value |
|-------|-------|
| `key`, `file`, `line` | The stable key, the file and the line of the mutant |
| `before`, `after` | The status in each report, absent when the report has no result for the key |
| `outcome`, `reason` | The outcome above, and why for an outcome that is not compared |
| `killedBy` | The tests that failed on the mutant in the run after the change (empty when it was not detected then, or when no test was named) |
| `bySelectedTest` | With `--test`: whether one of `killedBy` is a selected test, absent when it cannot be told (a suite of that name may be in another test target, or `killedBy` does not name every failed test and names no selected test, [above](#compare)) |
| `beforeKilledBy` | The tests that failed on the mutant in the run before the change, present only when that run detected it; empty when that run named no test |
| `killedByIncomplete`, `beforeKilledByIncomplete` | `true` when the run after, or the run before, detected the mutant and did not name every failed test ([above](#running-the-tests-with-swift-test)): `killedBy` or `beforeKilledBy` is part of them, and the text says `and failed tests that are not named`; absent otherwise |
| `beforeReused`, `reused` | `true` when the result of the run before, or of the run after, was taken over from an earlier run by `--reuse`; absent otherwise |
| `operator`, `original`, `replacement` | The mutation: its operator, the text it replaces and the text it puts in its place (empty for a removal) |
| `hint` | Lost detections of a `boundary` mutant only: the input at which the two comparisons differ |

### What was measured

`scripts/verify-test-scope.sh` runs both commands on a copy of `Fixtures/Impact` (a package with three XCTest suites, on macOS with `xcodebuild`): a map of whole files, a change that adds one assertion to `PriceTests`, the runs before and after it, a change of production code between the runs, a changed helper and a new suite.

| Case | Result | Time |
|------|--------|------|
| Run of whole files with `--select-tests reach --write-impact-map` | The map: `Price.swift` by `PriceTests` and `ReceiptTests`, `Cart.swift` by `CartTests` | 21 to 25 s |
| `test-scope` with the map, for the change to `PriceTests` | `ShopTests/PriceTests`, and `Price.swift` only (1 of 2 files) | under 1 s |
| Runs of `Price.swift` before and after the change | 3 mutants; the boundary mutant of `discounted(_:)` Survived, then Killed | 27 to 28 s for both |
| `compare` | added 1, kept 2, nothing unavailable; the added detection by a selected test | under 1 s |
| `compare` after `Price.swift` changed between the runs | added 0; the mutants of `Price.swift` unavailable or unmatched | under 1 s |
| `test-scope` with a changed helper and a new suite | fallback to both files, with both reasons | under 1 s |

`scripts/verify-ios-test-scope.sh` runs both commands and the action's comparison on a small iOS app with an XCTest target and a Swift Testing target on a simulator; [verification.md](verification.md#pull-requests-that-change-only-tests-on-an-ios-app) has its results.

On the free-shipping example, whose tests are `@Test` functions outside a type, the map does not help: its run of whole files records both files as `*`, because the tests that reach them cannot be named as suites. `test-scope` then falls back to both production files, and the run with the two changed tests gives 3 mutants: the boundary mutant Killed and the 2 mutants of `Price.swift` NotReached among the selected tests (5 s with `--runner swiftpm`, 12 s with `xcodebuild`, the build already in the work directory).

## accept

Some mutants cannot be detected by any test, because no input tells them apart from the original (equivalent mutants). Record them with a reason instead of writing a test that pins implementation details:

```bash
xcmutate accept '<stable key>' --reason "equivalent: when a and b are equal, either branch returns the same value" \
  --report <JSON report of the run>
```

Every report gives the key; in the HTML report, select the mutant and use **Copy key** ([reports.md](reports.md#finding-the-stable-key-of-a-mutant)). This writes the key, the reason, the location (with `--report`) and the date into `<root>/xcmutate.accepted.json`. Commit the file and review it like code.

- In later runs such a mutant is Accepted when it is not detected. It counts neither in the score nor as a gap.
- An accepted mutant that is detected again raises `acceptedButKilled`, and an entry whose mutant no longer exists raises `staleAccepted`. Remove those entries.
- `accept` does not check that the mutant really is undetectable. With `--report` it warns about a key that the report does not hold, or holds as detected. A `--report` whose stable keys follow another scheme than this version's, or name none (`keyVersion` missing or not an integer), is refused with exit code 64 and the accepted file is left as it was; `accept` without `--report` reads no report.

A key has the form `file::declaration::operator::hash`. The hash covers the parameter types and `where` clauses of the enclosing declarations, the position of the mutated node inside its declaration, the original text of what is rewritten, and the mutated text. A key stays the same through edits elsewhere in the file, added or reordered declarations, blank lines, comments and indentation. It changes when the expression itself changes, when a statement is added before it in the same function, or when the file is renamed or moved. The acceptance then lapses (`staleAccepted`); judge the mutant again.

## clean

There is one default work directory per repository and root, shared by the worktrees of the repository, and with DerivedData inside it can take gigabytes. `run` prints its path and size at the end, and removes default directories that no run has used for 14 days at its start (`--clean-unused-after`, [configuration.md](configuration.md#the-work-directory)). `clean` removes them when you ask.

```bash
xcmutate clean                    # the work directories of the current repository (all its worktrees use them)
xcmutate clean --root <dir>       # those for run --root <dir>
xcmutate clean --work-dir <dir>   # a directory given to run --work-dir
xcmutate clean --orphans          # those whose repository no longer exists
xcmutate clean --all              # everything under ~/Library/Caches/xcmutate
xcmutate clean --all --dry-run    # only show what would be removed, with sizes
```

Without options and with `--root`, `clean` removes every directory of that repository and root: the first one, those that runs side by side took (`<hash>-2.noindex` and so on), and the one that versions up to 0.15 made for the path of the root. `--orphans` removes a directory when the git directory of its repository no longer exists, that is when the repository and all its worktrees were deleted; removing one worktree does not make the directory an orphan, since the other worktrees use it. For a directory of a root outside git, and a directory without a repository in its marker file, it is the root that must no longer exist.

`clean` says when a directory holds an unfinished run that `--resume` could continue (`it holds an unfinished run of --root … (started at …, N results), which --resume could continue`), also with `--dry-run`. It removes a directory under its lock, after renaming it aside (`.xcmutate-trash-<UUID>` next to it); `clean --work-dir` also deletes such leftovers of an earlier `clean` that was stopped, next to the directory given. Every form of `clean` also deletes worker simulators whose run no longer exists. A work directory that a run is using is skipped. `--all` removes the work directories of every checkout on the machine, so on a shared machine look at `--all --dry-run` first. A directory given with `--work-dir` is removed only if it contains the marker file that `run` writes (`xcmutate-workdir.json`).

## plan

```bash
xcmutate plan --since origin/main                      # the plan as text
xcmutate plan --profile pr --format json               # versioned JSON, for a program or a coding agent
xcmutate plan --since origin/main --package Shop --runner swiftpm
xcmutate plan --profile pr --time-limit 10m --timing-report last-run.json   # with an estimate from an earlier run
```

`plan` takes the options of `run`, reads the config file as `run` does (its `run` options, then the profile of `--profile`, then the command line, which wins), and says what that run would do before anything is paid for: the project and its runner, where each setting comes from, the base of the diff and its merge base, the production files that would be mutated and those left out with the reason, and the number of mutants. It goes through the same code as `run` for the files and the mutants, so the counts and the stable keys are those of the run (and of `list` with the same options).

Nothing is built, tested or written: no `xcodebuild`, no `swift build`, no dependency resolution, no `--prepare`, no work directory, no simulator, no change to the config file, and it does not run `init`. Git is asked only to read. What only a build or the run without mutants can tell stays open and is listed as such: mutants that do not compile, the tests' reach of `--select-tests reach`, whether `--shared-process auto` uses shared processes, and the results that `--reuse` or `--resume` would keep.

What `plan` finds by itself, and says so (`discovered`): the workspace, project or `Package.swift` when the top of the current directory holds exactly one candidate (as `init` decides), the scheme of a workspace or project when its files hold exactly one shared scheme (`xcshareddata/xcschemes`), and the runner `swiftpm` on Linux. `xcodebuild -list`, which resolves the packages, is not run, so where the files do not tell every scheme that `xcodebuild` would list, the scheme is asked for: a project without a shared scheme (a user's scheme is not in the run's copy of the repository when git ignores `xcuserdata`), a project that refers to a local Swift package or to a folder (which may be one), and a workspace whose members are not all projects listed directly in it. Everything else that is missing becomes a question, never a guess: several containers or schemes (with the choices), the scheme of a package under `xcodebuild`, the destination, a base that is not given or that git does not know, an option that `run` refuses (with its message), a workspace or project that does not exist or that git ignores, or a member of the workspace that git ignores (CocoaPods' `Pods/Pods.xcodeproj`), when no `--prepare` is given (the run's copy holds only the files that git knows), a changed file that cannot be mutated, and `--only`, `--retry-unresolved` and `--resume`, which `plan` does not cover yet. Without `--since` and without file arguments, `plan` asks for the base: it never proposes a run of the whole repository in place of a missing base, and an empty diff, or one that changes only tests, is `noCandidates`.

The status of the plan:

| Status | Exit code | Meaning |
|---|---|---|
| `ready` | 0 | The run can start; the plan ends with its command |
| `needsInput` | 3 | Something has to be answered or fixed first (`questions`) |
| `noCandidates` | 4 | The selection is known and has no mutant to examine: nothing to run. A share of `--shard` that gets no mutant is still `ready`: `merge` needs the report of every share |

A mistake in the options themselves (an unknown option, a profile that the config file does not have) is a usage error, exit code 64, as for `run`.

Only a ready plan offers the command of the run. It is the command line that was typed, without the options of `plan` (`--format`, `--json`, `--timing-report`), with what `plan` found put after `run`, and it is checked by the parser of `run` (with the config file's options) before it is offered. It keeps `--profile`, so that `run` reads the config file as `plan` did; run it from the same directory. In the JSON, `run.arguments` is a list of arguments, the executable's name first: pass it as it is, without a shell, so that a path with a space stays one argument. `run.commandLine` is the same for a POSIX shell, each argument quoted where it has to be.

### The JSON of `plan`

`--format json` (or `--json`) writes one JSON object to standard output and nothing else; warnings go to standard error. `planVersion` is 1. It changes when a field changes its meaning or is removed; fields may be added without a new version.

```json
{
  "planVersion" : 1,
  "tool" : { "name" : "xcmutate", "version" : "…" },
  "status" : "ready",
  "summary" : "1 mutant in 1 file",
  "workingDirectory" : "/path/to/Shop",
  "root" : "/path/to/Shop",
  "project" : { "kind" : "package", "path" : ".", "runner" : "swiftpm", "runnerSource" : "command line" },
  "base" : { "ref" : "origin/main", "source" : "command line", "mergeBase" : "f5d0e030…" },
  "files" : { "mutated" : [ "Sources/Shop/Cart.swift" ], "excluded" : [ ], "excludedCounts" : { }, "skipped" : { } },
  "mutants" : {
    "candidates" : 1, "selected" : 1, "ignored" : 0, "accepted" : 0,
    "selectedKeys" : [ "Sources/Shop/Cart.swift::isFree(_:)::boundary::2985b4a047494518" ],
    "countedBefore" : [ "mutants that do not compile", "the tests' reach (--select-tests reach)", "results kept by --reuse or --resume" ]
  },
  "settings" : [
    { "option" : "--since", "value" : "origin/main", "source" : "command line" },
    { "option" : "--runner", "value" : "swiftpm", "source" : "command line" },
    { "option" : "--package", "value" : ".", "source" : "discovered: Package.swift is the only candidate at the top of the current directory" },
    { "option" : "--destination", "value" : "platform=macOS", "source" : "default: swiftpm runs the tests on this machine" }
  ],
  "recommendations" : [ { "option" : "xcmutate init", "reason" : "…" } ],
  "deferred" : [ { "setting" : "--shared-process auto", "reason" : "…" } ],
  "questions" : [ ],
  "warnings" : [ ],
  "run" : {
    "arguments" : [ "xcmutate", "run", "--package", ".", "--since", "origin/main", "--runner", "swiftpm" ],
    "commandLine" : "xcmutate run --package . --since origin/main --runner swiftpm"
  }
}
```

| Field | Meaning |
|---|---|
| `status`, `summary` | `ready`, `needsInput` or `noCandidates`, and one sentence that says why |
| `workingDirectory` | The directory `plan` ran in: the paths of the command are relative to it |
| `project` | `kind` (`package`, `project`, `workspace`, or absent when it is not known), its `path`, the `runner` and where the runner comes from |
| `base` | `--since`: the ref, where it comes from, and the merge base with HEAD that the changes are compared with. Absent without `--since` |
| `files` | `mutated`: the production files the run would mutate (with `--since`, those that changed). `excluded` and `excludedCounts`: those left out with the reason (`test-code`, `generated`, `config-exclude`, …; test files by count only). `skipped`: files that cannot be mutated (a syntax error). `packageDirectory`: the subdirectory of `--package` that limits the files. Absent until the base is known |
| `mutants` | `candidates`: the mutants of those files (on the changed lines). `selected`: those the run would examine, after `--max-mutants` and `--shard`, with their `selectedKeys`. `ignored`: places deliberately not mutated. `accepted`: selected mutants in the accepted file (they run, and an undetected one is reported as accepted). `countedBefore`: what the counts do not take into account yet |
| `settings` | Each run option that is set, with its value and its source: `command line`, `config`, `profile <name>`, `discovered: …`, `default: …` or the default of the GitHub Action |
| `recommendations` | Options worth considering, with the reason. They are not put into the command |
| `deferred` | What the build or the run without mutants decides |
| `questions` | What has to be answered before the run: `kind` (`container`, `scheme`, `destination`, `base`, `files`, `options`, `unsupported`), the question, and `choices` when they are known. `files`: a changed file that cannot be mutated (a syntax error that the tool's parser reports), or a path of the diff that does not exist |
| `estimate` | The estimated time of the run ([below](#the-estimate-of-plan)). Absent until the mutants are known, and with `noCandidates` |
| `run` | Only when `ready`: `arguments` and `commandLine` |

### The estimate of `plan`

Once the mutants are known, `plan` estimates how long the run takes. It reads only files: it never starts a trial, a build or the tests, and the estimate never changes the command of the run.

- **From an earlier run** (`source: report`): `--timing-report <file>` names the JSON report (`--report json:<file>`) of an earlier run of the same project. `plan` reads no other file for this, and not the estimate that `init` writes as a comment. The report is used only when what it records matches the planned run: the workspace, project or package, the runner, `--scheme`, `--test-plan`, `--only-test-configuration`, `--build-arg` and `--test-arg`, the platform of the destination, how the tests are chosen (`--select-tests`, `--only-testing`, `--skip-testing`), shared processes (`--shared-process off` or on against what the report's run did; with `auto` the report's choice is assumed; since `auto` chooses from the number of mutants, a planned run whose mutants, in the share that the report's run executed, are less than half or more than twice those the report's choice was made for, or a report that did not choose, is said to be unknown in that respect and is not compared with a time limit), the number of workers (`--workers`, and at least one per `--destination`) and `--launch-directly`. A run that could not do what it was asked (no shared processes, with the warning `sharedProcessUnavailable`; no narrowing by reach, with `reachSelectionUnavailable`; no processes started by the tool; a worker dropped, with `workerDropped`), and one that found the scheme by itself as `plan` does, still counts as a run of the same command, with an assumption that says so. A report of another checkout of the same repository (a worktree, a CI runner) is accepted when its commit is in this repository and it records the same container. What the report does not record (a value of the config file's `run` object, which `reproduction` leaves out) is listed as not compared. A report of `merge`, one without a baseline or whose baseline ran no tests, one that ran mutants but has no `durations.mutantPhaseSeconds`, one with a negative time or one longer than a week, and one whose numbers contradict each other are refused; `rejected` says why, and the estimate then comes from the guide, as without a report. The plan's status does not change.
- **From the agent guide** (`source: guide`): without a usable report, on macOS, the rough range per mutant of the [agent guide](agent-guide.md#2-estimate-before-you-run) (2 to 4 s for a package on macOS, 5 to 11 s for unit tests hosted by an app on a simulator, for a project or workspace, both with one process per mutant and tests under a second), times the selected mutants. It is an upper bound for a run with shared processes, and it is after the build, without the baselines.
- **None** (`source: none`): where the guide has no range (the destination is not known yet, a macOS app, a package tested on a simulator, Linux), the estimate says so, and `howToMeasure` says how to measure: one run with `--report json:<file>` (with `--max-mutants` for a short sample, and with `--shared-process` or `--shared-process off` given explicitly, since `auto` chooses from the number of mutants), then `plan --timing-report <file>` with the same mode.

From a report, the estimate keeps apart what is paid once and what grows with the mutants. `setup` is the copy and the builds (with rebuilds after mutants that did not compile; only one build, at their average time, counts as coming before the first mutant); `baseline` and `finalBaseline` are the runs of all tests without mutants (a final baseline that the report's run did not get to, because it was cut short, or that the report does not record, is assumed as long as the baseline, and said; a complete run whose last run without mutants served as its final baseline took 0 s for it); `startupRuns` are the runs without mutants at the start of the shared processes that every run starts (one per unit and worker; those of processes started again after a crash or a hang grow with the mutants and stay in the time per mutant); `other` is what the report's run spent inside its time limit outside these and the mutant phase (creating the simulators of `--workers`, the driver of `--launch-directly`, the record of infection, writing the reports); `mutants` is the time per executed mutant: the wall-clock time of the report's mutant phase without those runs, divided by the mutants it executed, so mutants that ran side by side count once. Results taken over with `--reuse` or `--resume`, NotReached mutants and mutants that did not compile are not executions. `lowSeconds` executes the selected mutants in the share that the report's run executed of its fresh mutants; `highSeconds` executes all of them. A report without a build (a resumed run) gives `afterBuild: true` and no setup, never a setup of 0 s; a report that executed no mutant gives a floor (`lowSeconds`, the fixed costs) and no `highSeconds`. The planned run's mutants that do not compile, its reach and what `--reuse` or `--resume` would keep are still unknown before the build.

`dominant` is the largest part of the estimated run, with the report's breakdown of its mutant phase ([Where the time of your run went](speed.md#where-the-time-of-your-run-went)) projected onto the selected mutants, and `suggestions` are options that shorten that part and that the planned runner supports (no `--package-cache` or `--select-tests impact` with SwiftPM, no shared processes on Linux). They are not put into the command.

With `--time-limit`, `budget` compares the limit with the estimate. The limit counts from before the build, and it stops the run when the time is up: the report covers the mutants that have a verdict, lists the others as not run, and `--resume` continues it. Without `--max-mutants` the mutants run in the order of the files, so a run cut short has examined the first files only. `verdict` is `fits` (the whole range, the build included, is below the limit), `over` (from the guide's range only for a run with one process per mutant that `xcodebuild` starts, on one destination, against all tests, since shared processes, `--launch-directly`, several workers and narrowed tests usually take a fraction of it), `fixedCostsExceed` (what comes before the first mutant, the setup, the baseline and the runs at the start of shared processes, reaches the limit, so no mutant would get a verdict before it, the runs at the start of shared processes counted only when the planned run is known to use them; also a warning of the plan) or `unknown`. With `over`, a measured setup and a measured time per mutant, and without `--max-mutants` or `--shard` (which takes its share after the sample), `bounded` offers a separate command: the run's arguments with `--max-mutants <n>` right after `run`, checked by the parser of `run`, where n mutants, each taken to be executed, fit in the time that the fixed costs leave (not offered under `auto` when n is far from the number the report's choice was made for). Its `explanation` says what is left out: the other selected mutants, which the report lists as omitted (`sampling.omittedKeys`) and whose gaps are not found, while the gates, `--confirm-kills` and the test filters stay those of the full command and the time limit stays in force. An estimate is never a promise that a run ends in time.

| Field of `estimate` | Meaning |
|---|---|
| `source`, `report`, `rejected` | `report`, `guide` or `none`; the file of `--timing-report`; why it was not used |
| `lowSeconds`, `highSeconds`, `afterBuild` | The range of the whole run, in seconds, and whether the build is left out of it (not known) |
| `components` | `name` (`setup`, `baseline`, `finalBaseline`, `startupRuns`, `other`, `mutants`), `seconds`, `perMutantSeconds` (for `mutants`) and `basis`: `measured`, `assumed`, `guide` or `unknown` |
| `mutants` | `selected`, and from the report `executedShare`, `reportExecuted`, `reportFresh` (its results without those taken over) and `expectedExecuted` |
| `assumptions`, `unknowns`, `howToMeasure` | What the estimate takes as given (also what could not be compared with the report), what it does not know, and how to measure |
| `dominant`, `suggestions` | The largest part of the estimated run (`part`, `seconds`, `share`), and options for it with the reason |
| `budget` | With `--time-limit`: `limit`, `limitSeconds`, `fixedSeconds` (the fixed costs that are known), `beforeMutantsSeconds` (those before the first mutant), `verdict`, `fullRun` (what the limit does to the run) and `bounded` (`maxMutants`, `leftOut`, `explanation`, and `arguments` and `commandLine` when the plan is ready) |

For a coding agent: run `xcmutate plan --since <base> --format json` (with `--profile pr` when the repository has one), answer each question with the user, run `plan` again with the answers, and start the run with `run.arguments` once the status is `ready`. With `noCandidates`, tell the user that the change has no code the tool mutates.

## list and instrument

```bash
xcmutate list --show-ignored Sources/Foo.swift Sources/Bar.swift   # mutants and ignored candidates
xcmutate list --keys Sources/Foo.swift                             # with the stable key of each mutant
xcmutate list --format json Sources/*.swift
xcmutate list --since origin/main                                  # the files that changed since the ref
xcmutate list --since origin/main --package Shop                   # only those below the package directory, as run --package Shop
xcmutate list --since origin/main --destination 'platform=iOS Simulator'   # without the branches of #if that it does not compile
xcmutate instrument --output-dir <dir> --manifest <dir>/mutants.json Sources/*.swift
xcmutate instrument --in-place --manifest mutants.json Sources/*.swift   # use on a copy
```

- `instrument` needs file arguments. `list` needs file arguments or `--since <ref>`; with `--since` alone it looks at the files that `run --since` would mutate. Give `list` the same `--package` as `run`: a subdirectory limits those files to the ones below it, as for `run`. It cannot list a whole project.
- Paths and stable keys are relative to `--root`, and the config file is looked up there. The default root is the same as for `run`.
- Without a destination, both also make the mutants of every branch of `#if os(…)`. `run` leaves out the branches that its destination does not compile, and so does `list --destination <destination>`, which takes the forms of `run` (`platform=macOS`, `platform=iOS Simulator`, a simulator's `id=`, `macOS` or a UDID) and `platform=Linux`. Its platform must be known, or `list` stops with exit code 64.
- `instrument` verifies before writing: exactly one switch per mutant id, no syntax error, the same number of lines as before. A file that fails is not written, and the exit code is 2.
- `instrument --in-place` overwrites the files you name.
- Both accept `--arid`, `--disable-operator`, `--enable-operator`, `--max-switches-per-expression` and `--config`.

## show and apply

```bash
xcmutate show '<stable key>'    # the mutant as a diff of its file
xcmutate apply '<stable key>'   # the mutant written into the file; undo with git restore
```

`apply` is for writing a test against a survivor in Xcode: apply the mutant, run the new test and see it fail, `git restore -- <file>`, run it again and see it pass. `xcmutate run --only '<key>'` checks the same in the work copy, but takes a build and a run.

- The key is looked up in the current source of its file. The file is the part of the key before the first `::`, relative to the root (`--root`, the same default as for `run`). The mutants are made with the config file and with `--arid`, `--disable-operator`, `--enable-operator` and `--max-switches-per-expression`: give the same as the run that reported the key, or a mutant of an operator that is off by default is not found.
- The file of the key is checked as those of `run --only` are: a file that is not a path inside the root (absolute, or with a `..` component), one whose path holds a line break, another control character or an invisible format character (a joiner, a non-joiner and a soft hyphen are taken), one whose path goes through a symbolic link to a directory, one that is a symbolic link to a file outside the root that git does not list, and one that is not a regular file are refused (exit code 64), and nothing is read or written.
- A key that names no mutant of the current source is an error (exit code 64). A key changes when the code it names changes ([accept](#accept) describes what changes a key); run again, or look the key up with `list --keys <file>`.
- The mutant is written as plain code, as the switch of a run would execute it: the mutated expression in parentheses, nothing for a removed statement (its line stays, empty; a `;` after it goes with it), `break` for a removed statement that was the only one of a `case` or `default` (a `case` must keep a statement, and the switch of a run does nothing there, as `break` does), `where false` after each pattern for `switch-case-removal`. The mutated code is on one line, as in the switch, so a mutant whose code spans several lines makes the file shorter.
- `apply` writes only a file that git tracks and that has no uncommitted changes, staged or not, so that `git restore -- <file>` undoes exactly the mutant. It reads the file again just before writing and writes nothing when it changed in between. It prints the diff and the command to undo it.

## agent-guide

```bash
xcmutate agent-guide
```

Prints the procedure that a coding agent follows to find and close gaps: how to work out the scheme and the destination, how to estimate and bound the first run, how to read the report for agents, and what to ask the user before doing. Without options it reads nothing from the project. The text is the one in [agent-guide.md](agent-guide.md), for the installed version. [agent-integration.md](agent-integration.md) says how to hand it to an agent.

```bash
xcmutate agent-guide --task review
```

Prints the procedure of one task instead of the whole guide. Each is made from the rules that every task shares and the sections of the guide that the task needs ([agent-tasks.md](agent-tasks.md) is the original):

| Task | For a request to |
|------|------------------|
| `review` | Say whether the tests of a change or a pull request are sufficient. It looks for a result of CI for the same commit first, counts and runs the change bounded otherwise, and ends with a report; it edits no file |
| `repair` | Close the gaps by writing tests and check each gap again: the procedure of the whole guide |
| `explain` | Explain an existing report, a gap, a warning or a score, without running tests |
| `resume` | Continue a run that a time limit or an interruption cut short, with `--resume` |
| `setup` | Set up the runs (`init`) or make them faster, with advice before any change of the config file |
| `ci` | Propose a CI configuration that runs the tool |

An unknown task is refused (exit code 64), with the list. `--task` does not go with `--install` or `--install-for`.

```bash
xcmutate agent-guide --install
```

Writes the file through which an agent finds the guide by itself, at the root of the git repository (the current directory outside a repository): the Claude Code skill if there is a `.claude/` folder, the Codex skill if there is an `.agents/` folder, a section in `AGENTS.md` if there is that file, each of them when there are several, and a new `AGENTS.md` when there is none. It prints one line per file.

| Option | Meaning |
|--------|---------|
| `--install` | Write the files that the project calls for, as above |
| `--install-for <target>` | Write one target instead: `claude` (`.claude/skills/mutation-test-loop/SKILL.md`), `codex` (`.agents/skills/mutation-test-loop/SKILL.md`) or `agents-md` (the section in `AGENTS.md`) |
| `--user` | With `--install-for claude` or `codex`: write the skill below the home directory (`~/.claude/skills/…`, `~/.agents/skills/…`) instead of the repository |
| `--force` | Replace a skill file that differs from what the tool writes. Without it such a file is left alone and the exit code is 2 |

In `AGENTS.md` only the part between the tool's two marker comments is written; the rest of the file is not touched. A file that is up to date is not written.

## Known pitfall: macOS app-hosted tests and `~/Desktop`

For tests hosted by a macOS app, a `--work-dir` under `~/Desktop`, `~/Documents` or `~/Downloads` can make the freshly built app wait for the system's folder-access consent when a test fails. The mutant is then reported as Timeout instead of Killed, after the full timeout. The default work directory under `~/Library/Caches` is not affected.
