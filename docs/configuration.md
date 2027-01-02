# Configuration

Three things shape what is mutated: a config file, the rules that select files, and comments in the source. A fourth file records accepted mutants.

## xcmutate.yml

`run`, `list`, `show`, `apply` and `instrument` read `xcmutate.yml` from `--root`, and `test-scope` reads its `exclude` patterns. For all of them the default root is the git top-level directory of the current directory (outside a git repository, the current directory). `--config <path>` names another file. The file is meant to be committed. Every key is optional.

```yaml
# Calls that tests do not and should not assert
aridCalls: [Analytics, CrashReporter, sendEvent]
disabledOperators: [normalization-removal]
enabledOperators: [arithmetic]
maxSwitchesPerExpression: 12
exclude:
  - "Sources/Generated/**"
  - fastlane
  - "!Sources/Generated/Handwritten.swift"   # written by hand
excludeDeclarations: ["*ForTesting", "*ForPreview"]
```

Quote a pattern that starts with `*`, `!`, `&` or another character that YAML reads as syntax.

| Key | Meaning |
|-----|---------|
| `aridCalls` | Calls to leave alone. A call matches when the text of the called expression equals a pattern, starts with `<pattern>.` or `<pattern>(`, or its last name (method or function name) equals the pattern. A matching call is not removed as a statement and nothing inside its arguments is mutated. Use it for calls that tests do not and should not assert, such as analytics and crash reporting. Default: empty. The built-in list (`print`, `debugPrint`, `dump`, `NSLog`, `os_log`, `assert`, `assertionFailure`, `precondition`, `preconditionFailure`, `fatalError`, and the logging methods of `Logger`-like types) always applies |
| `disabledOperators` | Operators not to use. Names are in [operators.md](operators.md) |
| `enabledOperators` | Operators that are off by default and should be used |
| `maxSwitchesPerExpression` | How many mutants one expression may carry. Default 12 |
| `exclude` | File patterns to exclude; see below |
| `excludeDeclarations` | Names of declarations whose bodies are not mutated. A pattern is compared with the name (without the parameter list) of every declaration that encloses a candidate: the function, the property, the type. `*` stands for any text; without `*` the whole name must be equal. Candidates left out are listed as ignored with the reason `excluded-declaration`. Default: empty; see below |

- `run` and `profiles` hold options of `run` ([usage.md](usage.md#run-options-in-the-config-file-run-and-profiles)); `xcmutate init` writes them.
- Explanations go into comments (`# …`).
- Values are read with the types of JSON (YAML 1.2): only `true` and `false` are booleans, only decimal numbers are numbers, and anything else without quotes is a string (`yes`, `no`, `on`, `off` and `08` among them). A key that is there twice, a merge key (`<<`), a number out of range and a tag other than the standard ones stop the tool. An alias (`*name`) stands for the value of its anchor.
- An unknown key is not ignored silently: it raises a warning on stderr and in the report (`warnings`, kind `config`), with a link to this page. A typo should not quietly do nothing.
- A file that is not valid YAML, or a value of the wrong type, stops the tool with a message naming the file and the key.
- The file may also be named `xcmutate.yaml`. `xcmutate.config.json`, the JSON file of versions up to 0.14, is still read, with the same keys; there, keys that start with `_` are explanations and are not read. When more than one of these files is at the root, the tool stops (exit code 64) and names them. `xcmutate init --force` moves the settings of the JSON file into the YAML file and removes it ([usage.md](usage.md#init)). A path given with `--config` is read as JSON when it ends in `.json`, as YAML otherwise.
- The command-line options `--arid`, `--disable-operator`, `--enable-operator` and `--exclude` add to the file's values.

Code that exists for the tests (`excludeDeclarations`). Product code often carries helpers that only the tests call, usually inside `#if DEBUG`: `resetForTesting()`, `_setClockForTesting(_:)`, `makeStubForPreview()`. Tests call them to prepare a state, not to check it. Their mutants are reached and then survive, or change nothing that a test looks at, so they add noise to a report.

Such helpers are not excluded by default, for two reasons. Which names mean "only for the tests" is a convention of each project (`reset…` is also the name of real features). And `#if DEBUG` alone says nothing: debug-only *behavior* deserves tests like any other. Name your convention once:

```yaml
excludeDeclarations: ["*ForTesting", "*ForTests", "*ForPreview"]
```

A pattern can also name a type (`"DebugMenu*"`): everything declared inside it is left out. To leave out a single declaration without a naming convention, put `// xcmutate:disable` … `// xcmutate:enable` around it.

## Which files are mutated

When files are given as arguments, exactly those are mutated and the rules below are not used.

Otherwise the candidates are the Swift files that git tracks, plus untracked files that are not ignored, minus:

| Reason (as shown in the report's `excluded`) | Files |
|----------------------------------------------|-------|
| `test-code` | Files that import a test framework: `import XCTest`, `Testing`, `Quick`, `Nimble`, or any `@testable import`. Import declarations count, not text: product code that holds the text of a test file in a string is not test code |
| `test-directory` | Files in a directory named like a test target (`Tests`, `…Tests`) that contains at least one `test-code` file: mocks and helpers |
| `generated-code` | Files whose first 15 lines have a comment marking generated code: `DO NOT EDIT`, `@generated`, `Generated by`, `Generated using`, `Code generated`, `auto-generated`, `autogenerated`, `automatically generated` (case-insensitive) |
| `package-manifest` | `Package.swift` |
| `build-or-dependency-directory` | Anything under `.build`, `DerivedData`, `.swiftpm`, `Pods`, `Carthage` |
| `fixtures-directory` | Anything under `Fixtures` |
| `config-exclude` | Matches of `exclude` in the config file or of `--exclude` |

- Names alone exclude nothing. `ABTest.swift`, or product code in a directory called `SplitTests/` that holds no tests, is mutated.
- `swiftlint:disable all` alone does not mark a file as generated; hand-written files carry it too.
- Nothing is dropped silently. The report's `excluded` lists a count per reason and the files. Test files in a directory named like a test target are counted and not listed one by one; a `test-code` file anywhere else is listed and named in a warning (`excludedTestCode`), because it may be product code. With `--since`, only files in the diff are listed, and a changed file that was excluded and is listed raises the warning `excludedChangedFile`.
- `--since` reads git's diff, whatever your git settings. `diff.mnemonicPrefix`, `diff.noprefix`, `diff.interHunkContext` (which would join nearby changes together with the unchanged lines between them), `core.quotePath` (paths with non-ASCII characters), external diff drivers and `*.swift -diff` in `.gitattributes` do not change what is selected, and a file whose name git quotes (a tab, a double quote, non-ASCII characters) or follows with a tab (a space) is found under its own path. A file whose changes git hides (`git update-index --assume-unchanged` / `--skip-worktree`) counts as changed in every line when its text differs from the base, with the warning `sinceWholeFile`, because the work copy holds the changed text. When Swift files changed and none is mutated, a warning says which and why (`sinceNothingMutated`). When the base and HEAD have no common commit in the clone (a shallow clone), the diff is taken against the base itself, which also holds what changed on the base after the branch left it, and the warning `sinceNoMergeBase` says so: fetch the history (`fetch-depth: 0` with actions/checkout).
- `exclude` patterns use gitignore syntax: `*` and `?` do not cross `/`, `**` does; a pattern without `/` matches a name at any depth; a pattern that matches a directory covers everything below it. Patterns are applied in order after the default rules and the last match wins. A leading `!` re-includes a file, including one that a default rule excluded.

## Disable comments

| Comment | Scope |
|---------|-------|
| `// xcmutate:disable-next-line [operators…]` | The next line |
| `// xcmutate:disable-line [operators…]` | The same line |
| `// xcmutate:disable [operators…]` … `// xcmutate:enable [operators…]` | The lines in between, both ends included |

- `xcmutate:` must start the comment: right after `//`, `///`, `/*` or `/**`, or at the start of a line inside a block comment. After another tool's directive, start a new comment: `// swiftlint:disable:this force_cast // xcmutate:disable-line`. A directive elsewhere in a comment, inside a sentence included (`// TODO xcmutate:disable-line`), disables nothing and is reported as a warning.
- Text that quotes the tool is not a directive and is not warned about: `xcmutate:` inside a code span (``/// prints `xcmutate: stopped: …` ``) or between quotation marks `"` in the comment, or right after `'`, `“` or `‘`, and `xcmutate:` followed by a space and something other than a directive, anywhere in a comment (the tool's output, `xcmutate: stopped: [build] …`, in a sentence or in a code block). A misspelled directive with no space, such as `// xcmutate:disabel`, is reported as a warning.
- With operator names (separated by spaces or commas) only those operators are disabled; without names, all are.
- A reason goes after ` -- `: `// xcmutate:disable-next-line boundary -- the boundary is covered by an integration test`.
- An unknown operator name is a warning and that directive disables nothing. With a typo such as `boundry`, hiding nothing and warning is the visible failure; hiding everything would not be. The warning appears on stderr and in the report (`warnings`, kind `disableComment`).
- The line that counts is the first line of the part that is rewritten. For `empty-body` that is the line of the function's `{`.
- Disabled candidates are listed as ignored with the reason `disabled-by-comment`.

## xcmutate.accepted.json

Written by `xcmutate accept` and read by `run` from `--root` (or `--accepted <path>`). It lists mutants accepted as equivalent, each with its stable key, the reason, the location and the date, and records the scheme of the keys (`keyVersion`, currently 2). Commit it and review changes to it like code. See [usage.md](usage.md#accept).

## The work directory

`run` keeps everything it produces outside your repository, in `--work-dir`. The default is `~/Library/Caches/xcmutate/<hash>.noindex` (the `.noindex` suffix keeps Spotlight away), one per repository and root. The hash is made from the git directory that all worktrees of the repository share (`git rev-parse --git-common-dir`) and the path of `--root` inside its worktree, so every worktree of a repository uses the same directory, and a run in one worktree builds on the DerivedData that a run in another left behind. For a root outside git, the hash is made from the path of the root.

- A run takes the first of the repository's directories (`<hash>.noindex`, then `<hash>-2.noindex`, `-3`, and so on up to 8) that no other run holds and that does not hold an unfinished run of another `--root`, and says why when it skips one. A run of another worktree that was interrupted therefore keeps its directory, and `--resume` there can still continue it. A run of the same `--root` starts anew: it replaces its own unfinished run in the directory it takes, and, when it starts its own journal (once its options are checked and its mutants are made, before the build), gives up (removes the journal of) unfinished runs of its `--root` in the other directories, with a note; a run that stops before that leaves them as they are. They are given up so that they do not keep those directories from other worktrees. Only when all 8 directories are in use or hold such runs does a run take the one whose unfinished run started first; that run can then no longer be continued, and the run says so. A directory kept this way is removed like any other once it has not been used for the number of days below.
- Versions up to 0.15 made a directory per path of the root. When the shared directory does not exist yet, the first run moves the directory of its root there and says so. Its Swift packages are reused; most of the build is made again, because the path of the work copy changes. The directories of other worktrees are left as they are and removed once they have not been used for the number of days below.
- At its start, `run` removes the default directories that no run has used for more than 14 days, and prints one line for each, with its root and size. `--clean-unused-after <days>` (`cleanUnusedAfter` under `run`) changes the number of days, and `0` turns the removal off. Only directories directly under `~/Library/Caches/xcmutate` that have a default name, the marker file and a time of last use are removed; never one that a run holds, nor the one that this run uses. A `--work-dir` outside that directory is never removed automatically. The time of last use is the start of the last run in the directory. A directory is removed under its lock and first renamed, in one step, to `.xcmutate-trash-<UUID>` next to it, then deleted, so that a run starting meanwhile makes a new directory instead of losing its files to the removal; `clean` does the same. What a removal that was stopped leaves under `~/Library/Caches/xcmutate` is deleted by the next run or `clean`; what `clean --work-dir` leaves next to a directory of your own is deleted by the next `clean --work-dir` of a directory there.
- At its end, also when it stops with an error, `run` prints the path and the size of its work directory and the `clean` command that removes it. The size is measured with `du` for at most 5 seconds (`size unknown` otherwise), and not after Ctrl-C.

| Path | Content |
|------|---------|
| `src/` | The work copy |
| `DerivedData/` | Build products (and `SourcePackages`) |
| `TestDerivedData/`, `TestDerivedData-w<n>/` | What `test-without-building` writes besides the result bundles, one per worker: logs, and the coverage data of the last test run when the scheme gathers coverage. Each run writes over it |
| `journal/observations.jsonl` | One line per finished mutant, used by `--resume` |
| `report/` | Default location of the reports that `--reporter` writes to a file (`json`, `markdown`, `html`, `stryker`, `comment`, `sarif`, `codequality`) |
| logs and result bundles | Build and test logs (`logs-previous/` holds those of the run before); per-mutant `.xcresult` bundles are removed unless `--keep-results` is given |
| `reuse/killed.json` | The results that `--reuse` takes over |
| `xcmutate-workdir.json` | Marker: tool, version, the root of the last run, its repository, and the time of last use |
| `xcmutate.lock` | Held by the run that uses the directory |

What one run leaves for the next is used only when it belongs to the same sources, so a directory shared by worktrees on different branches cannot carry a result from one branch to another:

- `src/` is copied anew by every run, and the build is made from it. The untracked files that the run writes in the tree (the reports, `--history`, `--progress-file`, `--write-impact-map`) are not copied, as `--resume` and `--reuse` do not compare them.
- `--resume` looks in the repository's directories (and in the directory that versions up to 0.15 made for the root) for the journal of the latest run with the same `--root`, and continues it there when that run did not finish (when it finished, there is nothing to continue and the run says so): a run of the same `--root`, the same repository state and the same options (the journal records them). When no directory holds a journal of that `--root`, it stops and names the directories it looked in; when a running process holds the directory, it stops and names the process.
- `--reuse` takes over a Killed only while every file of the repository outside the tests, the shared test files and the test that killed the mutant are byte for byte the same ([usage.md](usage.md#reusing-results)). A run in a worktree whose product code differs keeps nothing of the stored results and replaces them, so runs that alternate between two branches each run their mutants again. Give one of them its own `--work-dir` to keep both.
- `logs-previous/` and the reports under `report/` are those of the last run in the directory, which may have been made in another worktree.

`run` deletes `src/`, `logs/`, `results/` and `traces/` at its start. It therefore refuses, before deleting anything (exit code 2), a `--work-dir` that

- exists, is not empty and was not made by the tool (no marker file, and not under `~/Library/Caches/xcmutate`);
- is `--root`, the repository that holds it, or a directory above them; the home directory or a directory above it; or `/`;
- is inside the tree that is copied without being ignored by git (the copy would contain the work directory). A directory under `.build/` is fine;
- is inside the tree that is copied and holds a file that git tracks (`git ls-files` names one), even one that the tool made: the copy leaves the work directory out, so that file would be missing from it. When git cannot list what it tracks there, the directory is refused too, with git's message.

The work copy, the state that `--resume` compares and the files that `--reuse` compares all leave the work directory out, on whole path components: with `--work-dir .build/work`, `.build/work2` and `.build/workspace` are still copied. They also leave out the files that git does not track inside any directory that holds the tool's marker file: the work directories of other runs and of `init`. The files that a run selects without file arguments, the untracked files that `--since` counts as changed and the files that `init` samples leave those out too. The paths are taken relative to the tree that is copied, so this also holds with a `--root` below the top of the repository.

Two runs cannot use one work directory at the same time. With a `--work-dir`, the second stops with exit code 2 and names the first; with the default, it takes another directory (above). Remove work directories with `xcmutate clean` ([usage.md](usage.md#clean)).

## Environment variables

| Variable | Set by | Read by |
|----------|--------|---------|
| `XCMUTATE_ACTIVE` | `run`, as `TEST_RUNNER_XCMUTATE_ACTIVE_<token>` in the environment of `xcodebuild`, which strips the prefix | The embedded helper: the id of the mutant to switch on |
| `XCMUTATE_TRACE` | `run` | The helper: the file to append reach and activation records to |
| `XCMUTATE_TRACE_TESTS` | `run`, during the baseline of `--select-tests reach` | The helper: record reach per test |
| `XCMUTATE_ORIGINAL_ROOT` | `run` (also the trials of `init`) | Your `--prepare` command: the original `--root` |
| `XCODEGEN` | you | The repository's own `scripts/*.sh` only: path of the `xcodegen` executable |

You normally set none of the first three yourself; they matter when you drive an instrumented build by hand ([how-it-works.md](how-it-works.md)).

**The token.** In a build made by `run`, the names of the first three (and of `XCMUTATE_SHARED`, used by `--shared-process`) end in a token that is derived from the work directory: `XCMUTATE_ACTIVE_1K2J3H…`. A test process hands its environment to the processes it starts. A child built from the same embedding (your product's own executable, started by a test) reads the same names and has the same mutant on, as it must. A child that holds another embedding (a program that a test instruments and compiles itself, another checkout's build) reads other names and is not affected: without the token, the mutant with the same number would be switched on in it. Files written by `instrument` use the plain names.
