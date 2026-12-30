# Releasing

How a version of xcmutate is published. The maintainer does this; contributors only add their entry as a file of
`changelog.d/` in their pull request ([changelog.d/README.md](../../changelog.d/README.md)).

A release is a version tag `v<x.y.z>` on `main`. The tag starts the `Release` workflow
(`.github/workflows/release.yml`), which checks that the tag is the version of the sources, runs the unit tests, builds
the universal archive with `scripts/make-release.sh`, and attaches nine files to a GitHub release:
`xcmutate-<version>-macos-universal.tar.gz`, `xcmutate-<version>-linux-x86_64-swift6.3.tar.gz`,
`xcmutate-<version>-linux-x86_64-swift6.4.tar.gz`, `xcmutate-<version>-linux-x86_64.tar.gz` (the same as the one for
6.3, under the name of 0.20.0), their `.sha256` files and the Homebrew formula `xcmutate.rb`. It takes about 15 to 20
minutes.

Before it creates the release, the job `attest` attests the build provenance of the four archives with
`actions/attest` (signed by the run, bound to each file's digest, naming the tag as the source ref) and checks each
with `gh attestation verify`, as a user would ([install.md](../install.md#where-an-archive-was-built)). It is the only
job that can sign; the jobs that run the unit tests and build the archives cannot. It also checks that a
changed archive is refused. A release must therefore run on its tag: a run started by hand is started on the tag
(`gh workflow run release.yml --ref v<version>`), and a run on another ref stops. Every job checks out the commit
that the provenance names, and a release is built on GitHub-hosted runners only: the input `runner` and `CI_RUNNER`
can name a self-hosted runner for a dry run. A dry run attests its own files too,
to check the job; they name a branch, and the job checks that they do not pass as the files of the release.

Before that, three build jobs start together on the commit of the run. The job `build`, on macOS, checks the tag and
the runner as above, runs the unit tests, and builds and checks the universal archive and the formula with
`scripts/make-release.sh`. The job `linux-archive` builds one Linux archive per toolchain with
`scripts/make-linux-release.sh`, in the `swift:6.3` and in the `swift:6.4` container. Each installs its archive with the action's install step (which
must choose the archive of its toolchain and key its cache by the toolchain) and runs the action's run step with it on the package Shop of
[example 8](../examples.md) (a checkout pinned by commit): Killed 1 and Survived 1, or the release is not published.
`ci.yml` runs the same Linux jobs on every pull request, without uploading anything. The script runs only on Linux
x86_64. A failed Linux job does not stop the macOS one, which then runs to its end for nothing.

When all three have passed, the job `assemble` (`scripts/assemble-release.py`, with permission only to read) gathers
their artifacts and checks them before anything is signed: each artifact must hold exactly its files (the macOS
archive, its `.sha256` file and the formula; the archives for 6.3 with and without the toolchain in their names; the
archive for 6.4; each with its `.sha256` file), with no file missing, none extra and none in two artifacts. Every
`.sha256` file must name its archive and match it, every archive must read to the end as a gzip tar and hold
`xcmutate`, `LICENSE` and `THIRD_PARTY_NOTICES.md` in its own directory, the archive without a toolchain must hold
the same executable as the one for 6.3, and `xcmutate.rb` must be what `scripts/make-formula.sh` writes for the
macOS archive. Anything else stops the run before `attest`. `scripts/verify-assemble-release.py` runs the script on
missing, extra, conflicting and damaged files (CI runs it on every pull request).

The job `publish` (`scripts/publish-release.py`) uploads the nine files to a draft release of the tag and publishes
the draft only when it holds exactly those files, each with the digest of the file that the run built, and when the
built files pass the checks below that need no published release (the `.sha256` files, the formula and `gh attestation
verify`): a release with immutable releases enabled cannot be changed once it is published, so it must not be
published without its files. It never creates the tag (the tag must be on GitHub, on the commit of the run) and never
changes a published release.
What a run finds decides what it does:

- no release of the tag: it creates the draft, uploads the files, checks them and publishes it;
- a draft (a run that stopped before publishing): it replaces the files that differ, removes those that are not the
  release's, checks them and publishes it;
- a published release with all nine files (a run that failed later, at the tap): it uploads nothing and goes on;
- a published release without all of them: it stops. Make the next patch version.

Then it downloads the files of the published release and checks them as a user would: the `.sha256` files, the SHA-256
of the macOS archive in the formula, `gh attestation verify` for the tag on each archive (and a changed copy must
fail), and, when the release is immutable, `gh release verify` and `gh release verify-asset` on each archive (and a
changed copy must fail; it waits up to a minute for GitHub's release attestation). When the release is not immutable,
it warns. The tap gets the formula of the published release. A dry run does not reach this job;
`scripts/verify-publish-release.py` runs the script against a fake `gh` (CI runs it on every pull request).

Immutable releases are a setting of the repository (Settings → General → Releases, "Enable release immutability"). It
applies to releases published after it is enabled; a release published before keeps what it was.

A dry run builds and checks every archive of a branch without a tag and without creating a release:
`gh workflow run release.yml --ref <branch> -f dry_run=true`. Run it after changing `release.yml` or the scripts it
calls.

## Steps

1. **A release pull request.** On a branch from `main`, with no uncommitted change in the files below:

   ```bash
   scripts/prepare-release.py --version <version> --date <date of the tag>           # preview: changes nothing
   scripts/prepare-release.py --version <version> --date <date of the tag> --write   # writes the files
   scripts/prepare-release.py --version <version> --date <date of the tag> --check   # checks the result
   ```

   The preview prints a unified diff of every file that `--write` would change, the files of `changelog.d/` that it
   would remove, the lines left for review and a draft title and body of the pull request (`--draft <file>` saves
   them); it writes nothing. It reads the current version from `ToolInfo.version` in
   `Sources/MutatorRunner/ToolInfo.swift` and changes only the places that name the version a user types or sees,
   each found by the text around it: `ToolInfo.version`, the note at the top of both READMEs, sample output in the
   READMEs and `docs/getting-started.md`, the pins of the action and the examples of the input `version` in
   `action.yml`, `docs/ci.md`, `docs/getting-started.md` and `examples/workflows/`, `VERSION=` in `docs/install.md`,
   and the release to install in `examples/ci.sh` and `examples/ci-services/`. The changelog goes through
   `scripts/collect-changelog.py` on a temporary copy: the entries of `changelog.d/`, after the items of a
   `## [Unreleased]` section if `CHANGELOG.md` still has one, go into `## [<version>] - <date>` under their headings,
   and `--write` removes the files (`scripts/collect-changelog.py` alone prints the section without changing
   anything).

   It refuses before writing anything when the version is below the current one (the same version prepares it again),
   when the tag `v<version>` exists (in the clone or on `origin`), when the date is not a date or is before that of
   the latest version in `CHANGELOG.md`, when an entry of `changelog.d/` is malformed, when a file it would change or
   remove has uncommitted changes, and when a field holds a version that is neither the current nor the new one (a
   pin that an earlier release missed: fix it by hand). A second run with the same arguments changes nothing. It
   never commits, pushes, tags, opens the pull request or publishes anything.

   What stays for a person, listed by the preview and in the draft:
   - **Historical text.** Every other line that names the current version (`CHANGELOG.md`, `changelog.d/`, `Tests/`,
     `Fixtures/` and `scripts/fixtures/` left out) is listed as `review: <path>:<line>` and not changed: a
     measurement made with an earlier version keeps its version, and so does a compatibility note ("a map of <version>
     or earlier"). Two statements of `docs/install.md` about the releases up to a version ("Releases since … also
     carry", "Releases up to … are not immutable") are listed as `kept`; when the release changes what they say,
     edit them by hand. A field that the script no longer finds in its file is listed as `missing`; a new kind of
     place that names the version is added to `FIELDS` in the script, and `scripts/verify-prepare-release.py` (below)
     then names each line that it changes and that an earlier release pull request left alone: list those lines in
     its `REPLAYS`.
   - **The changelog's wording.** Read the section and edit its wording, order and headings in `CHANGELOG.md` if
     needed: the draft shows it as collected.
   - **The pull request.** The draft follows the template, lists the files and fields changed, and leaves the checks
     of step 2 unticked until their results for the pull request's commit are there.

   `scripts/verify-prepare-release.py` replays two release pull requests that were made by hand,
   [#123](https://github.com/RyoHirota68/xcmutate/pull/123) and [#253](https://github.com/RyoHirota68/xcmutate/pull/253),
   from history (CI's job `changelog` runs it): the script changes the same lines of the same files, and what it
   leaves to a person is the two statements of `docs/install.md` in #253 and the wording and order of both changelog
   sections. A pull request merged after this one adds its file to `changelog.d/` too: step 4 collects it.
2. **Checks.** `scripts/prepare-release.py --version <version> --date <date of the tag> --check`,
   `swift build && swift test`, `scripts/verify-action.sh`,
   `scripts/verify-time-limit.sh`, `scripts/verify-fixture.sh <UDID> --select-tests reach --shared-process` on a
   simulator of your own (every expectation, N of N), and `scripts/make-release.sh`. Put the result lines in the pull
   request; merge it when CI has passed. The checks that take hours come in the next step, on the merged commit.
3. **The regressions and the checks that take hours.** On the merged `main`, before the tag:
   `gh workflow run regressions.yml --ref main`
   (`scripts/verify-regressions.sh` for each fixture on GitHub's runners, in batches; they are not part of CI). Its job
   `regressions` must pass. When a macOS job of the run got no runner, `scripts/watch-regressions.py <run id> --head <candidate SHA>
   --retry-unassigned`, from a clone of `main`, runs its failed jobs again, and stops at anything else or when `main`
   moved ([CONTRIBUTING.md](../../CONTRIBUTING.md#time-on-githubs-runners)). Note the commit it checked (`gh run view <id> --json headSha`): the tag goes on that
   commit. If it fails, stop the release and find the pull request that broke it: the run's log names the fixture,
   the runs linked from the pull requests merged since the last release say which passed alone, and a run on a
   branch at an older commit of `main` narrows it down. Merge the fix into `main` (its entry goes straight into the
   new version's section of `CHANGELOG.md`, not into `changelog.d/`) and run this step again.

   **The checks that take hours**, on the same commit, which pull requests do not run
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#before-a-release)): the Muter fixtures both ways, the fixture with one process per mutant and with `--shared-process` with their
   reports compared, the generated programs and the public corpus:

   ```bash
   gh workflow run checks.yml -f ref=<the commit> -f base=v<previous version> -f jobs=auto \
     -f checks="$(scripts/checks-for-change.py --release-names)"
   ```

   (or `scripts/run-checks.py --base v<previous version> $(scripts/checks-for-change.py --release-names)` on a Mac
   with a simulator runtime). `jobs=auto` takes 1 to 3 jobs from the checks' estimated minutes
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#what-to-run-for-which-change)), and the plan job's log gives the estimates
   and the reason; `scripts/run-checks.py --plan auto <names>` prints the same before the dispatch. Every check of the
   job summary must pass.

   **Self-mutation of each pull request.** Self-mutation is not run on the release's whole diff: each pull request
   that changed code of a Swift file under `Sources/` ran it on its own lines before its merge
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#the-tool-on-itself)). `scripts/release-readiness.py` (below) lists every
   commit of `main` since the previous tag that changed such code, with the run that counts for it: on the head of its
   pull request, compared with the merge base of that head and `main` just before the merge (a commit pushed without
   a pull request: on that commit, compared with its parent). A job of `checks.yml` that checked out the head with
   that commit as `base` counts, and so does a line of `.build/checks/results.jsonl` given with `--local`, on a clean
   tree with the tool built from the head; a run that failed only on Survived mutants counts as passed when the
   description of the pull request explains each of them; of the local lines at one head, the newest decides. A local
   line on an earlier head of the pull request counts as one on its head when the two changed the same: the diff from
   each head's merge base with that line's base to the head, made with fixed options whatever the git config, is the
   same apart from the line numbers of its hunks and the blob ids of its `index` lines (stricter than
   `git patch-id --verbatim`: the contents of binary files and the declaration that git names in each hunk's header
   count too, so the same lines in another declaration do not match). Another head with the same diff counts as well; a commit
   pushed without a pull request is matched only on itself. That is the case when the pull request was rebased onto a
   later `main` before its merge without a change of its own lines
   ([#534](https://github.com/RyoHirota68/xcmutate/issues/534)). A resolved conflict, a changed line or a changed line
   of context gives another diff, and that line does not count. It never replaces a run on the head and decides only
   when it is newer than every other pass or failure of the row (on the head, local or on GitHub, or of its batch); of the matching lines the newest decides, and the description explains its survivors in
   the same way. Such a run had the tests of `main` at its own merge base, so the commits of
   `main` after that one, which its head did not have, count as later commits below. When `main` changed code between
   the two merge bases (the files of (2) below), the run does not count: that code is the tool that makes and judges
   the mutants of the pull request's lines, so the merged head may have mutants that the run did not make, or tests
   that no longer detect what it detected. A pass of such a run leaves the row incomplete, and a failure of it still
   fails the row ([#557](https://github.com/RyoHirota68/xcmutate/issues/557)). It counts again when
   `scripts/self-mutation.sh --plan`, run at the merged head on a clean tree (given nothing, or `--since` the merged
   head's merge base), shows that the merged head makes the same mutants
   ([#558](https://github.com/RyoHirota68/xcmutate/issues/558)). A head merged before #558 has a script without
   `--plan`: there run the script of a newer checkout with `SELF_MUTATION_TREE=<a clean worktree at the merged head>`,
   which plans in that worktree after checking that its own script gives the run the same options. `--plan` builds the
   tool from the head (the HEAD and the state of the tree are taken before the build and checked after it) and runs
   `xcmutate plan` with the options of the run, which takes the steps of `run` up to the list of mutants without a
   build of the package or a test, and appends the keys of the mutants to `plans.jsonl` next to `selection.json`; give
   that folder with `--self-mutation-dir`. Every key that the run's line names as detected (Killed, Crash or Timeout) or
   Survived must be one of the plan's ([#586](https://github.com/RyoHirota68/xcmutate/issues/586)), and the record must
   name as many of them as its line counts: then those keys and the plan's other keys add up to the plan's keys, and a
   run with a key that the plan does not make does not count. Every mutant that the run detected, and every other mutant
   of the plan (one that the run did not reach, did not compile, or did not make), runs again at the candidate as below,
   whether a test changed or not: the code that its tests run changed; one of those that Survives there fails the row. A
   mutant that the run did not detect or reach may end there as NotReached or CompileError, as at the head itself,
   where self-mutation passes with them; one that the run detected must be detected again. A Survived mutant of the run
   needs a test or a reason in the description, as on the head itself. A run whose line says that no line of the pull
   request has a mutant counts with a plan that ends with `noCandidates` (no keys), and nothing runs again then
   ([#577](https://github.com/RyoHirota68/xcmutate/issues/577)), or with a plan that has mutants, which run again
   ([#586](https://github.com/RyoHirota68/xcmutate/issues/586)). When no plan counts the run, the row says why: no
   usable plan, two plans that disagree, a run whose keys are not known (a record before #435 names no detected mutant,
   and no report of the run was kept), or a key of the run that the plan does not make. Its scripts, too, must fail
   self-mutation on a Survived mutant (#226). When the merged head is not in
   the clone, the row says so (`git fetch origin pull/<number>/head`). A run of `checks.yml` counts only on the head
   itself. A pull request that changes only tests gets no row, and no pull request's run mutates the lines of earlier
   ones again.
   A whole run on an earlier head A also counts with runs of `--only` for its survivors, when all of these hold
   ([#542](https://github.com/RyoHirota68/xcmutate/issues/542)); if one is missing, the row has no evidence from it.
   (1) A local line records the whole run on A, a head of the pull request (a commit that the merged head has, or one
   that `main` does not have, as before a rebase), over the pull request's diff at A (compared with A's merge base with
   `main` before the merge), on a clean tree, with the tool built from A, whose scripts fail on survivors. The run
   passed, or failed only on Survived mutants whose keys it recorded, and it recorded the tests that killed each mutant
   and, when tests changed after it, the keys of its NotReached mutants (`scripts/run-checks.py` records them from #542
   on; for an older line, the report kept next to `results.jsonl`). (2) A and the merged head hold the same
   `Sources/`, `Package.swift`, `Package.resolved`, `xcmutate.accepted.json`, config files (`xcmutate.yml`,
   `xcmutate.yaml`, `xcmutate.config.json`) and `scripts/self-mutation.sh`: the diff between them touches none of
   these and both have the same merge base, or what each one changed of them since its merge base is the same diff,
   made with the fixed options above, and `main` changed none of them between the two merge bases (after a rebase,
   the same files alone are not enough). A newest whole run whose merge base `main` changed code after leaves the row
   incomplete, as a run of the same change does ([#557](https://github.com/RyoHirota68/xcmutate/issues/557)), and
   a detection by a run of `--only` at such a head counts for nothing, while a miss there still decides as below.
   With a plan at the merged head that makes every mutant detected or Survived on A, both count, and every mutant
   detected on A or by such a run of `--only`, and every other mutant of the plan, runs again at the candidate
   ([#558](https://github.com/RyoHirota68/xcmutate/issues/558)).
   (3) Each mutant that Survived on A is detected (Killed, Crash, Timeout or Accepted) by the newest run of `--only`
   that names it, given nothing but `--only`, made after the run on A at a head B with the same code, by a test added
   after A (no function of its name in `Tests/` at A), and no run of `--only` at B, or at another head with the same
   code that has that test, or at a head that git cannot read (with any options, at any time, also cut short), left it
   undetected; or the description explains it. (4) The mutants killed on A (or detected on B) whose killing tests
   changed from A (or B) to the merged head, or in a commit of `main` after A's merge base, are run again at the
   candidate as below; so are the mutants NotReached on A when any test changed from A to the merged head, for which
   NotReached at the candidate still counts. Of the whole runs on earlier heads with that code, the newest decides,
   whatever it says: when it does not count, or one of its survivors is neither detected nor explained, it gives an
   incomplete line, not a pass from an older one of them (runs on the merged head and other runs of the same change
   count as described above); so does a newer one whose head git cannot place. The runs of `--only` are
   read from `only-runs.jsonl`, which `scripts/self-mutation.sh` appends each of them to (in `.build/self-mutation`,
   or `SELF_MUTATION_OUT`), given with `--self-mutation-dir` (that file, or the folder that holds it): keep that file, as `results.jsonl` is kept. Only a
   detection recorded there counts, since it also holds the runs whose reports a later run replaced; a folder of
   reports given with `--self-mutation-dir` can only show that a mutant was not detected. Every line of code of the merged head was mutated in a whole run with the same code, each
   survivor of it was detected later by a new test with the same code or explained, and what later tests may change is
   run again at the candidate, so the row rests on no less evidence than a whole run on the merged head would give.
   A later commit that rewrites or removes a test that killed one of those mutants is caught only in part
   ([#435](https://github.com/RyoHirota68/xcmutate/issues/435)): `scripts/run-checks.py` records the tests that
   detected each mutant (`killed` in `results.jsonl`: Killed, Crash or Timeout), and the report lists, per pull
   request, the mutants whose test may run something that a commit of `main` after the pull request's merge base
   changed in a Swift file of `Tests/` (not one of its own, nor one its head had): a test declared in that file, or
   one in another file that names what that file declares, directly or through other helpers, read by names (all of
   them when another input of the tests changed: a file of `Tests/` that is not
   Swift, `Fixtures/`, `scripts/fixtures/`, `Package.swift`, `Package.resolved`), with one `scripts/self-mutation.sh --only` command that
   runs them all again in a worktree at the candidate. Give that worktree's `.build/self-mutation` with
   `--self-mutation-dir`: a row passes when each of its mutants is detected there, and fails on one that Survived or
   is NotReached. The row's keys may be split over several such runs
   ([#617](https://github.com/RyoHirota68/xcmutate/issues/617)): runs in other worktrees, each folder given with
   `--self-mutation-dir`, and runs one after another in one worktree, whose earlier ones its `only-runs.jsonl` keeps.
   Only runs given nothing but `--only` decide (another option may narrow the tests or the time they have; a key that
   such a run did not detect leaves the row incomplete). Each key is decided by the newest whole one that names it (at
   the candidate, on a clean tree, with the tool built from it, as for a single run); a key that Survived or is
   NotReached in any of them (also one cut short) fails the row even when a later run detected it, a key that no whole
   one names leaves the row missing, and the row names the runs that decided its keys, by the names of their folders. A
   key that names no mutant at the candidate (its code, file or declaration changed) leaves the row incomplete, and so
   does a run again that ended without a report (the tool refuses `--only` when none of the keys
   names a mutant any more); a run of self-mutation at the candidate since the pull request's merge base answers it,
   and the report prints that command. A key whose declaration was renamed or moved within its file (or whose file
   git reports as renamed) stands for one mutant of the candidate instead, which the `--only` command then names
   ([#595](https://github.com/RyoHirota68/xcmutate/issues/595)), when `scripts/self-mutation.sh --plan <files>` (given
   the Swift files of `Sources/` and nothing else, on a clean tree) at a head that made the key and at the candidate
   shows it one to one: the plan at the head has the key and no other key of the file with its operator and hash (the
   hash covers the signatures of the enclosing declarations, the path to the mutated node, the operator, and the
   original and the mutated text), and the plan at the candidate lacks the key and has exactly one key of the file
   with that operator and hash, which no other key of the row gets and which is not itself a key of the row. The whole
   declaration must have moved: the operators and hashes of every key of the key's declaration at the head are those
   of every key of the other declaration at the candidate, and when the two declarations differ, the key's
   declaration has no key at the candidate and the other declaration none at the head (two declarations whose code
   changed are not a rename).
   A declaration deleted and one added with the same signature and the same code, every mutant the same, maps too:
   that code is identical at the candidate. The plans must cover whole files: a twin on a line that no commit changed
   would be outside a plan with `--since`. A function moved to another file is not mapped. That run also mutates the lines that later pull requests changed: when it
   fails only on survivors that are all on such lines (`git blame` at the candidate: changed last by a commit that is
   another row of the release), it counts as passed for this pull request, and each survivor goes to the row of the
   pull request whose lines it is on, which fails on it unless its description explains it (that pull request may
   have passed on its own head, before the change that let the mutant survive). A survivor on its own lines, or on a
   line of a commit that no row checks, fails it. `results.jsonl` records where each survivor
   is (`survivedLines`); a run of `checks.yml` is read from its artifact. A pass of `checks.yml` records its killing
   tests in the report of its artifact, read while GitHub keeps it (14 days). A pull request whose run records no
   killing tests (a record older than this, or a run of `checks.yml` whose artifact expired) is listed as not checked,
   and does not stop the release. The
   report prints, for each pull request without such a
   run, the command that runs only that one (`gh workflow run checks.yml -f ref=<head> -f base=<merge base> -f
   checks=self-mutation`, or `scripts/run-checks.py --base <merge base> self-mutation` in a worktree at the head).
   `results.jsonl` is in the worktree where the check ran: keep it when the worktree is removed after the merge (for
   example as `~/.local/share/xcmutate-evidence/pr-<number>-<short head SHA>-results.jsonl`), and give the folder to
   `--local`, which reads every `*.jsonl` file of a directory; or run the pull request again. A run that was cut short is continued in its worktree with `scripts/run-checks.py
   --resume self-mutation` ([usage.md](../usage.md#interrupting-and-resuming)). A run of `checks.yml` dispatched
   without `base` counts as well, before the merge or after a squash merge: it compared the head with its merge base
   with `main`. A run on the fallback file never counts: it mutated none of the lines. A run at the candidate compared
   with the same merge base also stands for a pull request whose head has no passing run: it mutates those lines with
   the candidate's tests (and the lines changed after them, whose survivors it fails on too, so it never overrides a
   head that passed, and a failure there decides only over a head that failed too). Only runs of `checks.yml`
   started from `main` count (one started from another branch ran that branch's workflow), and a run that goes on
   counts for the base its title names. Within one run given a branch, the latest attempt at the head replaces an
   earlier one. The commits of a rebase merge are one row. A local run at an old head counts only
   when that commit's `scripts/run-checks.py` records `builtFromHead` in `results.jsonl`; otherwise use `checks.yml`.
   A head older than #226, whose `scripts/run-checks.py` passed self-mutation whatever survived, counts only through
   the run at the candidate.
   If a run on a head fails on survivors, the description of the merged pull request can still
   explain them (its description is read each time, so only when its author can push to the repository), when the
   line of `results.jsonl` records their keys. A line of a `scripts/run-checks.py` from before #403 records none:
   then the keys are read from the report that the same run kept in `.build/checks/reports/self-mutation` next to
   `results.jsonl`, only when it is that run's (made at the head with the same base, a whole run that ended within
   the line's start and end, with as many Survived mutants as the line counts), so keep that folder with
   `results.jsonl` ([#434](https://github.com/RyoHirota68/xcmutate/issues/434)). Otherwise stop the release: a new pull request adds
   the tests or accepts the equivalent mutants, and then a pass at the candidate since the failed pull request's
   merge base replaces the failure (the report prints that command). A survivor of that run at the candidate counts
   as explained by the description only as it was on the head: the description explains that key, a deciding pass on
   the head (or of the same change) counted it as explained and recorded where it was, and the declaration around it
   (from the end of the declaration before it, so with its comments and attributes) has the same text in that run's
   commit and at the candidate; the run's other
   survivors must still be on lines that later pull requests changed
   ([#601](https://github.com/RyoHirota68/xcmutate/issues/601)). A pull request merged by
   `scripts/merge-batch.py` counts with the self-mutation of its batch commit, which `batches.jsonl` records (give it
   with `--batches`, the file or its directory: `XCMUTATE_MERGE_BATCH_DIR`, by default `/tmp/xcmutate-merge-batch`, so
   keep a copy): that run mutated the lines of the whole batch since its `main`, with the tests of the whole batch. It
   counts only when every pull request of the batch was merged; when only the first ones were (`unchecked`), tests of
   the others may have killed its mutants, and its row is incomplete until it gets a run of its own
   ([#436](https://github.com/RyoHirota68/xcmutate/issues/436)).
   For a candidate whose `scripts/checks-for-change.py --release-names` still lists self-mutation (a commit before
   this change), the report asks for it on the whole diff instead, and `--self-mutation-dir <dir>` judges a directory
   of `scripts/self-mutation.sh` against the candidate.

   **CI on the same commit.** Pull requests can be merged before `unit-tests` on macOS ran
   ([CONTRIBUTING.md](../../CONTRIBUTING.md#from-a-branch-to-main), step 6), so every job of `ci.yml`, `unit-tests`
   among them, must have passed on the commit of the tag: `gh run list --workflow ci.yml --commit <the commit>`, or `gh workflow run ci.yml --ref main`
   when the run of the push is missing or was cancelled. If it fails, stop the release as above.
   **What is still missing.** `scripts/release-readiness.py --base v<previous version> --candidate <the full SHA>`
   reads git and the Actions API, changes nothing, and prints for that one commit each item of steps 1 and 3 with its
   evidence and a status: passed, failed, running, incomplete, stale (only on another commit or another base) or
   missing. A run of `checks.yml` counts for the commit that its job checked out (the line `checking <sha>` of its
   log), not for its title or its conclusion: a job that ended without a check's line of result leaves that check
   incomplete, also when the job passed. A failure on the candidate is not hidden by a later pass: once its cause is
   known, the failed jobs of its own run are run again (`gh run rerun <id> --failed`), and their latest attempt
   decides. That works for a run of `checks.yml` given the candidate's full SHA. A run given a branch would check out
   the branch's head again, so a new run given the candidate's SHA takes the place of the rerun: a later pass there
   replaces the branch run's failure on the candidate; until then the failure stays in the report. A listing of runs or a
   log of a job that cannot be read whole keeps the report from being ready (its warning says which). The report ends with the time left (the estimated minutes of what has yet to
   start, as machine time and as the longest job; `--now <the planned tag time>` measures what is running from then)
   and the commands that would start what is missing; it never starts them. Results of `scripts/run-checks.py` on a
   Mac count with `--local .build/checks/results.jsonl` of a worktree at the candidate (and, for the self-mutation of
   each pull request, of the worktrees at their heads), and a directory of `scripts/self-mutation.sh` with
   `--self-mutation-dir <dir>`, judged as the check judges it; a part of a run split by file, a shard or a sample is
   reported as incomplete until merged parts can be validated
   ([#264](https://github.com/RyoHirota68/xcmutate/issues/264)). `scripts/verify-regressions.sh` on a Mac leaves no
   record that it can read: the regressions count only from `regressions.yml`. The tag waits until every line passed.
4. **The tag.** On the commit of step 3, the merged `main`. `changelog.d/` must hold only its README there: an entry
   of a pull request merged after the release pull request is collected into the same section with
   `scripts/prepare-release.py --version <version> --date <the same date> --write` in a small pull request (it adds
   the new items after those of the section, keeps the wording edited by hand and leaves out an item that the section
   holds already), and step 3 runs on its merge. `scripts/prepare-release.py --version <version> --check` on the
   commit of the tag fails while an entry is left, or while a field does not hold the version.


   ```bash
   git switch main && git pull --ff-only
   git tag v<version> <the commit the regressions checked> && git push origin v<version>
   ```

   A tag that exists is never moved: the action and Homebrew download the archive of a tag, and a moved tag breaks
   them. If something is wrong after the tag, make the next patch version.
5. **The workflow.** `gh run list --limit 3`, `gh run watch <id>`. Then `gh release view v<version>`: the nine files,
   and `gh release view v<version> --json isImmutable`. Download them and compare: `shasum -a 256 -c
   xcmutate-<version>-macos-universal.tar.gz.sha256` and the same for the `.sha256` files of the three Linux archives,
   `gh attestation verify <archive> --repo RyoHirota68/xcmutate --source-ref refs/tags/v<version>` for each of the four
   archives, and on an immutable release `gh release verify-asset v<version> <archive> --repo RyoHirota68/xcmutate`
   for each of them (a copy with one byte added must fail). If the workflow fails, stop and find out why; do not move
   the tag. A run that failed before publishing left a draft: run the failed jobs again (`gh run rerun <id> --failed`)
   or start the workflow on the tag again, and it resumes the draft. A run that failed after publishing (the tap) can be
   run again the same way: it checks the published files and changes nothing on the release.
6. **The tap** (`RyoHirota68/homebrew-tap`). With the repository variable `HOMEBREW_TAP` and the secret
   `HOMEBREW_TAP_TOKEN` set, the workflow commits the formula itself. Otherwise put the `xcmutate.rb` of the release
   into `Formula/xcmutate.rb` of a clone of the tap, check that it names the archive of the tag and its SHA-256, commit
   it as `xcmutate <version>` and push.
7. **Check with Homebrew.** If xcmutate from the tap is installed already, upgrade it and check:

   ```bash
   brew update && brew upgrade RyoHirota68/tap/xcmutate && brew test RyoHirota68/tap/xcmutate && xcmutate --version
   ```

   Otherwise install it for the check, and remove it afterwards only because it was installed for the check:

   ```bash
   export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
   brew tap RyoHirota68/tap
   brew install RyoHirota68/tap/xcmutate && brew test RyoHirota68/tap/xcmutate && xcmutate --version
   brew uninstall xcmutate && brew untap RyoHirota68/tap
   ```

8. **After the release.** The next changes are collected in `changelog.d/` until the next release; `CHANGELOG.md`
   gets no new `## [Unreleased]` section. The release notes come from `CHANGELOG.md`.

## Starting the long checks early (a manual pilot)

The checks of step 3 take hours, and a release waits for the last of them. To have them done when the release is
planned:

1. Merge the release pull request (step 1). Its merged commit on `main` is the candidate.
2. Run `scripts/release-readiness.py --base v<previous version> --candidate <the full SHA>` and start what it lists as
   missing, on that exact commit: `checks.yml` with `ref=<the full SHA>`, and `regressions.yml` and `ci.yml` on `main`
   while `main` is still at the candidate (they check out the ref they are started on; once `main` has moved, the
   report says how to start them on a branch at the candidate instead). A run on an earlier commit, such as a
   scheduled run of `main`, is early feedback only: the report lists it as stale.
3. Checks run on a Mac go in a worktree checked out at the candidate (`git worktree add --detach <dir> <the full
   SHA>`), each in a slot of `scripts/heavy-slot.py`, with `scripts/run-checks.py --base v<previous version> <names>`;
   their results are then read with `--local <dir>/.build/checks/results.jsonl`. A result counts only when the
   worktree had no uncommitted change and no untracked file that git does not ignore when `run-checks.py` started:
   when a check left such files behind, `git status` shows them; remove them before the next invocation, or its
   results are reported as stale.
4. Run the report again before the planned tag time, with `--now <that time>`, and put its Markdown in the release
   pull request or its issue. When another pull request reaches `main` before the tag (step 4), its merge is a new
   candidate, judged on its own evidence: nothing of the earlier candidate counts for it.

The tag, the workflow, the attestations and the tap (steps 4 to 7) do not change.
