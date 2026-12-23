# AGENTS.md

Instructions for coding agents (and people) who work on xcmutate, a mutation testing tool for Swift and Xcode projects.
[CONTRIBUTING.md](CONTRIBUTING.md) is the reference for checks, fixtures and pull requests; this file adds what an
agent needs to work in this repository without asking. Claude Code reads it through `CLAUDE.md`.

Development happens here, in public: a branch, a pull request, CI, then a merge into `main`. AI tools help with the
development, and that may be said.

## Rules

- **Nothing private goes into the repository.** No names of companies or of their apps, repositories, schemes,
  targets, simulators or tickets, no local absolute paths, no e-mail addresses, in code, tests, fixtures, documents or
  commit messages. A problem found in a private project is reproduced with a fixture of this repository and described
  by its shape ("a large UIKit app with about 1,200 tests"). The `pre-push` hook ([below](#before-the-first-push))
  checks every push for this.
- **Commits** are made with your own GitHub account's name and address (if you do not want to publish an address,
  GitHub gives you a noreply one under Settings → Emails). Never commit under someone else's name.
  Messages in English, imperative mood, one logical change per commit.
- **No force push** to `main`. Work on a branch and open a pull request.
- **Do not grow the default DerivedData** (`~/Library/Developer/Xcode/DerivedData`): every `xcodebuild` gets an explicit
  `-derivedDataPath` under the work directory or `.build/` (the scripts do this).
- **Simulators**: create the ones you need with `scripts/temp-simulator.sh create` (it grants the fixture app's
  permissions and boots it), and delete them when done (`scripts/temp-simulator.sh delete <UDID>`). When the pool of
  booted simulators is on (`scripts/temp-simulator.sh pool`), borrow one with `get --pid $$`, run the check and give
  it back with `put <UDID>`, all in one command: the simulator is lent only while that shell runs
  ([CONTRIBUTING.md](CONTRIBUTING.md#the-full-check)). Unless you are
  asked to, never boot, shut down or delete a simulator you did not create.
- `brew install`, `brew tap` and `sudo` only when the user asks for them.
- `ToolInfo.version` (`Sources/MutatorRunner/ToolInfo.swift`) changes only in a release. Work that is not released yet
  gets one file per pull request for anything a user can notice, `changelog.d/<issue number>.md`, with its entry
  under its heading (`### Fixed` …; [changelog.d/README.md](changelog.d/README.md)). Do not edit `CHANGELOG.md`: CI
  fails on a new line in its `## [Unreleased]` section. The release pull request collects the files into
  `## [<version>] - <date>` with `scripts/collect-changelog.py`.
- **English documents** state facts with their conditions and avoid sales language, superlatives and filler (the tone
  of the existing `docs/`). Messages printed by the tool are in English. `README.ja.md` mirrors `README.md` section by
  section.
- **Verdicts need evidence.** A change must not report a mutant as Killed or Survived without what
  [docs/verification.md](docs/verification.md#what-each-verdict-needs) requires; when something cannot be observed,
  the tool says so instead of guessing.

## Setting up a clone

```bash
gh repo clone RyoHirota68/xcmutate && cd xcmutate   # or a fork of it
git config core.hooksPath scripts/git-hooks          # the pre-push check
swift build && swift test
```

Tools: Xcode 27.2 for development and the fixture (Xcode 26.6 is what the release workflow on GitHub uses; check a
build with `DEVELOPER_DIR=/Applications/<Xcode 26.6>.app/Contents/Developer swift build`), an iOS 27.2 simulator
runtime, XcodeGen for `Fixtures/SampleApp`, `/usr/bin/python3`, and `gh` logged in with the scopes `repo` and
`workflow`.

### Before the first push

`scripts/git-hooks/pre-push` searches the lines that a push adds and its commit messages, and stops the push on an
unexpected match: names from a list of private terms, local paths and addresses, and secrets. Two more checks are
for those who want them: `git config xcmutate.requireNoreply true` requires a noreply address for the author and the
committer, and `git config xcmutate.noTrailers true` stops commits whose messages carry trailers (`Co-authored-by:`,
`Signed-off-by:` and the like). The list of private terms is kept outside the repository, in the
file that `XCMUTATE_PRIVATE_TERMS` names (default `~/.config/xcmutate-release/private-terms.txt`; one extended regular
expression per line, `chmod 600`). Expected matches go into `scripts/git-hooks/pre-push.allow`, one narrow regular
expression per line.

## Build and test

```bash
swift build
swift test                                   # about 2 minutes, no simulator; lines "xcmutate: state left behind: …" are expected
swift test --filter StableKeyTests           # one suite
```

- `Sources/MutatorRunner/AgentGuideText.swift` and `AgentSkillText.swift` are generated from `docs/agent-guide.md` and
  `.claude/skills/mutation-test-loop/SKILL.md`: after changing those, run `scripts/generate-agent-guide.py` (`--check`
  only compares).
- Which checks a change needs: the table "What to run for which change" in [CONTRIBUTING.md](CONTRIBUTING.md#what-to-run-for-which-change).
  `scripts/checks-for-change.py` prints them for the branch, with the reason for each; a pull request says which were
  run and quotes their result lines.
- Run the long ones on a GitHub runner rather than on a shared Mac: `gh workflow run checks.yml -f ref=<branch>
  -f checks="$(scripts/checks-for-change.py --names)"` when that list is not empty (one macOS job; the job summary
  has a line of result per check; the skill below says how to find the run and when to ask for more jobs). Do not
  write a temporary workflow for them. `scripts/run-checks.py <names>` runs the same locally.
- The checks that take hours (self-mutation, Muter, the fixture with one process per mutant, the generated programs,
  the public corpus) are not run for a pull request: the script lists them under "The release runs these", and the
  release runs them once on its commit (`--release-names`). A pull request that changes one of their scripts or
  fixtures runs that one.
- The whole procedure for one change, in order: [.claude/skills/change-to-main/SKILL.md](.claude/skills/change-to-main/SKILL.md).

Often used, with their times on an idle Mac (a loaded one takes several times longer):

```bash
scripts/verify-regressions.sh <fixture>       # one fixture of Fixtures/Regression; all of them: regressions.yml on GitHub
scripts/verify-action.sh                      # 2 to 5 minutes, macOS: the GitHub Action's steps outside GitHub
scripts/verify-action-compare.sh              # 2 to 4 minutes, macOS: the action's test-only-pull-requests: compare
scripts/verify-init.sh                        # about 4 minutes: xcmutate init
scripts/verify-test-scope.sh                  # about 4 minutes
scripts/verify-time-limit.sh                  # 15 to 20 minutes
scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process   # about 10 minutes (15 to 16 on a GitHub runner); Fixtures/SampleApp, every expectation
scripts/make-release.sh                       # builds and checks the universal archive; uploads nothing
```

- The fixture and regression scripts run the tool on fixtures inside this repository, so they work only in a git clone.
- Boot the simulator before `scripts/verify-fixture.sh`; otherwise every mutant boots and shuts it down.
- Long checks are best started in the background with their output in a file; a foreground command may hit a time
  limit of the agent's shell.

## Working in parallel

Several agents or people often work on this repository on one Mac at the same time.

- Each change has its own worktree and branch from `origin/main`
  (`git worktree add -b <branch> <dir>/<branch> origin/main`); nobody switches branches in a shared clone.
- A long check run locally (a fixture, the units, Muter, the regressions, `init`, `--time-limit`) holds a slot of
  `scripts/heavy-slot.py`, taken in the shell that runs it:
  `scripts/heavy-slot.py acquire "<who and what>" && { <the checks>; scripts/heavy-slot.py release; }`.
  `acquire` waits for one of the slots (default 4, counting everyone's) and for a load average of at most 60; hold one
  slot at a time, and run several checks one after another inside it. `scripts/heavy-slot.py status` lists the
  holders. Do not write your own loop around `mkdir` for this. When the Mac is loaded, use `checks.yml` on GitHub.
- Review the whole branch locally and fix what the review finds before pushing. Push once: every push to a pull
  request cancels its running CI and starts it again.
- The regressions (`scripts/verify-regressions.sh`) are not part of CI. A pull request that changes what decides a
  verdict (`Sources/MutatorCore/`, `Sources/MutatorRunner/`, `Sources/xcmutate/`, `Fixtures/Regression/`;
  `scripts/checks-for-change.py` lists `regressions` for it) runs them on GitHub before the merge,
  `gh workflow run regressions.yml --ref <branch>`, and the run must pass (the skill below finds the run). Do not run
  all of them locally or in another workflow; run one fixture locally while working on it.
- To merge, run `scripts/merge-when-ready.py <number>` in the background instead of a loop of your own: it polls every
  five minutes, runs again a job that failed with "The job was not acquired by Runner" (it never ran: no runner was
  free), stops with the reason when a check failed or the pull request conflicts with `main`, and squash-merges when
  the required checks have passed. It never edits the pull request and never uses `--admin`.
- The required checks of `main` are `linux (swift 6.3)` and `linux (swift 6.4)`. `unit-tests` (macOS) is not required
  because macOS runners are often all busy; when a pull request is merged before it ran, the pull request quotes the
  result of `swift test` on a Mac. It must pass on the commit of a release before the tag.
- `checks.yml` runs one macOS job unless asked for more, and macOS jobs of the account run at most five at a time:
  ask for `jobs=2` or `3` only for checks that take hours.
- Stop only processes that you started (by their task or process id, or filtered by your worktree's path), never all
  processes of a script's name: other work runs the same scripts.

## How the code is organized

Three targets (`Package.swift`); dependencies: swift-syntax, swift-argument-parser, Yams.

- **`MutatorCore`** (swift-syntax only): makes mutants from the sources and embeds them.
  `MutantGenerator` and `*Operators.swift` rewrite per operator; `Instrumenter` embeds all mutants into one source as
  runtime switches (mutant schemata, `__xcmutate.isOn(<id>)`), one on at a time; `StableKey` is the key of a mutant
  (`path::declaration::operator::hash`), which accepted files, `--only` and `--baseline-report` rely on, so its shape
  must not change; `DiffFilter` (`--since`), `ExclusionRules`, `IfConfigEvaluator`, `Verification`.
- **`MutatorRunner`**: one run. `RunSession` drives it: `WorkCopy` (a copy of the files git knows; the user's tree is
  never modified) → embedding → `Xcode` (one build-for-testing) → the baseline (which switches the tests reach:
  NotReached, `TestReach`) → `MutantExecutor` per mutant → `Judgement` / `ControlLedger` → `Reporters`.
  `SharedProcess` runs many mutants in one test host (`--shared-process`); `ConfigFile` and `RunProfile` read
  `xcmutate.yml`; `ProjectSetup` is `xcmutate init`; `Journal`, `Reuse`, `TestSelector`, `SimulatorWorkers`,
  `SimulatorRestore`.
- **`xcmutate`**: the command line.
- `action.yml` and `action/*.sh`: the GitHub Action (`scripts/verify-action.sh` runs its steps outside GitHub).
- `Fixtures/`: `SampleApp` (iOS, expectations in `expected.json`), `LogicKit` (a package), `Regression/`, `GuardCases`,
  `Impact`, `muter`.

## Documents

For users: `README.md` / `README.ja.md` and `docs/` (`usage`, `configuration`, `reports`, `ci`, `speed`,
`how-it-works`, `verification`, `limitations`, `agent-guide`, `agent-integration`, `comparison`). For maintainers:
[docs/development/releasing.md](docs/development/releasing.md).
