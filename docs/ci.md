# Continuous integration

Three parts: how to run xcmutate in the CI of your project, what to choose for a large app, and the CI of this repository.

## What has been verified

**The action has run on GitHub-hosted macOS runners with a Swift package on macOS and with an iOS app on a simulator, from the sources and from the release binary, on `workflow_dispatch` and on a pull request.** What has not been tried on GitHub is listed at the end of this section.

Both runs used `macos-latest` (image `macos-26-arm64`, Xcode 26.6, Swift 6.3.3) and the workflow `.github/workflows/smoke.yml`. The first, on 2026-11-23:

- The action built the tool from the checked-out source. The step took 4 min 52 s, about 4 min 15 s of it for the build.
- The tool ran on `Fixtures/LogicKit` (macOS, `--shared-process`, 23 mutants) and gave the same verdicts as with Xcode 27.2 on a Mac: Killed 18, Survived 5, no warning, exit code 0. The baseline took 4.3 s and the mutants about 11 s.
- The inputs, the outputs (`exit-code`, `score`, `undetected`, `report`), the warning annotations for the five survivors and the upload of the artifact worked. The whole job took about 5 minutes.

The second, on 2026-11-24, in this repository: the same verdicts (Killed 18, Survived 5, Ignored 1, no warning). The build from source took 9 min 21 s this time, and the whole job 10 min 45 s.

So expect 4 to 10 minutes for a build from source, and about 30 seconds for the run on a small package (build of the package and baseline included).

On 2026-11-24 the action was also run with `uses: RyoHirota68/xcmutate@v0.13.0` in a separate public repository, [xcmutate-action-test](https://github.com/RyoHirota68/xcmutate-action-test) (`macos-latest`, the same image, Xcode 26.6). It holds a Swift package and an iOS app with app-hosted unit tests:

- **The release binary.** The first run of each workflow downloaded the release archive (`Cache not found` → `downloading …/v0.13.0/xcmutate-0.13.0-macos-universal.tar.gz`); the next run restored it from the cache (`Cache hit for: xcmutate-tool-macOS-ARM64-release-0.13.0`). Nothing was built.
- **A Swift package on macOS** (`package`, `scheme`, `destination: platform=macOS`): the whole job took 1 min 35 s.
- **An iOS simulator.** `destination: platform=iOS Simulator,name=iPhone 17 Pro`: the action found the device by name, booted it, granted `photos` to the app (`simulator-permissions`) and passed `id=<UDID>` to the tool. Booting took about 2 min 45 s; the whole job 10 min 18 s (5 mutants, 35 s each, the build 69 s, the baseline 135 s).
- **A pull request.** `since` defaulted to the base branch (`--since origin/main`, scope `diff`). The warnings were placed on the changed line of the pull request (the check runs carry them as annotations on `Shop/Sources/Shop/Price.swift` line 11). The reports were uploaded as the artifact (`mutation.json`, `mutation.md`, `mutation.html`), and the job summary was written from `mutation.md`.
- **A gate.** With `fail-on-survived: true` the step failed with exit code 3 and the output `exit-code` was `3`; the message points to the job summary.

With `package:` in a subdirectory, only the Swift files below that directory are mutated. Paths and keys stay relative to the top of the repository. `project:` and `workspace:` do not narrow the files, because a project can use files from anywhere in the repository: in the pull request above, the run on the app reported the changed lines of the package as NotReached. When a repository holds more than one project, name the files of each with `files`.

On 2026-12-02 the input `profile` was run with `uses: RyoHirota68/xcmutate@v0.16.0` in the same repository (`macos-latest`, image `macos-26-arm64`). Its `xcmutate.yml` had a profile `pr` as `init` writes it on a Mac (`destination: platform=iOS Simulator,name=iPhone 17 Pro,OS=27.2`, an OS version that the runner did not have, `selectTests: reach`, `sharedProcess: auto`) and a profile `package` (`destination: platform=macOS`, `selectTests: reach`):

- **A profile with a simulator, no `destination`** (the app, with `simulator-permissions`). The step "Check the inputs" gave the warning about the destination of the config file, and the second warning about `simulator-permissions`. Nothing was booted. The build stopped after about a minute with exit code 2, and the message named the destination, said that it came from `--profile pr in xcmutate.yml`, and said to write the simulator of the runner in the input `destination`. The job took 1 min 47 s, and 1 min 23 s when it was run again.
- **The same profile with `destination`** (`platform=iOS Simulator,name=iPhone 17 Pro`, the runner's simulator of that name at its own OS version, and `simulator-permissions`). The action booted the simulator, granted the permission and passed `id=<UDID>`. The settings line read `selectTests=reach (profile pr), sharedProcess=auto (profile pr); the command line replaced destination`, and the report's `settings` recorded the same (`overriddenByCommandLine: ["destination"]`). The same job then ran the action again with the options typed (`select-tests: reach`, `shared-process: auto`, the same `destination`): the same verdict for each of the 7 mutants (Killed 3, Survived 2, NotReached 2, score 42.9 %), exit code 0 in both. Booting took 2 min 12 s, the run with the profile 6 min 21 s (the build 67 s, the baseline 67 s), the run with the options typed 2 min 6 s; the whole job 11 min 10 s.
- **The Swift package with the profile `package`, no `destination`.** The warning, then a normal run on macOS: `destination=platform=macOS (profile package), selectTests=reach (profile package)`, Killed 1, Survived 1, exit code 0. The job took 1 min 27 s.

Two things seen on the simulator do not come from the profile:

- Both runs on the simulator gave the warning `directLaunchUnavailable`. The `.xctestrun` file that Xcode wrote on the runner has `__SIMRUNTIMEROOT__` in `DYLD_INSERT_LIBRARIES` (for the Main Thread Checker), a placeholder that 0.16.0 does not expand, so `xcodebuild` started every test host. The verdicts are not affected; the runs are slower than they could be. 0.17.0 expands it (below).
- In the first attempt of that job, the baseline of the run with the profile stopped after about a minute with `xcodebuild` status 70, before any test had ended, and the step failed with exit code 6. Its log was not kept. The job passed when it was run again.

On 2026-12-11 the input `pull-request-comment` was run from the branch of its pull request in the same repository (`macos-latest`), on a pull request that added a function to the package: the first run posted the comment (7 mutants, all not reached, three lines listed with "+4 on this line" on the first, "Every requested gate passed" and a link to the run). A second push added a test, and the second run edited the same comment (2 detected, 4 survived, 1 not reached); the pull request still had one comment.

Later on 2026-12-02 the app got a second file whose tests check little (17 mutants with `Cart.swift`, 13 of them survive), and the same job ran with `shared-process: true` twice, on two runners of the same image (Xcode 26.6, an iPhone 17 Pro simulator): with `v0.16.0`, and with the commit that expands `__SIMRUNTIMEROOT__` (the action built the tool from that commit's sources, 7 min 38 s):

| | 0.16.0 | Expanding `__SIMRUNTIMEROOT__` |
|---|---|---|
| Warnings | `directLaunchUnavailable` (the placeholder) | none |
| Shared process | started by `xcodebuild`; 15 runs under `xcodebuild` | started by the tool; 11 survivors confirmed in a new process started by the tool, 4 runs under `xcodebuild` |
| Verdicts | Killed 4, Survived 13 | the same, mutant by mutant |
| Mutant phase and final baseline | 6 min 29 s | 1 min 56 s |
| Confirming a survivor | 8 to 16 s each (a launch by `xcodebuild`) | 2 to 10 s each |
| Whole run (build 88 s / 106 s, baseline 185 s / 89 s) | 11 min 43 s | 6 min 2 s |

The baselines differ because the runners differ; the mutant phase is the part that the change affects.

On 2026-12-15 the action ran on Linux from the branch of its pull request, in the same repository, in a job with `container: swift:6.3` on `ubuntu-latest`: it built the tool from the sources (no release had a Linux archive yet) and ran the package Shop with `swift test`, Killed 1, Survived 1, outputs `score=0.5000` and `undetected=1`. The same commit on `macos-latest` gave the same verdicts. A first attempt in the container failed in the first step (`check-inputs.sh: No such file or directory`): in a job with a container, the expressions `github.action_path` and `runner.temp` give paths outside the container, and the action now takes them from the environment. Without a container, on `ubuntu-latest` with its own Swift 6.4.3, the tool was built but `--runner swiftpm` stopped after the build (`no .xctestrun was found`); Swift 6.4 writes its test products in another form, which the tool did not find then and finds now. Downloading the Linux archive was checked in Docker only, with a stand-in for `curl`.

On 2026-12-20 the release workflow ran without a tag (`dry_run`) from the branch that added an archive for each toolchain: in the `swift:6.3` and in the `swift:6.4` container, the action's install step downloaded the archive of the container's toolchain (from the files of that job, not from a release), and the run step gave Killed 1, Survived 1 on the package Shop with each. The release job listed the nine files of the release with their checksums and published nothing.

On 2026-12-18 the SARIF report was uploaded with `github/codeql-action/upload-sarif@v4` in the same repository, from the branch of its pull request (`macos-latest`, the package Shop, `category: xcmutate-shop`). The upload passed GitHub's validation, and code scanning opened one alert for the survivor (`boundary`, `Shop/Sources/Shop/Price.swift` line 2) with the message of the log. A second push added a test of the boundary: the run gave Killed 2 and an empty, complete log, and code scanning marked the alert fixed on that branch. A third push used the workflow above: the log of the run was complete and uploaded, and in the same job a second run with `max-mutants: 1` (1 of 2 mutants) wrote a log whose `executionSuccessful` was false, which the step reads as `complete=false`. Nothing was set up in the repository beforehand.

Not tried on GitHub: `baseline-report` (and the nightly workflow that makes the baseline), `fail-on-lost` (its steps were run on a Mac with `scripts/verify-action-compare.sh` and `scripts/verify-action-gate.py`), `test-only-impact-map` (run on a Mac with `scripts/verify-action-compare.sh` and `scripts/verify-action-scope.py`), `package-cache`, `select-tests: impact` on a simulator, and the example workflows as they are written. How the job summary and the warnings look in the browser was not looked at. For the rest, this is what was checked on a Mac:

| | Checked | Not checked |
|---|---|---|
| The action's steps (`action/*.sh`) | Run with the environment variables that GitHub sets, against a package on macOS: `scripts/verify-action.sh` (installation from the sources, the pull-request default of `--since`, the job summary, the annotations, the outputs, the exit codes); the simulator step alone, with a simulator given by id and by name | Checked on GitHub since (above) |
| The workflows in `examples/workflows/` and `.github/workflows/` | `actionlint` 1.7.12 (without its shellcheck pass, which did not finish here): no findings. `action.yml`: parsed as YAML | Everything else. `actionlint` does not read `action.yml` or check the inputs passed to the action |
| `--reporter github` | Unit tests of the output (format, escaping, the limit of ten); on GitHub, the warnings on the lines of a pull request (above) | nothing |
| `--max-mutants`, `--time-limit` | Unit tests; runs on macOS | nothing |
| Xcode Cloud, Bitrise, GitLab CI (`examples/ci-services/`) | `scripts/verify-ci-services.sh`: each example run on a Mac with the service's environment variables, from a shallow clone, against the iOS app of xcmutate-action-test ([below](#xcode-cloud-bitrise-and-gitlab-ci)) | Everything on the services themselves |

Treat the workflows as a starting point and read the log of the first run. This section is updated as parts are verified on GitHub.

## Using xcmutate in your project's CI

### GitHub Actions: the action

[examples.md](examples.md) links nine pull requests on GitHub that show the action's warnings, comment, gates and job summary.

The repository is an action. It installs the tool, boots the simulator, runs the tool, writes the Markdown report to the job summary, turns undetected mutants into warnings on their source lines, uploads the reports as an artifact, and then fails the job with the tool's exit code.

```yaml
name: Mutation testing
on: pull_request

jobs:
  mutation:
    runs-on: macos-latest          # must provide Xcode; building the tool from the sources needs Swift 6.3 or newer
    timeout-minutes: 60
    steps:
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0           # the diff against the base branch needs its history
      - uses: RyoHirota68/xcmutate@v0.23.0   # a released version; the tag must exist
        with:
          workspace: App.xcworkspace
          scheme: App
          destination: platform=iOS Simulator,name=iPhone 16
          fail-on-survived: true
          stop-when-gate-decided: true   # stop at the first gap: the job fails either way
```

In a `pull_request` event the action mutates only the lines that the pull request changes (`--since origin/<base branch>`); in other events it mutates whole files unless you set `since`.

| Input | Meaning | Default |
|---|---|---|
| `project` / `workspace` / `package` | Exactly one of them, relative to the repository root. A `package` in a subdirectory limits the files to mutate to that directory; `project` and `workspace` do not ([above](#what-has-been-verified)) | none |
| `scheme` | Scheme to build and test. Leave it empty on Linux ([below](#on-linux)) | required on macOS |
| `destination` | `xcodebuild` destination. A simulator given as `platform=iOS Simulator,name=<device>` (optionally `,OS=<version>`) or `id=<UDID>` is looked up, booted and passed on as `id=<UDID>`. Empty: `platform=macOS`, or with `profile` the destination of the config file if it has one ([below](#profiles-and-the-destination)) | empty |
| `simulator-permissions` | Permissions to grant on the simulator of the input `destination` before the run, one `<service> <bundle id>` per line (the services of `xcrun simctl privacy`: `camera`, `photos`, `location`, …). Not granted when the destination comes from a profile or from `args` (a warning says so) | none |
| `test-only-pull-requests` | Experimental. `compare`: in a pull request that changes only Swift tests (and some documents or the accepted mutants beside them), run the production files with the tests before and after it and add the comparison to the report ([below](#pull-requests-that-change-only-tests)) | empty |
| `test-only-impact-map` | Experimental. With `test-only-pull-requests: compare`, without `fail-on-lost` and `files`: the path of an impact map that the workflow supplies, to run only the production files that the changed suites reached ([below](#narrowing-the-comparison-with-an-impact-map)) | empty |
| `fail-on-lost` | `true`, with `test-only-pull-requests: compare`: fail the job when a pull request of tests only loses a detection, or when its comparison is incomplete ([below](#failing-a-pull-request-that-loses-a-detection)) | `false` |
| `since` | Git ref for the diff; `none` for whole files | the base branch in a pull request, otherwise nothing |
| `files` | Swift files to mutate. On one line, separated by spaces; or one per line, and then a path may hold spaces. Shell patterns are expanded | all tracked Swift files outside test directories |
| `select-tests` | `none`, `auto` or `reach` | `none` |
| `shared-process` | `auto` for `--shared-process auto` (the tool's default), `true` for `--shared-process`, `false` for `--shared-process off` | `auto` |
| `baseline-report` | JSON report of an earlier run: fail only for mutants that are undetected now and were not then | none |
| `fail-under` | Fail when the score in percent is below this | none |
| `fail-on-survived` | `true`: fail when a mutant is not detected | `false` |
| `profile` | A profile of the config file `xcmutate.yml` (`--profile`); the inputs given here win over it. Give `destination` for a simulator ([below](#profiles-and-the-destination)) | none |
| `stop-when-gate-decided` | `true`: stop as soon as the result of the gates can no longer change (`--stop-when-gate-decided`); the report covers what was run | `false` |
| `max-mutants` | Examine at most this many mutants ([below](#keeping-a-run-inside-a-time-budget)) | none |
| `time-limit` | Stop after this time and report what was run, e.g. `45m` | none |
| `args` | Further arguments for `xcmutate run`, one per line. An option and its value are two arguments: two lines | none |
| `version` | A release such as `0.23.0` or `v0.23.0`, or `source`. A release that is named and cannot be downloaded fails the step | the release of the action's tag; the sources when the action is used by branch or commit |
| `work-dir` | Work directory of the run | a directory under the runner's temporary directory |
| `package-cache` | A `SourcePackages` directory to seed the build with ([Caching](#caching)) | none |
| `report-directory` | Where `mutation.json`, `mutation.md`, `mutation.html`, `mutation.sarif` (for [code scanning](#code-scanning-sarif)), `agent.json` (the report for coding agents, [agent-integration.md](agent-integration.md#3-the-agent-report)) and `progress.jsonl` (the progress of the run, [reports.md](reports.md#the-progress-file)) go; they are uploaded together | `mutation-report` |
| `artifact-name` | Name of the uploaded artifact; empty for none | `mutation-report` |
| `warning-logs` | `true`: the logs and screenshots that the warnings of the report name (`stateLeak`, `workerDropped` and others) are copied from the work directory, which is gone when the job ends, into `warning-logs/` of the report directory, with their paths below the work directory, so that the artifact holds them. At most 20 MB a file and 100 MB in all. They hold the output of the test runs, which GitHub does not mask in an artifact as it masks tokens and other protected values in the job's log; on a public repository anyone can download them. Without it, a run whose warnings name such files says so in the log of its step | `false` |
| `annotations` | `true`: undetected mutants become warnings on their lines | `true` |
| `pull-request-comment` | `true`: one comment on the pull request with the result, edited by later runs ([below](#a-comment-on-the-pull-request)). Needs `pull-requests: write` | `false` |
| `token` | Token for downloading the release binary and for writing the comment | the workflow's token |

Outputs: `exit-code`, `score` (0 to 1; empty when no mutant was scored), `undetected` (the number of Survived and NotReached), `report` (the path of the JSON report), and with `test-only-pull-requests: compare` also `comparison-status` (`not-applicable`, `passed`, `lost` or `incomplete`) `comparison-lost` (the number of lost detections; empty when unknown), [below](#failing-a-pull-request-that-loses-a-detection), and `comparison-scope` (`full`, `files`, or `partial` when [`test-only-impact-map`](#narrowing-the-comparison-with-an-impact-map) narrowed the files, so that `comparison-status` and `comparison-lost` cover only those; empty when no comparison ran).

**How the tool gets there.**

- For a release (`uses: …@v0.23.0`, or `version: 0.23.0`) the action downloads the release archive and checks its SHA-256: `xcmutate-<version>-macos-universal.tar.gz` on macOS. On Linux it tries `xcmutate-<version>-linux-<arch>-swift<x.y>.tar.gz` for the runner's `swift --version` first, then `xcmutate-<version>-linux-<arch>.tar.gz` (built with Swift 6.3), and keeps the first whose executable starts. Linux archives exist for x86_64 only, and 0.20.0 has only the one without a toolchain in its name. Where none starts, the third point applies.
- When the action is used by a branch or a commit, or with `version: source`, it builds the tool from the sources of the action's checkout with `swift build -c release`. That takes several minutes and needs Swift 6.3 or newer on the runner. If the runner's Swift is older, the action stops before the build and says why.
- If the download fails, the result depends on where the version came from. A version named in `version` fails the step, because the job would otherwise run another version than the one it asked for. A version taken from the action's tag is built from the sources of that tag instead, with a notice.
- The executable is cached with `actions/cache`, keyed by the version, or by a hash of the sources and the Swift version. A cached executable whose `--version` is not the one asked for is not used.

**Annotations.** GitHub shows at most ten warnings per step, so the action writes ten, one per line (survivors before unreached code, and kinds of mutants that are rarely equivalent first), and a notice with the number that was left out. When mutants could not be run (RunnerError, NotActivated), the first of the ten is a warning `xcmutate: incomplete`, and nine lines follow. A warning gives the change, the evidence of reach (the tests that executed the code, when `--select-tests reach` recorded them; for unreached code, the tests that ran) and the stable key, and says how many more mutants its line has. The job summary and the artifact have all of them; [reports.md](reports.md#report-formats) gives the order.

#### Reviewing a run with a coding agent

The artifact holds `agent.json`, the report for coding agents. It lists the gaps grouped by function, with the source of each function and the stable key of each gap, and says what a test must tell apart for each kind of change ([agent-integration.md](agent-integration.md#3-the-agent-report)). A reviewer can hand it to an agent instead of running the mutants again:

```bash
gh run download <run id> -n mutation-report -D mutation-report
# give the agent mutation-report/agent.json and the prompt of agent-integration.md
xcmutate run --only '<key>' <the project arguments of the run>   # after the agent wrote a test, for one gap
```

`complete: false` in `agent.json` means that the report covers only part of the selection (`incompleteReasons`: `timeLimit`, `gateDecided`, `sampled`, `shard`, ...); a list without gaps is then not a clean run. The project arguments for `--only` are in `reproduction` of `mutation.json`, and the comment on the pull request shows the whole command. [agent-integration.md](agent-integration.md#a-run-in-ci) gives the steps.

#### A comment on the pull request

With `pull-request-comment: true`, the action posts one comment on the pull request and edits it on every later run, so that the result is where reviewers look without opening the run. The comment holds the score and the counts, up to five declarations that the tests reach without detecting any mutant, up to ten lines with undetected mutants (one per line, in the order of the annotations), the first three of them with their evidence of reach, stable key, a `show` command and one `run --only` command that keeps the project arguments of the run ([reports.md](reports.md#the-first-findings-in-the-comment)), the result of the gates ("No gate was requested." when the inputs name none; with a `profile` the action cannot see its gates and says that every requested gate passed) and a link to the run. The tool writes its text (`--report comment:<path>`, [reports.md](reports.md#report-formats)); the action finds its earlier comment by the hidden first line `<!-- xcmutate: pull request comment -->`.

```yaml
permissions:
  contents: read
  pull-requests: write
```

The workflow needs `pull-requests: write`. A pull request from a fork gets a token that cannot write; the step then gives a warning and the job's result does not change. Outside a `pull_request` event nothing is posted.

Ready-made workflows are in [`examples/workflows/`](../examples/workflows):

| File | What it does |
|---|---|
| [`pull-request.yml`](../examples/workflows/pull-request.yml) | The lines of a pull request; fails for gaps that the main branch did not already have |
| [`nightly.yml`](../examples/workflows/nightly.yml) | Whole files on the main branch every night; its report is the baseline for the pull-request workflow |
| [`swift-package.yml`](../examples/workflows/swift-package.yml) | A Swift package on macOS, no simulator |

#### Code scanning (SARIF)

The annotations stop at ten per step and are gone with the next push. GitHub code scanning keeps an alert for each undetected mutant, shows the alerts in the Security tab with the history of each, and closes an alert when a later analysis no longer reports it. The action writes `mutation.sarif` into the report directory, and `github/codeql-action/upload-sarif` uploads it:

```yaml
permissions:
  contents: read
  security-events: write

    steps:
      # ...
      - uses: RyoHirota68/xcmutate@v0.23.0
        id: xcmutate
        with:
          scheme: App
          destination: platform=iOS Simulator,name=iPhone 17 Pro
      # Only a log of a run that examined everything (below)
      - id: sarif
        if: ${{ !cancelled() }}
        run: echo "complete=$(jq '.runs[0].invocations[0].executionSuccessful' mutation-report/mutation.sarif 2>/dev/null || echo false)" >> "$GITHUB_OUTPUT"
      - uses: github/codeql-action/upload-sarif@v4
        if: ${{ !cancelled() && steps.sarif.outputs.complete == 'true' }}
        with:
          sarif_file: mutation-report/mutation.sarif
          category: xcmutate-nightly
```

Without the action: `--report sarif:<path>` ([reports.md](reports.md#report-formats)). Each undetected mutant is one result, with the operator as its rule and a message with the change, the next step and the stable key. The log carries the key as a partial fingerprint; `upload-sarif` adds its own fingerprint from the source line, and which of the two GitHub uses to follow an alert was not checked.

- **One kind of run per category.** Code scanning compares an analysis with the last one of the same `category` and closes the alerts that are missing. Upload a run of whole files, the nightly one say, under its own category. A run of the lines of a pull request under the same category would close every alert outside those lines.
- **Only complete runs.** A run that was cut short (`time-limit`, a gate decided early), that left mutants without a verdict, that sampled (`max-mutants`) or that is one shard does not report the mutants it did not examine, so their alerts would be closed. For shards, write the log in the merge job: `xcmutate merge --root <checkout> --report sarif:<path>` (`--root`, because the shards' reports name the roots of their own machines). A run that is not complete writes `executionSuccessful: false` in `invocations` of the log, with a notification per reason, and the step `sarif` above then skips the upload. The exit code does not tell: a gate decided early also gives 3.
- **Where it is available.** GitHub: "If you want to use code scanning on private repositories, you need a GitHub Code Security license." In the public repository below it needed no setting. Code scanning keeps at most 5,000 results of an upload ([GitHub's limits](https://docs.github.com/en/code-security/code-scanning/integrating-with-code-scanning/sarif-support-for-code-scanning)).

#### On Linux

On a Linux runner the action runs a Swift package's tests with `swift test` (`--runner swiftpm`, [usage.md](usage.md#running-the-tests-with-swift-test)). Give `package` and leave `scheme`, `destination` and `simulator-permissions` empty; the action stops with an error otherwise. Run the job in the `swift:6.3` or `swift:6.4` container, the toolchain your package builds with: the release has a Linux executable for each, which starts only with the Swift runtime of its toolchain's images, and the action downloads the one of the container's `swift --version` ([install.md](install.md#on-linux)). The image has no `curl`, which the download needs. The checkout belongs to the runner's user, not to the container's, and git refuses such a repository until it is marked as safe; without the `safe.directory` line below the tool stops with git's cause and that command:

```yaml
jobs:
  mutation:
    runs-on: ubuntu-latest
    container: swift:6.3
    timeout-minutes: 30
    steps:
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0
      - run: git config --global --add safe.directory "$GITHUB_WORKSPACE"   # the checkout belongs to another user than the container's
      - run: apt-get update && apt-get install -y --no-install-recommends curl
      - uses: RyoHirota68/xcmutate@v0.23.0
        with:
          package: .
```

Without `curl`, or on a runner where no archive starts (another Swift version, or the Swift of `ubuntu-latest` without a container, which is installed in another directory), the action builds the tool from the sources of its tag instead, which takes several minutes; with the input `version` set, the step fails. Releases up to 0.20.0 have an executable for Swift 6.3 only. `select-tests: reach` and `shared-process` are macOS only. The `swift:6.3` image has no Python; the action then reads the outputs `score` and `undetected` with `swift`. It has no GitHub CLI either, so `pull-request-comment` gives a warning and posts nothing unless the job installs `gh`.

##### Crash handlers of the host

On GitHub's `ubuntu-24.04` runners the kernel hands every process that crashes to `systemd-coredump` (`kernel.core_pattern` is `|/usr/lib/systemd/systemd-coredump …`), and the process does not end before it has been read. `swift test --parallel` runs each XCTest test in a process of its own, so a mutant that crashes the code under test crashes many processes at once, and their handlers, which run on the host outside the job's container, can take the runner's memory. Runs then take longer, crashes held past the time limit become Timeouts, and when the memory runs out the runs without mutants give no result and the tool gives up the machine (`workerDropped`), which leaves the remaining mutants RunnerError ([limitations.md](limitations.md#known-issues)). The tool warns with `hostCrashHandler` when it sees such a handler in a run that had a Crash, a Timeout or a run without mutants that gave no result.

`kernel.core_pattern` belongs to the host's kernel and is not separate per container. In a job with `container:`, a privileged container can set it; give the container `--ulimit core=0` as well, so that the kernel does not write a core file into the working directory of every process that crashes:

```yaml
jobs:
  mutation:
    runs-on: ubuntu-24.04
    container:
      image: swift:6.3
      options: --privileged --ulimit core=0   # to set the host's kernel.core_pattern below; no core files
    steps:
      - run: echo core > /proc/sys/kernel/core_pattern   # the kernel writes a file (none with the limit 0) instead of starting systemd-coredump
      # … the steps of the example above
```

In a job without a container, `sudo sysctl -w kernel.core_pattern=core` does the same, and `docker run --ulimit core=0` sets the limit for a container that the job starts. The setting of `kernel.core_pattern` lasts until the machine restarts. A GitHub-hosted runner is a new machine for every job; on a self-hosted runner the setting changes the machine for every later job, and `--privileged` gives the container the host's devices.

Measured on 2026-12-31 with 0.23.0 on one shard of a Markdown parser (shard 2 of 4, 294 mutants, `--time-limit 20m`), two jobs side by side in the `swift:6.3` container:

| Host crash handler | Mutants run in 20 minutes | Per mutant | Highest load | Lowest available memory |
|---|---|---|---|---|
| as installed | 81 | 14.3 s | 231 | 806 MB of 16 GB |
| off (the job above) | 135 | 8.6 s | 4.6 | 11.6 GB |

The whole package (1,219 mutants in 4 shards) completed in all shards without the handler, in `docker run --ulimit core=0` after `sudo sysctl -w kernel.core_pattern=core`; with the handler, all 4 shards had given up their machine after 11 to 55 minutes. `ulimit -c 0` alone does not help: the kernel starts a handler of a pipe whatever the limit. Neither did `SWIFT_BACKTRACE=enable=no` or a container with `--init` ([#638](https://github.com/RyoHirota68/xcmutate/issues/638)).

#### Pull requests that change only tests

A pull request that only adds or changes tests changes no production line, so the run of the action, which mutates the lines that the pull request changes, has nothing to mutate. With `test-only-pull-requests: compare` (experimental) the action uses [`test-scope` and `compare`](usage.md#pull-requests-that-change-only-tests-test-scope-and-compare-experimental) instead:

```yaml
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0
      - uses: RyoHirota68/xcmutate@v0.23.0
        with:
          package: Shop
          scheme: Shop
          destination: platform=macOS
          test-only-pull-requests: compare
          pull-request-comment: true
```

1. In a `pull_request` event it takes the files that the pull request changes since the merge base with the base branch (`git diff --no-renames`, so a renamed file counts at both of its paths). If they are Swift test files that `test-scope` recognizes, at least one, with at most the companions below beside them, `test-scope` chooses the production files: the input `files` if given, else every file that a run of whole files would mutate below `package`, or with [`test-only-impact-map`](#narrowing-the-comparison-with-an-impact-map) the files that the changed suites reached. Give `files` or a map to keep the cost down.
2. It runs those files twice, on every line (`since` is not applied): with the tests of the merge base, in a detached `git worktree` in the runner's temporary directory and without annotations or comment, and then with the tests of the pull request, as the usual run of the action, which gives the outputs, the annotations and the comment. Neither run applies the gates of the inputs (`fail-on-survived`, `fail-under`, `baseline-report`, `stop-when-gate-decided`): the pull request has no mutated line of its own, and a gate on whole files would fail it for gaps that it did not touch. Gates in a `profile`, in the config file or in `args` still apply. The progress files are `progress-before.jsonl` and `progress.jsonl` of the report directory; the action adds them to `.git/info/exclude` of the checkout, so that the reports are not taken for runs of uncommitted changes.
3. `xcmutate compare` matches the two reports by stable key. The comment, the job summary and `mutation.md` get a section with the mutants detected now and not before, those detected before and not now, and those undetected in both (ten of each). Mutants without a conclusion (`skipped`, `unmatched`, `unavailable`, for example when the production sources differ) are counted, with their reasons in the log and in `comparison.json`. The artifact also holds `before.json`, the report of the first run, and `acceptance-changes.json` when the pull request changes the accepted file.

Under the key of each detection that was lost, the section gives the line, the mutation, and the tests that failed on the mutant in the run with the tests of the merge base. Under the key of each added detection, it gives the tests that fail on the mutant now. At most three names are shown, and `comparison.json` has them all ([the fields](usage.md#compare)). For a Crash, it says that the test process crashed in the test named. When the run named no test (a Timeout names none), it says that. A result that `--reuse` took over from an earlier run is marked as not run. A `comparison.json` of an earlier version has nothing about the run before: the section gives the key and the line, and for an added detection the tests that fail on it now. The names say which tests failed in that run. They do not show which edit of the tests lost the detection, or that no other test could have detected the mutant. This is the section of `scripts/verify-action-compare.sh` for a pull request that leaves `testDiscount` of `Fixtures/Impact` without its assertions:

```text
**Detected before, not now: 1**

The tests named are those that the report of the run with the tests of the base branch names for the mutation. That does not show which edit lost the detection, or that no other test could detect it.

- `Sources/Shop/Price.swift::Price.discounted(_:)::ternary-swap::9fba05e2abd6e66f`
  - `Sources/Shop/Price.swift:3` · `? total - 10 : total` → `? total : total - 10`
  - Before, `PriceTests/testDiscount()` failed on this mutation. After, the tests that ran passed with it (Survived).
```

Companions are the files besides tests that a compared pull request may change. They are given by their paths from the top of the repository, and each has to be a regular file at both ends (not a symbolic link):

| Path | Companion |
|---|---|
| `README.md`, `CHANGELOG.md` | at the top only |
| `docs/**/*.md` | Markdown at any depth below `docs/` |
| `changelog.d/*.md` | directly in `changelog.d/` |
| `xcmutate.accepted.json` | at the top only ([below](#accepted-mutants-in-the-comparison)) |

Each run has its own version of the companions, the one of its commit. A test that reads one of them (a sample in `docs/`, a version in `CHANGELOG.md`) may detect differently because of it, and the comparison would show that as a change of the tests; the comment says so beside the list of companions. A path with a control character is not a companion.

Anything else takes the usual single run: Swift that is not a test, Markdown elsewhere (beside the tests, in `Fixtures/`), package manifests, workflows, `xcmutate.yml`, resources and unknown files. A rename from `docs/` to another folder takes it too, because the new path is not a companion. Companions alone, without a changed Swift test, never start two runs. The log names the companions that it allowed, and the comment lists them.

##### Accepted mutants in the comparison

When the pull request changes `xcmutate.accepted.json`, both runs accept only the keys that both ends accept: the action takes the file of the merge base from git, leaves out the entries that the pull request removes, writes it into a temporary directory outside both checkouts and passes that one path to both runs with `--accepted`. A merge base without the file gives both runs the empty policy. Both checkouts stay as they are. A mutant that the pull request accepts, or stops accepting, is therefore run and judged in both runs: when its tests no longer detect it, the comparison lists it as detected before and not now, and when a new test detects a mutant that the pull request stops accepting, as detected now and not before. Rewording a reason changes nothing in either run.

The comparison counts only what the two runs show. The changes of the accepted file are listed apart, by stable key, in `acceptance-changes.json` of the artifact and in a section of the comment: keys accepted now and not before, keys no longer accepted, and keys with another reason. Changes of `acceptedAt` or `location` alone are not listed. Both the comment and `mutation.md` say which accepted mutants the runs used. An example, for a pull request that removes the assertions of a test and accepts the mutant that they detected:

```text
**Detected before, not now: 1**
- `Sources/Shop/Price.swift::Price.discounted(_:)::ternary-swap::…`

Accepted mutants in both runs: 0 that `xcmutate.accepted.json` accepts both at the merge base and in this pull request, which changes it.

### Accepted mutants that this pull request changes

Not applied to the runs: both read only the keys accepted both at the merge base and in this pull request. …

**Accepted now, not before: 1**
- `Sources/Shop/Price.swift::Price.discounted(_:)::ternary-swap::…`: `The assertions are gone`
**Accepted before, not now: 0**
**Another reason: 0**
```

The run of the pull request is the one that gives the outputs and the comment, so its report judges with those keys too: a mutant that the pull request accepts is listed there as undetected, and the section above says why. The section is added even when there is no comparison (when the first run or `compare` fails).

`--accepted` in `args` is kept: both runs read that file, by its absolute path in the checkout, and the action adds no file of its own. The section on the changes of `xcmutate.accepted.json` then says that the runs did not read it. A relative path is resolved in the checkout, so the run of the merge base reads the same file, even one that git does not track.

There is no comparison when the pull request changes `xcmutate.accepted.json` and one of these holds. The usual single run follows, a warning gives the reason, and the comparison is incomplete (`comparison-status: incomplete`, which fails the job with `fail-on-lost`):

- `args` give `--accepted` with that same file (both runs would read the version of the pull request) or `--root` (the runs would not read the file at the top).
- `args` give no `--accepted`, and a gate could apply outside the inputs that the comparison clears: a profile is given (the input `profile`, or `--profile` or `--config` in `args`), `args` give a gate (`--fail-under`, `--fail-on-survived`, `--baseline-report` or `--baseline`, `--stop-when-gate-decided`), or the `run` object of the config file of the checkout (`xcmutate.yml`, `xcmutate.yaml` or `xcmutate.config.json`, tracked or not) names one (`failUnder`, `failOnSurvived`, `baselineReport`, `stopWhenGateDecided`). Gates of profiles do not count, since no profile applies here. In YAML, any such name followed by a colon in the lines of `run` counts, except on a line that is a comment, so the gates that `xcmutate init` writes as comments do not; without a top-level `run` line (a flow mapping, an indented document), with a flow mapping of `run` that goes on below its line, or with an alias or a merge key in `run`, the whole file is searched; an explicit key (`?`) or a backslash anywhere outside a comment counts as a gate. In JSON, keys that start with `_` do not count. Such a gate would judge the run of the pull request with the keys of both ends, not with the accepted mutants of the pull request.
- `args` give no `--accepted`, and the file of the merge base or of the pull request cannot be read as the tool reads it, holds one key twice with different reasons, or has keys of another scheme (`keyVersion`, when both files give one) than the other.

It costs two runs instead of one. Any other pull request (one that changes production code or files that are neither Swift tests nor companions, or none), any other event, and `since: none` give the usual single run, with a line in the log that says why. So does a runner without `python3` (with a warning), which the step needs: the macOS runners and `ubuntu-latest` have it, the `swift` Docker images do not. When the first run or `compare` fails, a warning says so and the result of the second run stands. Without `fail-on-lost`, the comparison never changes the result of the job. [examples.md](examples.md) links a pull request that shows it.

##### Narrowing the comparison with an impact map

Without `files`, both runs take every production file below `package`, although a change to one suite seldom reaches all of them. An impact map records which suites reached which file in a run of whole files ([usage.md](usage.md#choosing-the-tests-from-an-earlier-run---select-tests-impact)). With `test-only-impact-map` (experimental) the comparison uses one to run only the files that the changed suites reached, on both sides:

```yaml
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0
      # A map of the base branch, written by a run of whole files there (select-tests: reach and
      # args: --write-impact-map impact.json) and uploaded as an artifact, downloaded outside the checkout
      - uses: RyoHirota68/xcmutate@v0.23.0
        with:
          package: Shop
          scheme: Shop
          destination: platform=macOS
          test-only-pull-requests: compare
          test-only-impact-map: ${{ runner.temp }}/impact/impact.json
          pull-request-comment: true
```

The action does not fetch, find or build the map: the workflow supplies the file, from a run that it trusts: a run of whole files on the base branch, at the merge base of the pull request (a run on every push to the base branch gives one; a nightly map narrows only the pull requests whose merge base differs from its commit by the documents that may accompany tests alone: `README.md`, `CHANGELOG.md`, Markdown under `docs/` and `changelog.d/`, the accepted file, `.github/` and the license). A relative path is taken from the checkout. A map inside the checkout is added to `.git/info/exclude`, so that the runs are not taken for runs of uncommitted changes; other files that come with it are not, so download it into a directory of its own or outside the checkout (`${{ runner.temp }}`).

- Before either run, `xcmutate test-scope --since <merge base> --impact-map <map>` chooses the files once, and both runs get the same sorted list with every line mutated. The tests are not narrowed: both runs use the selection they would use without a map.
- The map is used only when it is readable and of this tool's format, was written by the same version of the tool from a clean working tree by a run that mutated every line of its files and ran every test of its suites (the map's `wholeFiles` and `wholeSuites` are true: not a run with `since`, `--only`, `--max-mutants` or `--shard`, nor one with `--only-testing` of single tests, `--skip-testing`, a test plan or tests skipped at run time, each of which records what a suite reaches only partly), says which settings made its mutants (`generator`; a map of 0.22.0 or earlier says none of this), and its commit is an ancestor of the merge base (a map of a commit that only the pull request has, or of another branch, is not) at which nothing but those documents differs from the merge base (other Markdown, beside the tests say, may be a resource that a test reads): a change of production code, of a test (a test file can hold helpers that other suites use), of a resource or of the project after the map's commit can change what the tests reach, so a map of the merge base itself, or of a commit that only documents follow, is the one that narrows. It is not used when `test-scope` cannot answer from it for every changed test (a suite that the map does not know, a helper file without tests, `@Test` functions outside a type), when a test file was removed or renamed, when a changed file no longer declares a suite that it declared at the merge base (what that suite detected may lie outside the map's selection), when a changed test file also declares what other files can use (a function, a variable, another type or an extension of one that is not `private`, a static member, a method that is not a test, a computed property or a nested type of a test type, or an extension of a test type declared in another file: helpers that other suites may call, or tests that subclasses elsewhere inherit; also such a declaration that the file's version at the merge base had and the pull request removes), when one of its suites is a class without `final` that a class in another file inherits from (with its tests), or when the map selects no file. In each of these cases both runs take every file, as without a map, and the log and the section of the comparison in the comment and the job summary say why. A production file that the map does not know (one without mutants when it was made) is added to the selection. After the runs, a narrowed comparison whose runs made their mutants with other settings than the map's run (operators, arid calls, excluded declarations, switches per expression, the platform of the destination: the report's `generator`), or whose run with the tests of the merge base ran another number of tests, or skipped another number, than the map's run (another test plan or filter, or tests skipped on one machine and not on another), is `incomplete`, with that reason, and its lists of keys are not shown (the comment and the job summary say which files ran and why no comparison is shown): the selected suites may reach mutants of those settings in files that the map does not list.
- The comment, the job summary and `mutation.md` say how many of the files ran and from which map's commit, and call a narrowed comparison partial: a test can reach code that the map's run did not see it reach, and a detection added or lost in a file that did not run is not shown. `comparison-scope.json` in the artifact holds the basis (`impact-map`, `full` or `files`), the counts, the files, the map's commit, and the reasons for falling back. The output `comparison-scope` is `partial` for a narrowed comparison: its `comparison-status` (`passed`, say) and `comparison-lost` speak only for the files that ran.
- With `select-tests: auto` or `impact` the map is not used: those choose the tests from the files that a run mutates, so narrowed runs would not run the tests of the map's run. `none` and `reach` run the same tests either way. The selection is looked for in the input, in `args`, and in the config files of the repository (`selectTests`); with a `profile`, or with `--profile` or `--config` in `args`, the map is not used either.
- The input `files` wins over the map. With `fail-on-lost` the map is not used and the gate covers every file, because a map of an earlier run cannot show that no detection was lost outside its selection; the log says so. Give `files` to choose the files of the gate.
- For the full comparison, leave out `test-only-impact-map` (or run the workflow again without it).

On Fixtures/Impact, a change to `PriceTests` runs `Price.swift` alone with the map and both files without it, and the two comparisons give the same added and lost keys in `Price.swift` (`scripts/verify-action-compare.sh` prints the counts and times of both).

##### Failing a pull request that loses a detection

Removing an assertion can leave the tests green while they detect less. With `fail-on-lost: true` the job fails when the tests of a pull request of tests only no longer detect a mutant that the tests before it detected:

```yaml
on: pull_request

jobs:
  mutation:
    runs-on: macos-latest
    permissions:
      contents: read
      pull-requests: write
    steps:
      - uses: actions/checkout@v5
        with:
          fetch-depth: 0          # the merge base with the base branch, for the run with the tests before
      - uses: RyoHirota68/xcmutate@v0.23.0
        with:
          package: Shop
          scheme: Shop
          destination: platform=macOS
          files: Sources/Shop/Price.swift
          test-only-pull-requests: compare
          fail-on-lost: true
          pull-request-comment: true
```

The two runs are those of the comparison above: the same production files, every line, with the tests of the merge base and with those of the pull request, without the gates of the inputs. The gate looks only at the entries of `comparison.json` whose `outcome` is `lost`: a mutant detected (Killed, Crash or Timeout) with the tests before and undetected (Survived or NotReached) with the tests of the pull request. One loss fails the job even when the pull request also adds detections. The score, the number of survivors, and gaps that both runs share never count. A loss is something the pull request did. An incomplete comparison is something the job could not show, and the gate also fails then, so that a comparison that did not work never passes:

| The pull request, the run | `comparison-status` | The job, with `fail-on-lost: true` |
|---|---|---|
| Changes a file that is neither a Swift test nor a [companion](#pull-requests-that-change-only-tests) (production code, other files), changes no Swift test (companions alone, nothing), or the event is not `pull_request` | `not-applicable` | The usual single run decides, with the gates of the inputs; the comment and the log say that the gate was not applied |
| Tests only; every mutant detected before is detected now (new detections, gaps in both runs, and mutants that were undetected, accepted or did not compile before do not matter) | `passed` | Passes, unless the run of the checkout failed |
| Tests only; at least one mutant detected before is undetected now | `lost` | Fails. The comment and the job summary list the lost keys (ten; `comparison.json` of the artifact has them all) |
| The merge base with the base branch cannot be found (a checkout without `fetch-depth: 0`): what the pull request changes is not known | `incomplete` | Fails, for every pull request: give `actions/checkout` `fetch-depth: 0` |
| Swift files only (with companions), and `test-scope` fails: whether they are tests is not known | `incomplete` | Fails, with the error of `test-scope` |
| Tests and `xcmutate.accepted.json`, and the two runs cannot use the keys that both ends accept (an accepted file that cannot be read, a profile or another gate outside the inputs, `--accepted` naming that file; [above](#accepted-mutants-in-the-comparison)) | `incomplete` | Fails, with the reason; the usual single run decides the rest |
| Tests only, and no complete comparison: `test-scope` chooses no production file, a run ends with an exit code other than 0 or that of a gate of a profile (3, 4, 5), a report is missing or unreadable, `compare` fails, the runs selected tests differently, or a mutant that was detected before, or not examined before (`max-mutants`, `time-limit`, RunnerError, NotActivated), has no conclusion now (`skipped`, `unmatched` or `unavailable`) | `incomplete` | Fails, with the reason in the comment, the job summary and the log (`comparison-reason`) |

- A failure of the run of the checkout keeps its exit code (the output `exit-code`) and its message; the gate adds nothing to it except a loss next to a failed gate of a profile.
- Only a pull request whose every changed file is a Swift test or a companion is compared. One that also changes another file, for example `project.pbxproj` when a test file is added to or removed from an Xcode project, or a resource of the tests, takes the usual run, which has no production line to mutate: the gate is not applied to it, and the comment and the log say so. Removing a test file from an Xcode project is therefore not checked by the gate; a Swift package, whose test files need no project file, is.
- The gate covers the production files of the comparison. Without the input `files` those are every file that a run of whole files would mutate below `package`, so the detections of a deleted test file are compared too; with `files`, only those files are, and a detection lost elsewhere is not seen.
- `fail-on-lost` without `test-only-pull-requests: compare`, or a value other than `true` and `false`, is a wrong input (exit code 64). So is `fail-on-lost`, in a `pull_request` event, with `since: none`, with `max-mutants`, or on a runner without `python3`: with any of them no pull request could pass it (a sample leaves mutants without a verdict, so its comparison is never complete; `--max-mutants` in `args` or in a profile gives `incomplete` for the same reason).
- Without `fail-on-lost` (the default) nothing changes: the comparison informs, warnings in the log say when it is incomplete, and the outputs `comparison-status` and `comparison-lost` are set as well.
- The last step decides, after the upload of the artifact and the comment, so both are there when the job fails.

### Profiles and the destination

A profile of `xcmutate.yml` holds run options. `xcmutate init` writes the destination of the Mac where it ran: `platform=macOS` for a Swift package, or a simulator by its name and OS version (`platform=iOS Simulator,name=iPhone 17 Pro,OS=27.2`), which a runner often does not have.

- With `destination` given, the action looks up that simulator, boots it and passes it on the command line, which wins over the profile.
- Without `destination`, the action boots nothing and the run takes the destination of the config file (the profile's, else the one of `run`), or `platform=macOS` when the file has none. A warning says so. For `platform=macOS` that is fine (write `destination: platform=macOS` to drop the warning). For a simulator, write the simulator of the runner in `destination`: the runner may have no simulator of that name and OS version, and the action does not boot it, nor grant `simulator-permissions` on it (a second warning says so when that input is given).
- `--destination` in `args` counts as a destination given: no warning, and the action boots nothing.
- Without `profile` and `destination`, the destination is `platform=macOS`.
- `xcrun simctl list devices available`, as a step of the job, lists the simulators of the runner.
- A profile with `since: null`, which `init` writes when it finds no default branch, [asks for a base](usage.md#a-profile-that-asks-for-a-base). In a `pull_request` event the action gives it the base branch of the pull request. In other events, and with `since: none`, the run stops with exit code 64 instead of mutating every file: set `since` to a ref, or use another profile for whole files.
- The other options of the profile apply as written. `workers` in a nightly profile is the value for the Mac where `init` ran; set it for the runner. A standard GitHub macOS runner (three cores, seven GB) carries one simulator: two workers there finished fewer mutants in the same time than one ([speed.md](speed.md#two-workers-on-a-small-machine)).

```yaml
- uses: RyoHirota68/xcmutate@v0.23.0
  with:
    workspace: App.xcworkspace
    scheme: App
    profile: pr
    destination: platform=iOS Simulator,name=iPhone 16
```

When a destination from the profile names no device that `xcodebuild` finds, or a simulator that is not booted, the tool's message says which destination it was and that it came from the profile, and, when the action runs it, to write the simulator in the input `destination`. The report records a destination that came from the action's default in `settings.defaults`, with the source "the default of the GitHub Action", and not in `settings.fromFile`. This was checked on GitHub with 0.16.0 ([What has been verified](#what-has-been-verified)).

### "No new gaps": a baseline report

`fail-on-survived` on a diff also fails for gaps that were already there on the lines a pull request happens to touch. `baseline-report` fails only for mutants that are undetected now and were not undetected in an earlier report. Mutants are matched by their stable keys, which do not depend on line numbers.

The earlier report has to contain the mutants in question, so it must come from a run over the same files on the main branch without `--since`. That run is long. The nightly workflow makes it and keeps the JSON as an artifact, and the pull-request workflow downloads the latest one with `gh run download`. Exit code 5 then means: this pull request has an undetected mutant that main did not have.

What counts as new:

- Not new: mutants that the nightly run did not examine (not run before its time limit, left out of its sample, or in a file that existed then and that it did not mutate).
- New: the gaps of a file that did not exist at the baseline's commit.
- Also new: the gaps of a file that was only renamed, because a mutant's key holds the path of its file. Make the baseline again after renaming files. The pull-request run prints how many such mutants there are.

To tell these cases apart, the tool asks git about the baseline's commit, so the checkout must have it. A shallow clone (`actions/checkout` without `fetch-depth: 0`) does not. The run then reports this, and the gate ends with exit code 7 (it cannot be confirmed) unless something else already fails it.

When no baseline is found, the example workflow prints a warning and gates on every undetected mutant of the changed lines instead.

### The score over time

`--history <file>` appends one line per run to a file (JSON Lines: date, commit, tool version, scope, counts, both scores, and the interval of a sample). The text, Markdown, comment and JSON reports then say how the score changed since the last comparable run in the file:

```
Change since the last comparable run (2026-12-17 at 0123abc, 78.4% of 512 mutants): +1.6 points.
```

- A run is compared with the last earlier line that has the same scope (`all` or `files`), the same paths on the command line, the same `--exclude` patterns, the same operators, arid calls, excluded declarations and switches per expression (of the command line and the config file together), and the same `--max-mutants` (as given, whether or not the selection was large enough to be sampled), and that was not cut short. A run with `#if` evaluated for Linux (`--destination 'platform=Linux'`) is a series of its own. The root counts as a path from the top level of the git repository, so two projects of one repository are two series, and where the checkout lies does not matter.
- When the earlier run used another version of the tool, the sentence says so: a new version can make or choose other mutants, so part of the change may come from the tool.
- Keep the file outside the repository (as below, in the runner's temporary directory) or at a path that git ignores. A history file that git tracks changes with every run, and the line that a run cut short by `--time-limit` appends makes `--resume` refuse to continue (the reports do not count changes to it as uncommitted changes). The files themselves may differ: a file added under a named directory is a change of the project that the score should show.
- Runs with `--since` or `--only`, runs that were cut short, runs in which mutants got no verdict (RunnerError, NotActivated: the score is then that of the rest) or in which files or declarations were left out because they could not be mutated or did not compile, runs with an `--only` key that names no mutant, resumed runs whose check for state left by earlier runs cannot be repeated (`checksNotRepeated`; also in a merge of shards, one of which was such a run), and single shards are written to the file, with their scores and counts, but neither compared nor compared with: what makes a gate end with exit code 7 and the agent report incomplete. A line that a resumed run with `checksNotRepeated` wrote with an earlier version says `"complete": true`, and later runs can be compared with it; to leave it out, delete that line or set its `complete` to `false`.
- A report of `merge` with `--history` is compared with the last earlier merge in the file of as many shards with the same operators given on the command line. The shards' reports do not say which paths, exclusions or `--max-mutants` they were started with, so keep one history file for each sharded workflow.
- When both runs are samples, the sentence adds whether their 95 % intervals overlap. If they overlap, the change may only be the difference between the two samples.
- Gates do not read the file. It is a record, not a condition.
- Runs and merges that use the same file at the same time on one machine (jobs with other work directories, or a run and a merge) take turns: each holds a lock on the file (`flock`) while it appends its line, so every line is written whole and once, and a run reads the file without a line that another one is still writing. Only this tool's processes take the lock: a script that writes to the file meanwhile is not coordinated. On a file system without `flock` (some network file systems), lines are appended without the lock. A run waits up to 30 seconds for another one that holds the file; then it warns, and it neither shows the change nor appends its line. Its exit code stays that of the gates, as for any other error with the file.
- A line that cannot be read (written by a later version, or cut short) is skipped, with a note on standard error.

The file has to survive between runs. On GitHub, a nightly workflow can keep it in a cache whose key changes every run and that restores the latest one:

```yaml
      - uses: actions/cache@v4
        with:
          path: ${{ runner.temp }}/mutation-history.jsonl
          key: mutation-history-${{ github.run_id }}
          restore-keys: mutation-history-
      - uses: RyoHirota68/xcmutate@<version>   # a release with --history
        with:
          scheme: App
          max-mutants: 300
          args: |                  # one argument per line
            --history
            ${{ runner.temp }}/mutation-history.jsonl
```

This workflow has not been run on GitHub; the option itself is covered by unit tests and by runs on the fixture app. A cache can be evicted after seven days without use, so a weekly workflow, or one that needs the whole record, should commit the file to a branch of its own instead. `history` under `run` or a profile of `xcmutate.yml` sets it too ([usage.md](usage.md#run-options-in-the-config-file-run-and-profiles)).

### Without the action: plain shell

[`examples/ci.sh`](../examples/ci.sh) is the same sequence for any CI system that gives you a Mac: boot a simulator and name it by id, run the tool with reports written to files, map the exit code. The essentials:

```bash
xcrun simctl boot "$UDID" || true; xcrun simctl bootstatus "$UDID" -b
xcmutate run --since origin/main \
  --workspace App.xcworkspace --scheme App --destination "id=$UDID" \
  --select-tests reach --shared-process --time-limit 45m \
  --no-caffeinate --reporter text \
  --report json:mutation.json --report markdown:mutation.md --report html:mutation.html \
  --fail-on-survived
```

On GitHub without the action, add `--report "markdown:$GITHUB_STEP_SUMMARY"` for the job summary and `--report github:-` for the annotations (the text report then goes to standard error).

The script takes its settings from the environment: `SCHEME`, `WORKSPACE` or `PROJECT`, `DEVICE` (a simulator name) or `UDID`, and `BASE_BRANCH`, the target branch of the change request. It fetches that branch from `origin`, and the whole history when the clone is shallow and does not reach the merge base. `--since` compares with `git merge-base`, which a shallow clone often lacks. When `xcmutate` is not on the `PATH`, it installs the release named in `XCMUTATE_VERSION` from its archive and checks the SHA-256. `GATE` replaces `--fail-on-survived` (set it empty for no gate). It writes the reports, the comment report among them, to `REPORTS` (default `mutation-report`).

### Xcode Cloud, Bitrise and GitLab CI

[`examples/ci-services/`](../examples/ci-services) has one example for each of these services. Each calls `examples/ci.sh` (above), and [`post-comment.py`](../examples/ci-services/post-comment.py) posts the `comment` report on the change request. Copy both files into your repository. Like the GitHub Action, `post-comment.py` edits the comment that an earlier run posted (found by the marker in its first line), so a change request keeps one comment. A comment is not a gate: when the token or the change request is missing, or the service refuses the request, the script says so and exits 0.

| | Xcode Cloud | Bitrise | GitLab CI |
|---|---|---|---|
| Example | [`xcode-cloud/ci_post_xcodebuild.sh`](../examples/ci-services/xcode-cloud/ci_post_xcodebuild.sh) | [`bitrise.yml`](../examples/ci-services/bitrise.yml) | [`gitlab-ci.yml`](../examples/ci-services/gitlab-ci.yml) |
| Install | The release archive (`XCMUTATE_VERSION`), or Homebrew in `ci_post_clone.sh` | The release archive | The release archive |
| Base of `--since` | `CI_PULL_REQUEST_TARGET_COMMIT`, or the branch `CI_PULL_REQUEST_TARGET_BRANCH` fetched | `BITRISEIO_GIT_BRANCH_DEST`, fetched | `CI_MERGE_REQUEST_TARGET_BRANCH_NAME`, fetched; `GIT_DEPTH: "0"` |
| Exit code | Fails the action | Fails the build; the later steps marked `is_always_run` still run | Fails the job; `allow_failure: exit_codes: [7]` lets "not everything examined" pass |
| Reports | In the build log only: files that a script writes are not kept | `$BITRISE_DEPLOY_DIR/mutation-report`, uploaded by Deploy to Bitrise.io | `artifacts: paths: [mutation-report/]`, `when: always`, linked from the merge request (`expose_as`); the undetected mutants in the merge request's widget (`artifacts: reports: codequality`) |
| Comment | GitHub: `COMMENT_TOKEN`, a secret environment variable | GitHub: `COMMENT_TOKEN`, a secret | A project access token with the `api` scope in `COMMENT_TOKEN` (the job token cannot write notes) |

The exit codes are those of the tool ([below](#exit-codes)). `examples/ci.sh` uses `--fail-on-survived`, so a mutant on a changed line that the tests do not detect (Survived or NotReached) fails the job with 3. For gaps that the main branch does not already have, keep the JSON report of a nightly run of whole files and pass `--baseline-report` in `GATE` ([below](#no-new-gaps-a-baseline-report)).

None of the three examples has run on its service. `scripts/verify-ci-services.sh` runs each of them on a Mac, with the environment variables that the service documents and a shallow clone. It checks the base, the exit code, where the reports go, and the requests that post and then edit the comment (sent to a stand-in for the API). It cannot check the services' own parts: their YAML schemas, how they clone, the steps of Bitrise's library, and their machines. Read the log of the first run.

#### Xcode Cloud

Xcode Cloud runs `ci_scripts/ci_post_xcodebuild.sh` (next to the project or workspace, executable, with a shebang) after every `xcodebuild` action of a workflow. The example works after the build of a test action (`CI_XCODEBUILD_ACTION` is `build-for-testing`) of a build that a pull request started (`CI_PULL_REQUEST_NUMBER` is set), and does nothing at other times. It runs once for each iOS test action (`CI_PRODUCT_PLATFORM` is `iOS`), so give it a workflow with one test action. It runs the tool on `CI_PROJECT_FILE_PATH` and `CI_XCODE_SCHEME`, on the simulator of the test action (`CI_TEST_DESTINATION_UDID` when this machine has it, else a simulator of `CI_TEST_DESTINATION_DEVICE_TYPE`).

- **Install.** The environment has Homebrew, and a script can download. The example installs the release archive of `XCMUTATE_VERSION`. Set it in the Environment section of the workflow. `brew install RyoHirota68/tap/xcmutate` in `ci_post_clone.sh` works too.
- **Base.** Apple's reference says that Xcode Cloud "tests your changes against the merge of `CI_PULL_REQUEST_TARGET_COMMIT` and `CI_PULL_REQUEST_SOURCE_COMMIT`". It does not say how deep the clone is. The example takes the target commit when the clone has it, and otherwise fetches `CI_PULL_REQUEST_TARGET_BRANCH`. A fetch needs the clone's remote to be readable from the script, which was not tried.
- **Exit code.** A nonzero exit code of a custom script fails the build, so a gate that fails also fails the action.
- **Reports.** Apple: "downloadable Xcode Cloud build artifacts don't include files you create with custom build scripts", and Xcode Cloud deletes them. The example prints the Markdown report into the build log. To keep the HTML or JSON report, upload it from the script to storage of your own.
- **Comment.** For a repository on GitHub, set `COMMENT_TOKEN` as a secret environment variable: a token that may write to pull requests. The example posts on `CI_PULL_REQUEST_TARGET_REPO` and links the build (`CI_BUILD_URL`). Secret values appear as asterisks in the log.
- **Time.** The tool builds the project again in its own work directory, and the run comes on top of the test action. Keep `TIME_LIMIT` (default 45 minutes) below what the workflow may take.

#### Bitrise

The example is a workflow `mutation-testing` that a pull request starts (`trigger_map`). After `git-clone@8`, a `script@1` step runs `ci/xcmutate.sh` with `BASE_BRANCH="$BITRISEIO_GIT_BRANCH_DEST"` (the target branch, set only in builds of pull requests).

- **Install.** The release archive of `XCMUTATE_VERSION`, set in the workflow's `envs`.
- **Base.** The Git Clone step "tries to do a shallow clone (depth of 1)" and by default checks out the merged state of the pull request (`merge_pr: "yes"`). The script fetches the target branch and, because a clone of depth 1 does not reach the merge base, the whole history. To fetch less, set `clone_depth` of the Git Clone step to a depth that reaches it.
- **Exit code.** A step that exits nonzero fails the build, and the later steps run only if they are marked `is_always_run`. The comment step is marked so, and `deploy-to-bitrise-io` is always run by default.
- **Reports.** The script writes them to `$BITRISE_DEPLOY_DIR/mutation-report`, and `deploy-to-bitrise-io@2` with `deploy_path` set to that directory uploads its files as artifacts of the build. With a directory, the step uploads the files in it but not its subdirectories.
- **Comment.** Add `COMMENT_TOKEN` as a secret (a GitHub token that may write to pull requests). The step takes `owner/name` from `GIT_REPOSITORY_URL` and the number from `BITRISE_PULL_REQUEST`. For an app on another host, replace this step: `post-comment.py` speaks the APIs of GitHub and GitLab.

#### GitLab CI

The example is a job for merge request pipelines (`rules: - if: $CI_PIPELINE_SOURCE == "merge_request_event"`) on GitLab's hosted macOS runners (`tags: [saas-macos-medium-m1]`, `image: macos-27-xcode-27`). GitLab offers them in the Premium and Ultimate tiers and calls them beta. On a Mac runner of your own, use its tag instead. GitLab's page says that these runners are headless and do not support "workloads that require UI interactions such as testmanagerd". Whether unit tests on a simulator run there was not tried.

- **Install.** The release archive of `XCMUTATE_VERSION`.
- **Base.** `GIT_DEPTH: "0"` gives the whole history (new projects clone 20 commits deep by default), and the script fetches `CI_MERGE_REQUEST_TARGET_BRANCH_NAME`. In a merged results pipeline, `HEAD` is the merge, and its merge base with the target branch is the commit of the target branch that it merged, so the run still takes the lines of the merge request.
- **Exit code.** It fails the job. `allow_failure: exit_codes: [7]` makes 7 ("not everything could be examined", which says nothing about the tests) a warning. Remove it to fail the job then too. `timeout: 1h` must be longer than `TIME_LIMIT`.
- **Reports.** `artifacts: when: always` keeps `mutation-report/` when the job fails, and `expose_as` links it from the merge request.
- **Code Quality.** `artifacts: reports: codequality` hands `mutation-codequality.json` ([reports.md](reports.md#report-formats)) to GitLab, which lists the undetected mutants in the merge request's widget, on every tier; Premium adds them to the pipeline's page, and Ultimate shows them in the diff. GitLab compares the findings with the latest report of the target branch, by fingerprint (a hash of the stable key), and lists the new ones and the resolved ones. The example job runs only for merge requests, so the target branch has no such report and every finding counts as new. Do not publish a Code Quality report from the target branch as well: the merge request's run takes only its changed lines (`--since`), so GitLab would list every finding of the target branch outside those lines as resolved. For the same reason, a run that was cut short lists the mutants it did not examine as resolved; the format cannot say so, and the tool warns when it writes the report of such a run.
- **Comment.** `after_script` runs `post-comment.py`, which posts a note through `CI_API_V4_URL` with the header `PRIVATE-TOKEN`. The job token (`CI_JOB_TOKEN`) may only read notes. Add a project access token with the `api` scope as a masked CI/CD variable `COMMENT_TOKEN`. The note links the job (`CI_JOB_URL`).

### Exit codes

What each code says about the tests; [reports.md](reports.md#gates-and-exit-codes) has each code in full.

| Code | Meaning | What it says about the tests |
|---:|---|---|
| 0 | Finished; every requested gate passed (or no gate was requested) | Nothing was found, among what was examined |
| 1 | An error that the tool did not expect (a report that cannot be written, a defect) | Nothing |
| 3 | `--fail-on-survived`: a mutant was not detected | They have a gap |
| 4 | `--fail-under`: the score is below the threshold | They have gaps |
| 5 | `--baseline-report`: an undetected mutant that the earlier report does not have | The change added a gap |
| 6 | The tests fail without any mutant, or no test ran | Fix the tests or the selection first |
| 7 | Not everything could be examined: mutants could not be run (with or without a gate; the report says how many beside its score), or a gate was requested and mutants were not run before `--time-limit`, the limit stopped the check for state left by earlier runs (`stoppedCheck`), a resumed run could not repeat that check (`checkNotRepeated`), or a file could not be mutated | Nothing about the tests. Do not read it as "the tests are weak". If mutants could not be run, read the `workerDropped` warning: the simulator or the tests without mutants are what failed |
| 2 | The run itself did not work: build, simulator, the tool; or the time limit was reached before the first mutant | Nothing |
| 64 | The options are wrong | Nothing |
| 130 | Interrupted (the job was canceled) | Nothing |

When several gates fail, the lowest of their codes is returned. A report is written for the codes 0, 3, 4, 5 and 7, and for 130 once the first mutant has started. The action prints the tool's own reason (the `message` of `runEnd` in the progress file, [reports.md](reports.md#the-progress-file)) as error annotations after the line for the code: for 7, the kinds of mutants that were not run and the other things that were not examined.

### Keeping a run inside a time budget

In the order in which they should be tried:

1. `--since`: only the changed lines. This is what makes a pull-request run short at all.
2. Narrow the tests (`--select-tests reach`, with `--shared-process`) when a run of all tests takes more than a few seconds: [speed.md](speed.md).
3. `--time-limit 45m`: when the time is up, the running tests are stopped, the mutants that have a verdict are reported, and the others are listed in the report as not run (`pendingKeys`, `timeLimitReached: true`, a `timeLimit` warning).
   - The exit code is 0 without a gate. With a gate it is the gate's own code if the results so far already fail it (a survivor is a survivor; `--fail-under` when the score could not reach it even if every mutant not run were detected), and otherwise 7, because a run that did not finish cannot confirm a gate.
   - Set the limit below the job's `timeout-minutes`, so that the job ends with a report instead of being canceled without one.
   - The limit counts from the start of the run and must leave room for the build and the two runs of the tests without mutants. If it is reached before the first mutant, there is no report and the exit code is 2.
   - `--resume` continues a run that the limit cut short, in the same work directory. When the limit stopped the check after the last mutant (`stoppedCheck`), a resumed run cannot repeat that check and a gate on it ends with 7: run again without `--resume`.
4. `--max-mutants 200`: examine at most that many mutants.
   - Which ones is decided by their stable keys alone. Each file gives a share of the sample in proportion to its mutants, and within a file the keys are taken in the order of their SHA-256. The same sources give the same sample in every run and on every machine. A change in one file reorders the mutants of that file only, and moves at most a few mutants of other files in or out of the sample.
   - With `--time-limit`, the sampled mutants run in an order that alternates between the files, in proportion to their shares of the sample (the order of the keys' priorities that choose the sample, so that the first k mutants of the order are the sample of `--max-mutants k`). Without a time limit they run file by file, which keeps the mutants of a shared process close together and its runs without mutants short. The reports keep the order of the files.
   - The reports say how many mutants were left out (`sampling`, a `sampled` warning).
   - They also estimate the score of the whole selection: "Score of the whole selection, estimated from the sample: 78%, 95% interval 71% to 84%." (`scoreInterval` in the JSON report and in `sampling` of the report for agents). The interval is Wilson's, for a sample drawn without replacement from the selection. Spreading the sample over the files makes the score of a sample vary less than that of a sample drawn without regard to files (by 15 to 20 % on the fixture app and on BonMot), and the interval does not count on that, so it is a little wider than it needs to be: in simulations on those two projects, it held the score of the whole selection in 94 to 98 % of the samples. A nightly score that moves by less than the width of the interval may be noise; two runs whose intervals do not overlap differ.
   - **The score and the gates are those of the sample.** A survivor in the sample is a real gap, and a gate that passes says nothing about the mutants that were not examined.
   - Use it for a trend over a whole project, not as the gate of a pull request. With `--since` there are rarely enough mutants for it to matter.
   - The report of a sampled run can be the `baseline-report` of the pull-request gate. It lists the mutants that it left out, and a gap among them is not counted as new.

`--time-limit` keeps the mutants that the tool got to; `--max-mutants` keeps a sample spread over the code. A nightly run of a large project can use both: a sample that fits the night, and the limit as a guard. Without a sample, the mutants run file by file, so a run that the limit cuts short has results for the first files only. With a sample, the mutants that the limit lets run are spread over the files, about like a smaller sample (with several workers or shared processes, the mutants do not end exactly in the order in which they started, and mutants that no test reaches cost no run). The price: a shared process then gets mutants of every file, and its run without mutants at the start runs the suites that reach any of them. The score of the whole selection is still not estimated for a cut run, and `--resume` runs the rest of the sample.

### Splitting a run across machines

When the mutants of a nightly run take hours, `run --shard k/n` splits them across n jobs, and `xcmutate merge` makes one report of the n JSON reports and checks the gates over all of them.

- The share of a mutant depends on its stable key alone (SHA-256 of the key, modulo n), so every job splits the same sources the same way without talking to the others. The split comes after `--only` and `--max-mutants`: `--max-mutants 200 --shard 2/4` is the second quarter of the same 200.
- A run with `--shard` takes no gate: the score of one shard says nothing about the run. Give the gates to `merge`.
- `merge` refuses (exit code 2) a set of reports that is not the n shards of one split: a shard missing or given twice, reports of another commit, other sources or options, another tool version. Each report records how many mutants were split and a digest of their keys, and the shards together must hold exactly those. Missing work cannot pass a gate this way.
- A shard that was cut short (`--time-limit`, or a signal) leaves its mutants as not run in the merged report, as one run would. The merged report has one cause, from the shards in this order: a shard that was interrupted (a signal, such as Ctrl-C or a cancelled job) makes the merged run interrupted (`interrupted: true` without `timeLimitReached`; `merge` writes its reports and exits with 130, with or without a gate); otherwise a shard that reached its time limit makes it a time-limit stop (`interrupted` and `timeLimitReached`, with the budget and gate rules of `--time-limit`); otherwise it finished. A shard that reached its time limit while another was interrupted gets a warning `shardStopped` that names it.
- `merge` refuses (exit code 2) a shard report whose stop flags contradict each other: a stop by `--stop-when-gate-decided` (a shard takes no gate), `timeLimitReached` without `interrupted`, or mutants not run (`pendingKeys`) in a shard that says it was not cut short. A shard that was cut short with no mutant left to run (in its final run without mutants) is valid.
- `--resume` continues a shard in its own work directory; a different `--shard` is refused.
- Every shard builds the project and runs the tests without mutants once. Splitting pays off only when the mutants take much longer than that; a pull request with a few mutants does not gain. The merged report adds up the times of the shards (machine time), not the wall-clock time of the jobs side by side. How much faster a split run is on GitHub's runners has not been measured.

On GitHub, a matrix job per shard and one job that merges (the action has no input for `--shard` yet; this uses the tool directly):

```yaml
jobs:
  mutants:
    runs-on: macos-latest
    strategy:
      fail-fast: false
      matrix:
        shard: [1, 2, 3, 4]
    steps:
      - uses: actions/checkout@v4
      - run: brew install RyoHirota68/tap/xcmutate
      - run: |
          xcmutate run --workspace App.xcworkspace --scheme App --destination "id=$UDID" \
            --shard ${{ matrix.shard }}/4 --no-caffeinate --report json:shard-${{ matrix.shard }}.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: shard-${{ matrix.shard }}
          path: shard-${{ matrix.shard }}.json
  merge:
    needs: mutants
    if: always()
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v4
      - run: brew install RyoHirota68/tap/xcmutate
      - uses: actions/download-artifact@v4
        with:
          pattern: shard-*
          merge-multiple: true
      - run: |
          xcmutate merge shard-*.json --report "markdown:$GITHUB_STEP_SUMMARY" \
            --report json:mutation.json --report html:mutation.html --report agent:agent.json --fail-under 70
```

Boot the simulator in each shard job as in [the plain shell section](#without-the-action-plain-shell). This workflow has not been run on GitHub; `run --shard` and `merge` were checked on a Mac (three shards of a package merged into the same keys, verdicts and score as one run).

### Caching

- The tool. The action caches the executable. Without the action, cache the file itself, keyed by the version.
- Swift packages of your project. `--package-cache <SourcePackages directory>` clones an existing package checkout into the work directory's DerivedData before the first build, so packages are not fetched again (`package-cache` input of the action). The example workflows keep such a directory with `actions/cache`, keyed by the hash of `Package.resolved`; when the directory does not exist yet, the action fills it from the build of that run.
- The build. The work directory (`--work-dir`) holds the DerivedData of the instrumented build, and a later run with the same work directory builds incrementally: on a developer's Mac, 233 to 280 s from nothing against 44 to 56 s afterwards on a large app ([speed.md](speed.md)). On a self-hosted runner, where the work directory simply stays, this carries over; give every job that can run at the same time its own `--work-dir`, since one run locks its work directory. On a hosted runner, see [the build on a hosted runner](#the-build-on-a-hosted-runner) below.
- Results. `--reuse` takes over Killed results from an earlier run in the same work directory while no product code changed ([usage.md](usage.md#reusing-results)). It helps a re-run after tests were added, on a runner that keeps the work directory.

#### The build on a hosted runner

A cache of the DerivedData makes the next build incremental only when two more things are in place:

- **The marker file.** Restore `xcmutate-workdir.json` of the work directory together with `DerivedData`. A work directory that holds `DerivedData` alone was not made by the tool, and `run` refuses it (exit code 2) before it deletes anything.
- **Modification times.** A fresh checkout gives every file a new modification time, the work copy keeps those times, and Xcode then compiles every file again. Give each file a time that depends only on its content, before the run: the same content gets the same time as when the cache was made, changed content another one.

The action's work directory is `$RUNNER_TEMP/xcmutate-work` unless `work-dir` says otherwise; it is the same path in every run, as the build needs.

```yaml
- uses: actions/checkout@v5

# The same content gets the same modification time in every run (from the blob id of git; no history needed)
- name: Modification times from the content
  run: |
    git ls-files -s -z | python3 -c '
    import os, sys
    for entry in sys.stdin.buffer.read().decode().split("\0"):
        if not entry:
            continue
        info, path = entry.split("\t", 1)
        mode, blob = info.split()[:2]
        if mode != "160000":
            time = 946684800 + int(blob[:8], 16) % 900000000
            os.utime(path, (time, time), follow_symlinks=False)'

- uses: actions/cache@v5
  with:
    path: |
      ${{ runner.temp }}/xcmutate-work/DerivedData
      ${{ runner.temp }}/xcmutate-work/xcmutate-workdir.json
    key: xcmutate-deriveddata-${{ github.sha }}
    restore-keys: xcmutate-deriveddata-

- uses: RyoHirota68/xcmutate@v0.23.0
  with:
    # ...
```

This was checked on 2026-12-02 in [xcmutate-action-test](https://github.com/RyoHirota68/xcmutate-action-test) (`macos-latest`, Xcode 26.6), with the iOS app, one file mutated (`files`), and a commit between the run that saved the cache and the run that restored it. Which files the build compiled tells whether it was incremental (the build log in the work directory):

| Setup | Compiled after the change | Build |
|---|---|---|
| No cache (7 runs) | every file of the app and of the tests (listed in one of the runs) | 49 to 144 s |
| The cache without setting modification times | every file | 51 s |
| The cache, times from the content (above) | the mutated file and the changed test file only | 35 s |
| The cache, times from the last commit of each file | the mutated file and the changed file only | 131 s |
| [`irgaly/xcode-cache`](https://github.com/irgaly/xcode-cache) 1.9.2 (it stores modification times with a hash of each file and puts them back), on the whole work directory | the mutated file and the changed file only | 56 s |

- In the run with times from the content, the change was a new test that kills a mutant that had survived. The build picked it up: the mutant was Killed, the other verdicts stayed. In the other runs the verdicts were those of the runs without a cache.
- The cache held 30 MB; restoring it took 1 to 3 s, saving it 3 s.
- On this small app the build time says little: most of it is not compiling, and it varied between 49 and 144 s on fresh runners. What the cache saves on a large app was not measured on a hosted runner; on a Mac it is the difference above (233 to 280 s against 44 to 56 s). A DerivedData of several gigabytes also takes longer to restore and counts against the cache limit of the repository.
- Times from the last commit of each file need the whole history and can give two different contents the same time (a merge commit that changes a file is not counted by `git log --name-only`), so the times from the content are preferred.

### Practical notes

- **One booted simulator, named by id.** A simulator that `xcodebuild` has to boot is shut down after every invocation, which multiplies the time per mutant. The action boots it; in plain shell, `xcrun simctl boot` and `bootstatus -b` first. (`run` boots a destination that is shut down by itself, but granting permissions, below, needs the simulator booted.)
- **Grant the app's permissions on the simulator first.** A runner's simulator is new: the first use of the camera, of notifications or of the location shows a system dialog over the app, the tests hang behind the dialog regardless of the mutant, and the tool drops the destination after a few mutants (the report then says that mutants could not be run, and the exit code is 7). With the action: the input `simulator-permissions`, one `<service> <bundle id>` per line (`camera com.example.App`). In plain shell: `xcrun simctl privacy <UDID> grant camera com.example.App` after booting.
- Projects that generate their Xcode project need `--prepare 'xcodegen generate'` (or the equivalent); the command runs in the work copy. With the action, pass it through `args` (`--prepare` on one line, the command on the next).
- **Package macros on a new machine.** `xcodebuild` refuses the macros of Swift packages that were never trusted on the machine ("must be enabled before it can be used"). Pass `--build-arg=-skipMacroValidation` (in `args`, or `buildArg` in `run` of the config file, which `init` writes when it is given the option); it trusts every macro of the project's dependencies without the check ([usage.md](usage.md#mutants-that-do-not-compile)).
- Files that git ignores are not in the work copy. Create them in `--prepare` ([usage.md](usage.md#when-the-build-cannot-find-a-file)).
- Accepted mutants (`xcmutate.accepted.json`, committed in your repository) do not count as undetected, so a gate does not fail for them.
- **Pin the version** (`@v0.23.0`, not a branch), so that results do not change under you.
- Xcode build phase instead of CI: `--reporter xcode` prints survivors as warnings that Xcode shows on the source lines.

## A large app

What the measurements in [speed.md](speed.md) say for an app whose unit tests take a minute or more. The numbers there come from a fixture with 1,105 tests (31 s) and from runs on a production app with about 7,000 tests (90 to 100 s). None of those runs was made in CI. They show the conditions under which a run was fast on a developer's Mac, and are not a promise for a hosted runner.

- Pull requests: `--since`, `--select-tests reach`, `--shared-process`. With a long test run, the time per mutant is the time of the tests that run for it. `reach` runs, for each mutant, the suites that execute it; it needs `--shared-process` to narrow code that a single test covers.
- Choose the tests from the nightly run: the nightly run (whole files, `select-tests: reach`) adds `--write-impact-map impact.json` through `args` and uploads the file; the pull-request run downloads it and uses `--select-tests impact --impact-map impact.json` through `args`. Every run of all tests in the pull-request run (the baseline, the first run of a shared process, the runs alone against all tests, the rechecks, the final baseline) is then a run of the suites that ran the changed files. The results hold among those suites, the nightly run stays the reference, and the run says when it had to run all tests ([usage.md](usage.md#choosing-the-tests-from-an-earlier-run---select-tests-impact)). With 15 minutes for all tests and 45 tests for the changed file, a run of all tests in the pull request becomes about a minute; the build is then the largest part.
- Budget for the survivors. With `reach`, a mutant that passes the tests that reach it is run once more against all tests before it is reported as Survived ([usage.md](usage.md#selecting-tests) says why). Each such mutant costs one run of all tests. On the fixture with 1,105 tests, 75 mutants took 495 s without that run and 954 s with it, for 12 survivors. On a diff the survivors are few; in a nightly run over many files they are the larger part of the time. `--no-recheck-survivors` removes the cost and marks those survivors as "not run against all tests"; use it only when you accept that such a survivor may be one that all tests would have killed.
- A test plan for mutation runs: one configuration, unit tests only. Every configuration multiplies the runs; a UI test target in the scheme is built every time, and a selection that contains one is not served by `--shared-process`. Select the unit-test targets with `--only-testing`.
- A time limit below the job's timeout, so that a slow night ends with a report (`time-limit`).
- Numbers to publish, or a nightly run that has the time: `--confirm-kills full` (through `args`) also runs every mutant that its narrowed tests detect against all tests. It costs one run of all tests per detected mutant.
- The whole project, nightly: name the files that matter (`files`), and take a sample (`max-mutants`) if the run does not fit; the report of that run is the baseline of the pull-request gate.
- Hosted or self-hosted. A self-hosted Mac keeps the simulator booted and the work directory warm, which is where most of the fixed cost of a run goes (build, package fetch, first launch). On a hosted runner all of that is paid in every job; how long that takes for your app is something only a first run will show.

## This repository's CI

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) builds the tool and runs its unit tests (`swift build`, `swift test`) on a macOS runner. The unit tests need no simulator. [`.github/workflows/release.yml`](../.github/workflows/release.yml) builds the release archives for a tag ([install.md](install.md)); its job `linux-archive` builds a Linux archive with `scripts/make-linux-release.sh` in the `swift:6.3` and in the `swift:6.4` container, installs each with the action's install step and runs the action's run step with it on [example 8](examples.md) (Killed 1, Survived 1 expected) before the release is published. `ci.yml` runs the same jobs on pull requests, without publishing anything, and the job `linux` runs `scripts/verify-swiftpm-runner.sh` with both toolchains, after the unit tests except the suites that need macOS (`scripts/portable-unit-tests.sh` names them). [`.github/workflows/test-only.yml`](../.github/workflows/test-only.yml) runs `scripts/verify-action-compare.sh` on a macOS runner for pull requests that change `action/run.sh`, `action/compare-tests.py`, `action/comparison-gate.sh`, `action/result.sh` or `action/comment.sh` ([the input `test-only-pull-requests`](#pull-requests-that-change-only-tests)). [`.github/workflows/smoke.yml`](../.github/workflows/smoke.yml), also started by hand, runs the action once on the smallest fixture package and compares the verdicts with the expected ones. Its purpose is to show whether a run works with the Xcode of the runner image. It has been run twice and passed both times (above).

`ci.yml` runs on pushes to `main`, on pull requests, and when started by hand (`workflow_dispatch`): the "Run workflow" button on the Actions tab, or `gh workflow run ci.yml`. Pushes run it only in `RyoHirota68/xcmutate`, not in forks. `release.yml` starts when a tag `v<version>` is pushed.

`Package.swift` declares Swift tools version 6.3. The workflow runs on GitHub's standard macOS image (`macos-26-arm64`, Xcode 26.6, Swift 6.3.3). The runner label and the Xcode version are inputs, so that they can be changed without editing the workflow:

| Input | Repository variable (used when the input is empty) | Default |
|-------|----------------------------------------------------|---------|
| `runner` | `CI_RUNNER` | `macos-latest` |
| `xcode` (selects `/Applications/Xcode_<value>.app`) | `CI_XCODE` | the runner's default Xcode |

Read the "Show toolchain" step of a run. If a later image has a Swift older than 6.3, pick a runner image and Xcode version that has it and set the two repository variables. For `push` and `pull_request` the inputs are empty and the workflow uses the repository variables, then the defaults.

### What is not in CI

`scripts/verify-fixture.sh <UDID>` runs all fixture expectations on an iOS simulator; `scripts/verify-muter-fixtures.sh` runs Muter's sample projects; `scripts/verify-action.sh` and `scripts/make-release.sh` run on macOS without a simulator. None of them is a workflow, on purpose:

- the first two need a simulator runtime, XcodeGen and, for the second, a network fetch, none of which has been tried on a hosted runner;
- together they take the better part of an hour of macOS minutes per run;
- several expectations depend on timing (timeouts, crashes), which is likely to behave differently on a loaded shared runner, and an unverified workflow that fails for such reasons would teach people to ignore it.

They are run by hand before changes to `Sources/`, `scripts/`, `action/` or `Fixtures/` are merged, on a Mac or with the workflow `checks.yml` started by hand; [CONTRIBUTING.md](../CONTRIBUTING.md) says when. Turning the other macOS-only ones into a workflow is reasonable once someone has run them on a hosted runner and seen stable results, as was done for the regressions.

`scripts/verify-regressions.sh` has a workflow, `.github/workflows/regressions.yml`, started by hand (`gh workflow run regressions.yml --ref <branch>`): the tool is built once, then the fixtures run one after another in batches, by default two, each on one macOS runner (a run takes three macOS runners: the build and the two batches). It is not a required check and does not run for pull requests or pushes, because hosted macOS runners are often all busy. A pull request that changes what decides a verdict runs it before the merge, and a release runs it on the commit it tags. On 2026-12-21 the 53 runs of the 11 fixtures gave the expected verdicts on `macos-latest` (Xcode 26.6) as they did on a Mac with Xcode 27.2; each fixture took 5 to 14 minutes in a job of its own, before the fixtures ran in batches. From those minutes, each of the two batches is planned at about 40 minutes.
