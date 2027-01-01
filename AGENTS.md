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
  checks every push for this, and CI's job `repository-checks` checks the commits of every pull request the same
  way (without the list of private terms, which stays outside the repository).
- **Commits** are made with your own GitHub account's name and address (if you do not want to publish an address,
  GitHub gives you a noreply one under Settings → Emails). Never commit under someone else's name.
  Messages in English, imperative mood, one logical change per commit.
- **No force push** to `main`. Work on a branch and open a pull request: other worktrees and pull requests are based
  on `main`, and the release checks the commits that reached it through pull requests.
- **Do not grow the default DerivedData** (`~/Library/Developer/Xcode/DerivedData`): every `xcodebuild` gets an explicit
  `-derivedDataPath` under the work directory or `.build/` (the scripts do this). The default one is shared with every
  other project on the Mac, and builds of several sessions there interfere.
- **Simulators**: use your own, from `scripts/temp-simulator.sh`: `create` and `delete`, or, when its pool is on,
  `get --pid $$`, the check and `put` in one command ([CONTRIBUTING.md](CONTRIBUTING.md#the-full-check)). Unless you
  are asked to, never boot, shut down or delete a simulator you did not create: another session's check may be
  running on it.
- `brew install`, `brew tap` and `sudo` only when the user asks for them: they change the Mac for everyone on it.
- `ToolInfo.version` (`Sources/MutatorRunner/ToolInfo.swift`) changes only in a release, and `CHANGELOG.md` is not
  edited: a change a user can notice adds `changelog.d/<issue number>.md` ([changelog.d/README.md](changelog.d/README.md)).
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
- In Claude Code, `.claude/settings.json` runs `scripts/agent-stop-check.sh` when a turn ends. In each worktree in
  which the session or its subagents edited a file, it repeats the pre-push searches on the commits and the
  uncommitted changes since `origin/main`, and compares the generated texts, the table of checks and `changelog.d/`
  when the branch changed them, in about a second. A session that only reads another one's worktree is not stopped.
  When it reports a problem, fix it, or say which one cannot be fixed now and why; it blocks at most twice for the
  same problems. CI's job `repository-checks` runs the same checks on the pull request, for sessions where the hook
  does not run. To run them by hand, for example before a push, run `scripts/agent-stop-check.sh < /dev/null` in the
  worktree: it checks the worktree of the current directory. Without `--hook` (which the hook passes), a standard input
  that does not close is given up after 5 seconds.
- A review follows [REVIEW.md](REVIEW.md). When a change touches a file that decides whether a change passes (an
  expected result of a fixture, a check script, a workflow, an assertion of a unit test; `scripts/changed-gates.py`
  lists them), the pull request says why.
- One change from its worktree to the merge: the steps and their rules are in
  [CONTRIBUTING.md, "From a branch to `main`"](CONTRIBUTING.md#from-a-branch-to-main), and
  [.claude/skills/change-to-main/SKILL.md](.claude/skills/change-to-main/SKILL.md) gives them as commands. Which checks
  a change needs: `scripts/checks-for-change.py`, from the table
  ["What to run for which change"](CONTRIBUTING.md#what-to-run-for-which-change).

Often used, with their times on an idle Mac (a loaded one takes several times longer):

```bash
scripts/verify-regressions.sh <fixture>       # one fixture of Fixtures/Regression
scripts/verify-action.sh                      # 2 to 5 minutes, macOS: the GitHub Action's steps outside GitHub
scripts/verify-action-compare.sh              # 4 to 8 minutes, macOS: the action's test-only-pull-requests: compare
scripts/run-checks.py self-mutation           # up to an hour, macOS: the tool on the lines the branch changed in Sources/
                                              # (a survivor explained in the description counts only for this local run)
scripts/verify-init.sh                        # about 4 minutes: xcmutate init
scripts/verify-test-scope.sh                  # about 4 minutes
scripts/verify-retry-unresolved.sh            # 2 to 4 minutes: run --retry-unresolved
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

- Each change has its own worktree and branch from `origin/main`; nobody switches branches in a shared clone.
- A long check run locally (a fixture, the units, Muter, the regressions, self-mutation, `init`, `--time-limit`) holds a slot of
  `scripts/heavy-slot.py`, taken in the shell that runs it, one slot at a time with the checks one after another
  inside it ([CONTRIBUTING.md](CONTRIBUTING.md#what-to-run-for-which-change)). Do not write your own loop around
  `mkdir` for this. When the Mac is loaded, run the checks with `checks.yml` on GitHub; do not write a temporary
  workflow for them.
- Merge with `scripts/merge-when-ready.py <number> --head <SHA>` in the background, not with a loop of your own.
  `--head` is the full SHA of the pushed commit that the checks were run on; the script merges only that commit and
  stops when the pull request's head is another one. It waits only for the required checks: when
  `scripts/checks-for-change.py` lists `regressions`, they must have passed before it is started
  ([CONTRIBUTING.md](CONTRIBUTING.md#from-a-branch-to-main), steps 5 and 6). `scripts/verify-pr.py <number> --head
  <SHA> --plan`, run from a checkout of `origin/main`, lists before that the checks the change needs and the evidence
  still missing for that commit; it only reads. With `--run --checkout <clean worktree at SHA>` instead of `--plan`,
  it runs the missing ones there in one slot and plans again; it never merges.
- When several pull requests wait for the long checks, `scripts/merge-batch.py add <number> --head <SHA>` queues one
  for a batch that one `scripts/merge-batch.py run` checks once and then merges pull request by pull request
  ([CONTRIBUTING.md](CONTRIBUTING.md#from-a-branch-to-main), step 7). Do not start a second `run`.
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
[docs/development/releasing.md](docs/development/releasing.md),
[docs/development/regression-order.md](docs/development/regression-order.md) and
[docs/development/regression-batches.md](docs/development/regression-batches.md).
