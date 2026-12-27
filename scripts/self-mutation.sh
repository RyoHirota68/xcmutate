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
#
#   scripts/self-mutation.sh --plan                           # the keys of the mutants that the run would make
#
# --plan (first, with the arguments of a run, or none for the lines the branch changed) builds the tool the same way and
# runs `xcmutate plan` with the options that the run would get, without building the package or running a test. It
# appends the keys of the mutants that the run would examine, with HEAD, the commit of --since and whether the tree was
# clean, to plans.jsonl next to selection.json; scripts/release-readiness.py compares them with those of a run on an
# earlier head of the same pull request (#558). The reports and selection.json of the last run are left as they are.
# SELF_MUTATION_TREE=<worktree> plans in that worktree instead of this one, with this script and its record: the plan of
# a head whose own scripts have no --plan (a head merged before #558), without changing a file of that worktree, so
# that its tree stays clean. The tool is built from that worktree's HEAD. The options of the run are that worktree's:
# its own scripts/self-mutation.sh runs first with a stand-in for the tool that only writes down the options it gets,
# and the plan goes on only when they are the options that this script gives the plan.
set -uo pipefail
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${SELF_MUTATION_TREE:-}" ]; then
  [ "${1:-}" = "--plan" ] || { echo "self-mutation: SELF_MUTATION_TREE is only for --plan"; exit 64; }
  cd "$SELF_MUTATION_TREE" || exit 64
  [ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ] || {
    echo "self-mutation: SELF_MUTATION_TREE is not the top of a git worktree: $SELF_MUTATION_TREE"
    exit 64
  }
else
  cd "$SCRIPTS/.."
fi
OUT="${SELF_MUTATION_OUT:-$PWD/.build/self-mutation}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
mkdir -p "$OUT"
RECORD="$OUT/selection.json"

# record start <argument>... | record resume | record finish <status>: selection.json (scripts/self-mutation-record.py)
record() { /usr/bin/python3 "$SCRIPTS/self-mutation-record.py" "$RECORD" "$OUT/report.json" "$@"; }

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

PLAN=""
if [ "${1:-}" = "--plan" ]; then
  PLAN=1
  shift
  [ "${1:-}" = "--resume" ] && { echo "self-mutation: --plan plans a new run and cannot be given --resume"; exit 64; }
fi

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
  if [ -z "$PLAN" ]; then
    # The reports of an earlier run must not be taken for those of this one when this one stops before writing its own
    rm -f "$OUT/report.json" "$OUT/report.md" "$OUT/gaps.json"
    record start "$@" || exit 1
  fi
fi

# The plan records HEAD and whether the tree was clean as they were before the build: a change during the build or the
# plan (a checkout, a stash) makes the record say so (scripts/self-mutation-record.py)
if [ -n "$PLAN" ]; then
  export SELF_MUTATION_PLAN_HEAD SELF_MUTATION_PLAN_DIRTY
  SELF_MUTATION_PLAN_HEAD="$(git rev-parse HEAD 2>/dev/null)"
  if STATE="$(git status --porcelain 2>/dev/null)"; then
    SELF_MUTATION_PLAN_DIRTY="$([ -n "$STATE" ] && echo 1 || echo 0)"
  else
    SELF_MUTATION_PLAN_DIRTY=""
  fi
fi

BIN="${XCMUTATE_BIN:-}"
if [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null 9>&- || {
    echo "swift build failed"
    [ -n "$PLAN" ] || record finish 1
    exit 1
  }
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

# The plan of the run: the same options, the mutants it would make (no reports, no build of the package, no test)
if [ -n "$PLAN" ]; then
  if [ -n "${SELF_MUTATION_TREE:-}" ]; then
    # The options that the worktree's own script gives `xcmutate run`, from a stand-in that writes them down
    PROBE="$(mktemp -d)"
    printf '#!/usr/bin/python3\nimport json, os, sys\njson.dump(sys.argv[1:], open(os.environ["SELF_MUTATION_PROBE"], "w"))\n' \
      > "$PROBE/xcmutate"
    chmod +x "$PROBE/xcmutate"
    env -u SELF_MUTATION_TREE SELF_MUTATION_PROBE="$PROBE/run.json" SELF_MUTATION_OUT="$PROBE/out" \
      XCMUTATE_BIN="$PROBE/xcmutate" /bin/bash "$PWD/scripts/self-mutation.sh" "$@" >/dev/null 2>&1 9>&-
    printf '%s\0' plan --root . --package . "${TARGET[@]+"${TARGET[@]}"}" --work-dir "$OUT/work" "${SKIP[@]}" \
      --format json "$@" > "$PROBE/plan.args"
    /usr/bin/python3 - "$PROBE/run.json" "$PROBE/plan.args" <<'PY' || { rm -rf "$PROBE"; exit 65; }
import json, sys
def options(arguments, valued):
    kept, skip = [], False
    for a in arguments[1:]:
        if skip:
            skip = False
        elif a in valued:
            skip = True
        else:
            kept.append(a)
    return kept
try:
    run = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit("self-mutation: the worktree's own scripts/self-mutation.sh gave the tool no options of a run")
plan = open(sys.argv[2], "rb").read().decode().split("\0")[:-1]
if run[:1] != ["run"] or options(run, {"--work-dir", "--reporter", "--report"}) != options(plan, {"--work-dir", "--format"}):
    sys.exit(f"self-mutation: the worktree's own scripts/self-mutation.sh runs with other options: {run}")
PY
    rm -rf "$PROBE"
  fi
  "$BIN" plan --root . --package . "${TARGET[@]+"${TARGET[@]}"}" --work-dir "$OUT/work" "${SKIP[@]}" --format json "$@" \
    > "$OUT/plan.json" 9>&-
  STATUS=$?
  record plan "$OUT/plan.json" "$STATUS" "$@" || exit 1
  echo "self-mutation: plan finished with status $STATUS; keys in $OUT/plans.jsonl"
  exit "$STATUS"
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
