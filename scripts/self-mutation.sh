#!/bin/bash
# Runs xcmutate on its own source (macOS; no simulator): which mutants of the tool do the tool's tests detect?
# The survivors are the gaps of the tool's own tests; docs/verification.md says what the last run found and
# what was done about each gap.
#
#   scripts/self-mutation.sh                                  # the lines this branch changed since it left origin/main
#   scripts/self-mutation.sh --since v0.22.0                  # what changed since a commit (any `run` option works)
#   scripts/self-mutation.sh Sources/MutatorCore/Flattener.swift ...   # whole files (hours for some: see below)
#   scripts/self-mutation.sh --runner swiftpm --since <commit> --shard 3/16   # on Linux: swift test, one share
#
# Without arguments it runs as the check of a pull request does (CONTRIBUTING.md): --since the merge base of HEAD with
# SELF_MUTATION_BASE (default origin/main), so that only the lines the branch changed are mutated, and not the changes
# that the base made after the branch left it. So does a run given nothing but the runner (--runner swiftpm).
#
# With --runner swiftpm (to be given on Linux, where there is no xcodebuild) the tool builds and tests the package with
# SwiftPM, without --shared-process and --select-tests reach: on Linux neither is available, so every mutant runs every
# test that the run keeps, and a test that runs only on macOS may detect or reach a mutant that every test on Linux lets
# pass. scripts/self-mutation-linux.py says which of the verdicts of such a run count
# (.github/workflows/self-mutation-linux.yml).
#
# The tests that compile and run programs with swiftc, and those that run the built executable, are left out:
# they take most of the time of a test run and exercise the instrumentation, not the code mutated here. So are the
# tests of the repository's scripts (the test target ScriptTests), which cannot run the tool's code.
# What a command line may say (the commands' validate() in Sources/xcmutate) is reached by the test target
# CommandTests, which parses command lines in the test process (#438); the rest of Sources/xcmutate is reached only by
# the tests of the executable, so its mutants are NotReached here, and the decisions at the end of a run are in
# MutatorRunner for that reason (docs/verification.md, "The tool on its own source").
# Each mutant is run against the suites whose tests reach it (--select-tests reach with --shared-process); against
# all 250 tests a mutant takes half a minute. Nearly every suite reaches StableKey.swift, so that file alone takes
# about two hours. A pull request usually changes a few dozen lines, a few dozen mutants that take up to an hour; the
# whole tool takes days.
# Reports go to .build/self-mutation (JSON, Markdown and the agent's gaps), or to the directory that SELF_MUTATION_OUT
# names (one per part when a run is split by file); the work directory is kept between runs so that the second build
# is fast, and is removed with `xcmutate clean --work-dir .build/self-mutation/work`.
#
# A run that was cut short (Ctrl-C, SIGTERM, --time-limit, the time limit of a CI job) is continued with
#
#   scripts/self-mutation.sh --resume                         # the same selection, in the same directories
#
# selection.json, next to the reports, records what a run was given (its arguments, HEAD, the commit that --since
# named) and, at the end, the exit status of `xcmutate run`. --resume runs the recorded arguments again with the
# tool's --resume: it refuses when HEAD or the commit of --since moved, and the tool refuses on its own when its
# inputs changed (docs/usage.md, "Interrupting and resuming"). The build and the baseline run again; the mutants
# with a result in the journal are not run again. `scripts/run-checks.py --judge-self-mutation` judges the result.
# A signal to the script's process group stops the tool, and the script still records its exit status.
set -uo pipefail
cd "$(dirname "$0")/.."
OUT="${SELF_MUTATION_OUT:-$PWD/.build/self-mutation}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
mkdir -p "$OUT"
RECORD="$OUT/selection.json"

# record start <argument>... | record resume | record finish <status>: selection.json (scripts/self-mutation-record.py)
record() { /usr/bin/python3 "$PWD/scripts/self-mutation-record.py" "$RECORD" "$OUT/report.json" "$@"; }

# One run at a time in $OUT: a second one would remove the reports, rewrite selection.json and replace the copy of the
# tool before the tool's own lock on the work directory stops it. flock(2) on .lock, through descriptor 9: the lock
# lasts while this script runs (it waits for the tool), and the system releases it when the script ends. The build and
# the tool do not inherit the descriptor, so that a process they leave behind (a build service) does not keep the lock
exec 9>>"$OUT/.lock"
/usr/bin/python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null || {
  echo "self-mutation: another run uses $OUT; wait for it to end or stop it" >&2
  exit 2
}

# The value of --runner among the arguments (`--runner X` or `--runner=X`); xcodebuild when there is none
runner_of() {
  local previous="" argument runner=xcodebuild
  for argument in "$@"; do
    case "$argument" in --runner=*) runner="${argument#--runner=}" ;; esac
    [ "$previous" = "--runner" ] && runner="$argument"
    previous="$argument"
  done
  echo "$runner"
}

RESUME=()
if [ "${1:-}" = "--resume" ]; then
  [ $# -eq 1 ] || { echo "self-mutation: --resume continues the recorded selection and takes no other argument"; exit 64; }
  set --
  record resume > "$OUT/.arguments" || { rm -f "$OUT/.arguments"; exit 2; }
  while IFS= read -r -d '' argument; do set -- "$@" "$argument"; done < "$OUT/.arguments"
  rm -f "$OUT/.arguments"
  RESUME=(--resume)
else
  # Nothing but the runner: the lines the branch changed, as without arguments
  ONLY_RUNNER=()
  if [ $# -eq 2 ] && [ "$1" = "--runner" ]; then ONLY_RUNNER=("$@"); set --
  elif [ $# -eq 1 ] && [ "${1#--runner=}" != "$1" ]; then ONLY_RUNNER=("$1"); set --
  fi
  if [ $# -eq 0 ]; then
    BASE="${SELF_MUTATION_BASE:-origin/main}"
    MERGE_BASE="$(git merge-base "$BASE" HEAD 2>/dev/null)" || {
      echo "self-mutation: no merge base of $BASE and HEAD (git fetch, or give --since <commit> or files)" >&2
      exit 2
    }
    # Nothing to run is no passed run: on main, or before the first change of Sources/ is committed or made
    if git diff --quiet "$MERGE_BASE" -- Sources && [ -z "$(git ls-files --others --exclude-standard -- Sources)" ]; then
      echo "self-mutation: nothing in Sources/ changed since the merge base of $BASE and HEAD ($MERGE_BASE);" \
        "give --since <commit> or files" >&2
      exit 2
    fi
    set -- "${ONLY_RUNNER[@]+"${ONLY_RUNNER[@]}"}" --since "$MERGE_BASE"
  fi
  # The reports of an earlier run must not be taken for those of this one when this one stops before writing its own
  rm -f "$OUT/report.json" "$OUT/report.md" "$OUT/gaps.json"
  record start "$@" || exit 1
fi

BIN="${XCMUTATE_BIN:-}"
if [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null 9>&- || { echo "swift build failed"; record finish 1; exit 1; }
  # A copy: the run builds this package again in its work copy, but a `swift build` here must not replace the running
  # tool (nor a run with another SELF_MUTATION_OUT, which has its own copy)
  cp .build/debug/xcmutate "$OUT/xcmutate"
  BIN="$OUT/xcmutate"
fi

# The tests that run the built executable fail in the baseline when Sources/xcmutate is mutated: the executable
# inherits the variable that sends a test process's standard error to the record file, so its messages are not seen.
SLOW=(ExecutionOracleTests CompilableShapesTests EmbeddingTokenTests CommandLineTests PlanCommandTests FixtureExpectationTests
      "SwiftPMRunnerTests/unsupportedOptionsAreRefused()")
# The test target ScriptTests holds the tests of the repository's scripts. It depends on none of the tool's modules
# (Package.swift), so its tests cannot evaluate a switch of the instrumented sources; they give the scripts stand-ins for
# the tool. A run of all selected tests (the recheck of a survivor, a mutant run alone, a run without mutants) spent most
# of its time in them (#404). PrepareReleaseTests is one of them; its replay also needs the history of main, which the
# work copy does not have.
SKIP=(--skip-testing ScriptTests)
for suite in "${SLOW[@]}"; do SKIP+=(--skip-testing "MutatorCoreTests/$suite"); done
if [ "$(runner_of "$@")" = swiftpm ]; then
  # The runner itself is among the arguments, which selection.json records
  TARGET=()
else
  # Another value of --runner is the tool's to refuse
  TARGET=(--scheme xcmutate-Package --destination 'platform=macOS' --shared-process --select-tests reach)
fi

# The scheme of a package with several products is <package>-Package
# In the foreground, with a trap: a signal to the process group (Ctrl-C, SIGHUP of a closed terminal, a CI job's
# SIGTERM) reaches the tool once, which then writes the reports of what finished, and the script lives on to record the
# exit status. A signal to this script alone does not stop the tool: the script waits for it, so that no run is left
# behind without its exit status (the tool's lock on its work directory keeps another run out meanwhile)
trap 'echo "self-mutation: signal received; waiting for xcmutate run to end" >&2' TERM HUP INT
"$BIN" run --root . --package . "${TARGET[@]+"${TARGET[@]}"}" --work-dir "$OUT/work" "${SKIP[@]}" \
  --reporter text --report json:"$OUT/report.json" --report markdown:"$OUT/report.md" --report agent:"$OUT/gaps.json" \
  "${RESUME[@]+"${RESUME[@]}"}" "$@" 9>&-
STATUS=$?
trap - TERM HUP INT
record finish "$STATUS"
echo "self-mutation finished with status $STATUS; reports in $OUT"
exit $STATUS
