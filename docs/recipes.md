# Which options for which task

`xcmutate run` has about 60 options, and `xcmutate run --help` lists them by name. This page starts from the task instead: each row names the options for it and links to the section that says what they do, what they cost and when they do not apply. [usage.md](usage.md) describes every option.

## A first run

| I want to… | Use | Details |
|---|---|---|
| set up a project and keep its options for later runs | `xcmutate init` | [usage.md](usage.md#init) |
| use the options that `init` wrote | `--profile pr` | [usage.md](usage.md#run-options-in-the-config-file-run-and-profiles) |
| check only the lines my branch changed | `--since origin/main` | [usage.md](usage.md#what-a-run-does) |
| count the mutants of a change before I run it | `xcmutate list --since origin/main` | [usage.md](usage.md#list-and-instrument) |
| see what a run of my change would do, what is still missing, and the command for it, without building | `xcmutate plan --since origin/main` | [usage.md](usage.md#plan) |
| leave out the UI tests of an app | `--only-testing <UnitTestTarget>` | [usage.md](usage.md#--only-testing) |
| build a project that needs files git ignores, such as `Pods`, a local `.xcconfig` or a generated Xcode project | `--prepare 'xcodegen generate'` | [usage.md](usage.md#when-the-build-cannot-find-a-file) |
| leave files out of the run | `--exclude 'Sources/Generated/**'` | [configuration.md](configuration.md#which-files-are-mutated) |

The tool works on a copy of the repository, and the copy leaves out the files that git ignores. `--prepare` runs a shell command in the copy before the build, so that it can create them.

## Reading and acting on the results

| I want to… | Use | Details |
|---|---|---|
| know what a result means and what to do about it | | [results.md](results.md) |
| read the results in a browser | `--reporter html` | [reports.md](reports.md#report-formats) |
| write several formats to paths I choose | `--report html:out/mutation.html --report json:out/mutation.json` | [reports.md](reports.md#report-formats) |
| see the gaps as warnings on their lines in Xcode | `--reporter xcode`, from a Run Script build phase | [reports.md](reports.md#report-formats) |
| follow a long run from a script | `--progress-file progress.jsonl` | [reports.md](reports.md#the-progress-file) |
| see one mutant as code | `xcmutate show '<key>'` | [usage.md](usage.md#show-and-apply) |
| try a new test against a mutant in Xcode | `xcmutate apply '<key>'`, then `git restore` | [usage.md](usage.md#show-and-apply) |
| run one mutant again after writing a test | `--only '<key>'` | [usage.md](usage.md#run) |
| leave out a mutant that no test can detect | `xcmutate accept '<key>' --reason '…'` | [results.md](results.md#when-no-test-can-tell-the-change-apart) |
| keep code such as debug-only code from being mutated | `// xcmutate:disable-next-line <operator> -- <reason>` | [configuration.md](configuration.md#disable-comments) |

Without `--report`, the files go to `<work-dir>/report/`; the run prints the work directory at the end.

## Speed

| I want to… | Use | Details |
|---|---|---|
| keep a run on a simulator from booting it for every mutant | nothing: `run` boots a shut-down simulator once and shuts it down at the end; `xcrun simctl boot <UDID>` beforehand keeps it running between runs | [speed.md](speed.md#2-a-booted-simulator) |
| make a run with many tests faster | `--select-tests reach --shared-process` | [speed.md](speed.md#3-run-only-the-tests-that-matter) |
| run many mutants in one test process | nothing: the tool decides by default (`--shared-process auto`); `--shared-process` to use them always | [speed.md](speed.md#5-several-mutants-per-process---shared-process) |
| give every mutant a test process of its own | `--shared-process off` | [usage.md](usage.md#--shared-process) |
| speed up an app whose tests do not pass twice in one process | `--launch-directly` (experimental) | [speed.md](speed.md#one-process-per-mutant-started-by-the-tool---launch-directly) |
| run one configuration of a test plan | `--only-test-configuration <name>` | [speed.md](speed.md#4-one-test-plan-configuration---only-test-configuration) |
| run mutants on several simulators at once | `--workers 2` | [speed.md](speed.md#6-several-destinations-at-once---workers) |
| skip the mutants that the previous run killed | `--reuse` | [speed.md](speed.md#8-do-not-repeat-what-was-settled---reuse) |

## Long runs

| I want to… | Use | Details |
|---|---|---|
| stop a run after a set time and keep what it found | `--time-limit 45m` | [ci.md](ci.md#keeping-a-run-inside-a-time-budget) |
| examine a sample when there are too many mutants | `--max-mutants 200` | [ci.md](ci.md#keeping-a-run-inside-a-time-budget) |
| continue a run that stopped | `--resume` | [usage.md](usage.md#interrupting-and-resuming) |
| remove the work directory of a repository | `xcmutate clean` | [usage.md](usage.md#clean) |
| keep the crash reports of mutants that crash the app out of `~/Library/Logs/DiagnosticReports` | `--shared-process --remove-crash-reports` (only test hosts that the tool started on a simulator) | [usage.md](usage.md#options) |

## CI

| I want to… | Use | Details |
|---|---|---|
| run in GitHub Actions | `uses: RyoHirota68/xcmutate@<version>` | [ci.md](ci.md#github-actions-the-action) |
| run in another CI system | [`examples/ci.sh`](../examples/ci.sh) | [ci.md](ci.md#without-the-action-plain-shell) |
| run in Xcode Cloud, Bitrise or GitLab CI | [`examples/ci-services/`](../examples/ci-services) | [ci.md](ci.md#xcode-cloud-bitrise-and-gitlab-ci) |
| fail CI when any mutant is undetected | `--fail-on-survived` | [ci.md](ci.md#exit-codes) |
| fail CI when the score is below a threshold | `--fail-under 80` | [ci.md](ci.md#exit-codes) |
| fail CI only on new gaps | `--baseline-report main.json` | [ci.md](ci.md#no-new-gaps-a-baseline-report) |
| end a failing CI run as soon as the result is known | `--stop-when-gate-decided` | [reports.md](reports.md#gates-and-exit-codes) |
| show the gaps on the lines of a pull request | `--report github:-` (the action does this) | [reports.md](reports.md#report-formats) |
| keep one comment on the pull request up to date | the action's input `pull-request-comment` | [ci.md](ci.md#a-comment-on-the-pull-request) |
| check a pull request that changes only tests | the action's input `test-only-pull-requests: compare` (experimental) | [ci.md](ci.md#pull-requests-that-change-only-tests) |
| run the whole repository at night | `--profile nightly`, `--time-limit 3h`, `--max-mutants 500` | [ci.md](ci.md#keeping-a-run-inside-a-time-budget) |
| split a long run across the jobs of a matrix | `--shard 1/4` in each job, then `xcmutate merge` | [ci.md](ci.md#splitting-a-run-across-machines) |

## Large apps

| I want to… | Use | Details |
|---|---|---|
| check pull requests of an app whose tests take minutes | `--since origin/main --select-tests reach --shared-process` | [ci.md](ci.md#a-large-app) |
| run only the suites that ran the changed files in last night's run | `--select-tests reach --write-impact-map impact.json` at night, `--select-tests impact --impact-map impact.json` on the pull request | [usage.md](usage.md#choosing-the-tests-from-an-earlier-run---select-tests-impact) |
| put the simulator back instead of running the tests without mutants after each detection | `--confirm-kills restore` | [usage.md](usage.md#failures-caused-by-state-left-behind) |
| know what a run of a large app costs | | [speed.md](speed.md#a-large-production-app) |

## Swift packages and Linux

| I want to… | Use | Details |
|---|---|---|
| run a package's tests with `swift test` | `--runner swiftpm` | [usage.md](usage.md#running-the-tests-with-swift-test) |
| mutate one package of a repository that has several | `--package Shop` | [usage.md](usage.md#options) |
| run on Linux | `--runner swiftpm`, with the tool built from source or from the Linux archive | [install.md](install.md#on-linux) |
| run on a Linux runner of GitHub Actions | the action with `package`, without `scheme` and `destination` | [ci.md](ci.md#on-linux) |

## Coding agents

| I want to… | Use | Details |
|---|---|---|
| let a coding agent close the gaps | `xcmutate agent-guide` | [agent-integration.md](agent-integration.md#1-any-agent-a-prompt-and-xcmutate-agent-guide) |
| let the agent find the guide without a prompt | `xcmutate agent-guide --install` | [agent-integration.md](agent-integration.md#2-without-the-prompt-xcmutate-agent-guide---install) |
| give an agent a report it can parse | `--reporter agent` | [agent-integration.md](agent-integration.md#3-the-agent-report) |
| review the gaps of a CI run with an agent | `agent.json` in the action's artifact | [agent-integration.md](agent-integration.md#a-run-in-ci) |
