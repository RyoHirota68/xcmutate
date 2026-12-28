#!/bin/bash
# Runs the regression fixtures (Fixtures/Regression) on macOS and compares the verdicts with their expected.json.
# They are the reproductions of wrong results found by the reviews of the tool (docs/verification.md).
# No simulator is used.
#
#   scripts/verify-regressions.sh                          # all fixtures, in the default order
#   scripts/verify-regressions.sh StateLeak                # one of them
#   scripts/verify-regressions.sh --first "A B"            # all fixtures, A and B first, then the rest once each
#   scripts/verify-regressions.sh --first "$(scripts/checks-for-change.py --regression-first)"
#   scripts/verify-regressions.sh --list [--first "A B"]   # the runs (fixture, mode, group) in their order; runs nothing
#
# --first (or XCMUTATE_REGRESSION_FIRST) only changes the order: every fixture still runs, each with all its modes, once.
# scripts/checks-for-change.py --regression-first names the fixtures that a change most likely breaks
# (docs/development/regression-order.md). A failure does not stop the run: the fixtures after it still run.
#
# XCMUTATE_BIN=<path> uses that build of the tool instead of building it (CI builds it once for all fixtures).
# Work directories and reports go to .build/regression (XCMUTATE_REGRESSION_OUT=<directory> elsewhere; removed with
# `xcmutate clean --work-dir` at the end). Each run adds a line to results.tsv there: fixture, mode, group (first or
# rest), passed or failed, its seconds and the seconds since the start when it ended. The end of the output says when
# the first failure came and which failures were outside the first group. scripts/regression-order-replay.py reads
# these files. XCMUTATE_REGRESSION_CHECKER=<program> replaces scripts/check-regression.py, for the script's own tests:
# such a run says so at its start and end, and never ends with "all regression checks passed".
set -uo pipefail
# A run without a --shared-process option decides by itself whether to use shared processes (auto, the default). This
# check expects one test process per mutant unless its arguments ask for shared processes or --launch-directly.
one_process_unless_asked() { local a; for a in "$@"; do case "$a" in --shared-process*|--launch-directly) return 0 ;; esac; done; printf '%s\n' --shared-process off; }
# XCMUTATE_BIN as an absolute path, taken before the cd below: the runs start it from the fixtures' directories
BIN="${XCMUTATE_BIN:-}"
if [ -n "$BIN" ]; then
  [ -f "$BIN" ] && [ -x "$BIN" ] || { echo "XCMUTATE_BIN: $BIN is not an executable file"; exit 1; }
  BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
fi
CHECKER="${XCMUTATE_REGRESSION_CHECKER:-}"
REPLACED=""
if [ -n "$CHECKER" ]; then
  CHECKER="$(cd "$(dirname "$CHECKER")" && pwd)/$(basename "$CHECKER")"
  REPLACED="$CHECKER"
fi
OUT="${XCMUTATE_REGRESSION_OUT:-}"
if [ -n "$OUT" ]; then
  mkdir -p "$OUT" && OUT="$(cd "$OUT" && pwd)" || { echo "XCMUTATE_REGRESSION_OUT: cannot create $OUT"; exit 1; }
fi
cd "$(dirname "$0")/.."
REPO="$PWD"
OUT="${OUT:-$REPO/.build/regression}"
CHECKER="${CHECKER:-$REPO/scripts/check-regression.py}"

# The fixtures, in the default order. Each has a function fixture_<name> below with all its runs.
FIXTURES="StateLeak WorkCopyLeftover SharedState Shapes StateAcrossSuites FlakyOutsideReach FlakyOutsideUneven DependentSuites LeftoverElsewhere HiddenByOtherSuite OnceOutsideGate UnevenInOneTarget KillerSuitesFirst InlinableBodies ToolEnvironment InfectionWitness CodableDecoding OwnLeftover LeftoverAfterSuitesFirst"

usage() { echo "usage: $0 [--list] [--first \"<fixture> ...\"] [<fixture>]"; }
ONLY=""
LIST=0
FIRST="${XCMUTATE_REGRESSION_FIRST:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST=1; shift ;;
    --first) [ $# -ge 2 ] || { usage; exit 2; }; FIRST="$2"; shift 2 ;;
    --first=*) FIRST="${1#--first=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option: $1"; usage; exit 2 ;;
    *) [ -z "$ONLY" ] || { usage; exit 2; }; ONLY="$1"; shift ;;
  esac
done
in_list() { local item="$1" word; shift; for word in $*; do [ "$word" = "$item" ] && return 0; done; return 1; }
# The first group: known fixtures only (a misspelt name would otherwise silently leave the order as it was), each once
first=""
for name in $(printf '%s' "$FIRST" | tr ',' ' '); do
  in_list "$name" $FIXTURES || { echo "--first: no fixture named $name (known: $FIXTURES)"; exit 2; }
  in_list "$name" $first || first="$first $name"
done
first="${first# }"
order="$first"
for name in $FIXTURES; do in_list "$name" $first || order="$order $name"; done
order="${order# }"

if [ "$LIST" = 0 ] && [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null || { echo "swift build failed"; exit 1; }
  BIN="$REPO/.build/debug/xcmutate"
fi
failures=0
runs=0
first_failure=""
outside=""
RESULTS="$OUT/results.tsv"
if [ "$LIST" = 0 ]; then
  mkdir -p "$OUT"
  { printf '# first: %s\n# order: %s\n' "$first" "$order"
    printf 'fixture\tmode\tgroup\tresult\tseconds\tend\n'; } > "$RESULTS"
fi
SECONDS=0

# run <fixture> <label> <scheme> [options...]: one run of a fixture, checked against its expected.json
# (or against the file named in EXPECTED, for a mode whose verdicts are known to differ)
EXPECTED=expected.json
group=rest
run() {
  local fixture="$1" label="$2" scheme="$3"
  shift 3
  if [ -n "$ONLY" ] && [ "$ONLY" != "$fixture" ]; then return; fi
  runs=$((runs + 1))
  if [ "$LIST" = 1 ]; then printf '%s\t%s\t%s\n' "$fixture" "$label" "$group"; return; fi
  local work="$OUT/work-$fixture" report="$OUT/$fixture-$label.json" log="$OUT/$fixture-$label.log"
  local started=$SECONDS result=passed
  rm -f "$report"
  (cd "$REPO/Fixtures/Regression/$fixture" && "$BIN" run --root . --package . --scheme "$scheme" --destination 'platform=macOS' \
      --no-caffeinate --work-dir "$work" --reporter json --json-output "$report" $(one_process_unless_asked "$@") "$@") >"$log" 2>&1
  local status=$?
  local expected="$REPO/Fixtures/Regression/$fixture/$EXPECTED"
  local wanted
  wanted=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("exitStatus", 0))' "$expected")
  if [ "$status" != "$wanted" ]; then
    echo "$fixture ($label): FAILED: exit status $status, expected $wanted (log: $log)"
    result=failed
  elif ! python3 "$CHECKER" "$report" "$expected" --label "$fixture ($label)"; then
    echo "  log: $log"
    result=failed
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$fixture" "$label" "$group" "$result" $((SECONDS - started)) "$SECONDS" >> "$RESULTS"
  if [ "$result" = failed ]; then
    failures=$((failures + 1))
    [ -n "$first_failure" ] || first_failure="after $SECONDS s: $fixture ($label)"
    if [ -n "$first" ] && [ "$group" = rest ]; then outside="$outside
  $fixture ($label)"; fi
  fi
}

# State left behind by one mutant's run must not kill the next mutant
fixture_StateLeak() {
  run StateLeak one-process-per-mutant StateLeak
  run StateLeak shared-process StateLeak --shared-process
  run StateLeak shared-process-to-the-end StateLeak --shared-process --no-stop-at-first-failure
  # --confirm-kills restore needs an iOS simulator: on macOS the runs without mutants are made as with auto, same verdicts
  run StateLeak restore-on-macos StateLeak --confirm-kills restore
}

# A file that a crashed test leaves in the work copy: removed before the next run without mutants
fixture_WorkCopyLeftover() {
  run WorkCopyLeftover one-process-per-mutant WorkCopyLeftover
  run WorkCopyLeftover shared-process WorkCopyLeftover --shared-process
}

# State left in a shared process by a mutant whose tests pass; workers that share the Mac
fixture_SharedState() {
  run SharedState one-process-per-mutant SharedState --skip-testing SharedStateTests/LockTests
  run SharedState shared-process SharedState --skip-testing SharedStateTests/LockTests --shared-process
  run SharedState workers SharedState --workers 3
  run SharedState shared-process-workers SharedState --shared-process --workers 2
}

# Code that was dropped from the run, or that stopped it
fixture_Shapes() {
  run Shapes one-process-per-mutant Shapes --fail-under 50
  run Shapes shared-process Shapes --shared-process --fail-under 50
}

# The mutant's effect reaches a test of another suite through state that a test leaves in the process: what
# --select-tests reach assumes away. Run against every test it is Killed; narrowed (one test evaluates the switch,
# which is narrowed only with --shared-process) it passes its own suite; by default it is then run against every test
# and Killed. With --no-recheck-survivors it is reported as Survived, marked as not run against all tests.
fixture_StateAcrossSuites() {
  run StateAcrossSuites one-process-per-mutant StateAcrossSuites
  run StateAcrossSuites reach StateAcrossSuites --select-tests reach
  run StateAcrossSuites reach-shared StateAcrossSuites --select-tests reach --shared-process
  run StateAcrossSuites reach-shared-trusted StateAcrossSuites --select-tests reach --shared-process --trust-shared-survivors
  run StateAcrossSuites reach-shared-xcodebuild StateAcrossSuites --select-tests reach --shared-process --no-direct-launch
  run StateAcrossSuites reach-shared-wide-gate StateAcrossSuites --select-tests reach --shared-process --no-narrow-gate
  EXPECTED=expected-narrowed.json
  run StateAcrossSuites reach-shared-no-recheck StateAcrossSuites --select-tests reach --shared-process --no-recheck-survivors
  EXPECTED=expected.json
}

# A test of a suite that does not reach a mutant, and that does not always pass, fails in the recheck of a survivor (#182). Its failure
# is repeated after the tests passed without mutants, passes, and the mutant is Survived; with --confirm-kills none
# it is Killed by that test. The test fails the first time it runs with a mutant on: its marker goes before each run.
flaky_marker() { [ "$LIST" = 1 ] || rm -f "$SCRATCH/xcmutate-regression-flaky-outside-reach.marker"; }
fixture_FlakyOutsideReach() {
  EXPECTED=expected-repeated.json
  flaky_marker; run FlakyOutsideReach reach FlakyOutsideReach --select-tests reach
  flaky_marker; run FlakyOutsideReach reach-shared-xcodebuild FlakyOutsideReach --select-tests reach --shared-process --no-direct-launch
  EXPECTED=expected.json
  flaky_marker; run FlakyOutsideReach reach-shared FlakyOutsideReach --select-tests reach --shared-process
  EXPECTED=expected-unconfirmed.json
  flaky_marker; run FlakyOutsideReach reach-unconfirmed FlakyOutsideReach --select-tests reach --confirm-kills none
  EXPECTED=expected.json
}

# A mutant run against all tests for another reason than a recheck (its code runs once per process): one failure of a
# test outside its reach is repeated after a passing run without mutants, as in a recheck (#559)
flaky_uneven_marker() { [ "$LIST" = 1 ] || rm -f "$SCRATCH/xcmutate-regression-flaky-outside-uneven.marker"; }
fixture_FlakyOutsideUneven() {
  flaky_uneven_marker; run FlakyOutsideUneven reach FlakyOutsideUneven --select-tests reach
  flaky_uneven_marker; run FlakyOutsideUneven reach-shared FlakyOutsideUneven --select-tests reach --shared-process
}

# A suite that needs what another suite leaves in the process: it passes in a run of all tests and fails by itself.
# Narrowed to it, a failure is not a detection.
fixture_DependentSuites() {
  run DependentSuites reach DependentSuites --select-tests reach
  run DependentSuites reach-shared-no-recheck DependentSuites --select-tests reach --shared-process --no-recheck-survivors
  run DependentSuites reach-shared-xcodebuild-no-recheck DependentSuites --select-tests reach --shared-process --no-direct-launch --no-recheck-survivors
  EXPECTED=expected-shared.json
  run DependentSuites reach-shared DependentSuites --select-tests reach --shared-process
  run DependentSuites one-process-per-mutant DependentSuites
  EXPECTED=expected.json
}

# The mutant's own passing run of some tests leaves a file that fails an earlier test in its run of all tests (#535)
fixture_OwnLeftover() {
  run OwnLeftover one-process-per-mutant OwnLeftover
  run OwnLeftover reach OwnLeftover --select-tests reach
  run OwnLeftover reach-shared OwnLeftover --select-tests reach --shared-process
}

# The same with the suites run first: a mutant passes the suite that detected another mutant of its declaration, run
# first by itself, and leaves a file that fails an earlier test in the run of all tests that follows (#535)
fixture_LeftoverAfterSuitesFirst() {
  EXPECTED=expected-reach.json
  run LeftoverAfterSuitesFirst reach LeftoverAfterSuitesFirst --select-tests reach
  EXPECTED=expected.json
  run LeftoverAfterSuitesFirst reach-shared LeftoverAfterSuitesFirst --select-tests reach --shared-process
  run LeftoverAfterSuitesFirst one-process-per-mutant LeftoverAfterSuitesFirst
}

# What a mutant's run leaves behind is removed by another suite only: the suites of the next mutant fail by themselves
# until every test has been run once.
fixture_LeftoverElsewhere() {
  run LeftoverElsewhere one-process-per-mutant LeftoverElsewhere
  run LeftoverElsewhere reach LeftoverElsewhere --select-tests reach
  run LeftoverElsewhere reach-shared LeftoverElsewhere --select-tests reach --shared-process
  run LeftoverElsewhere restore-on-macos LeftoverElsewhere --confirm-kills restore
  EXPECTED=expected-no-recheck.json
  run LeftoverElsewhere reach-shared-xcodebuild-no-recheck LeftoverElsewhere --select-tests reach --shared-process --no-direct-launch --no-recheck-survivors
  EXPECTED=expected.json
}

# What another suite leaves in the process hides a mutant's effect: the suite that reaches the mutant fails by itself
# and passes in a run of all tests. A detection by narrowed tests is marked, and --confirm-kills full asks every test
fixture_HiddenByOtherSuite() {
  run HiddenByOtherSuite one-process-per-mutant HiddenByOtherSuite
  run HiddenByOtherSuite reach-shared HiddenByOtherSuite --select-tests reach --shared-process
  run HiddenByOtherSuite reach-full HiddenByOtherSuite --select-tests reach --confirm-kills full
  run HiddenByOtherSuite reach-shared-full HiddenByOtherSuite --select-tests reach --shared-process --confirm-kills full
  run HiddenByOtherSuite reach-shared-wide-gate HiddenByOtherSuite --select-tests reach --shared-process --no-narrow-gate
  EXPECTED=expected-narrowed.json
  run HiddenByOtherSuite reach HiddenByOtherSuite --select-tests reach
  # --reuse: the detections of narrowed tests that one run stores are taken over by the next run of the same options,
  # still marked as such, and not by a run with --confirm-kills full, which runs the mutants and reaches its own verdict
  [ "$LIST" = 1 ] || rm -rf "$OUT/work-HiddenByOtherSuite/reuse"
  run HiddenByOtherSuite reach-reuse-store HiddenByOtherSuite --select-tests reach --reuse
  EXPECTED=expected-narrowed-reused.json
  run HiddenByOtherSuite reach-reuse-taken-over HiddenByOtherSuite --select-tests reach --reuse
  EXPECTED=expected-full-after-reuse.json
  run HiddenByOtherSuite reach-full-after-reuse HiddenByOtherSuite --select-tests reach --confirm-kills full --reuse
  EXPECTED=expected.json
}

# A suite outside the suites of every mutant changes, once per process, how often their switches are evaluated. The
# second run without mutants at the start of a shared process runs only the mutants' suites (unless --no-narrow-gate):
# the switches are then evaluated unequally often in the two runs, and their mutants go to a process of their own.
fixture_OnceOutsideGate() {
  run OnceOutsideGate one-process-per-mutant OnceOutsideGate
  run OnceOutsideGate reach OnceOutsideGate --select-tests reach
  run OnceOutsideGate reach-shared-to-the-end OnceOutsideGate --select-tests reach --shared-process --no-stop-at-first-failure
  # The mutants that go back to run alone against all tests are run by the driver and stopped at their first failing
  # test (in a host started by the tool, and under xcodebuild)
  EXPECTED=expected-stopped.json
  run OnceOutsideGate reach-shared OnceOutsideGate --select-tests reach --shared-process
  run OnceOutsideGate reach-shared-xcodebuild OnceOutsideGate --select-tests reach --shared-process --no-direct-launch
  run OnceOutsideGate reach-shared-wide-gate OnceOutsideGate --select-tests reach --shared-process --no-narrow-gate
  EXPECTED=expected.json
}

# Two test targets, each of which evaluates one function unequally often (a value kept for the life of the process)
# and checks the other in every run. A mutant that one target sends back and the other detects in its shared process
# is Killed there, in either order of the targets; the others are run alone against all tests.
fixture_UnevenInOneTarget() {
  run UnevenInOneTarget one-process-per-mutant UnevenInOneTarget
  run UnevenInOneTarget reach UnevenInOneTarget --select-tests reach
  run UnevenInOneTarget shared-process UnevenInOneTarget --shared-process
  run UnevenInOneTarget reach-shared UnevenInOneTarget --select-tests reach --shared-process
  run UnevenInOneTarget reach-shared-xcodebuild UnevenInOneTarget --select-tests reach --shared-process --no-direct-launch
  run UnevenInOneTarget reach-shared-trusted UnevenInOneTarget --select-tests reach --shared-process --trust-shared-survivors
  # Workers that share the Mac: detections are run once more alone at the end (for a mutant sent back, against all tests)
  EXPECTED=expected-workers.json
  run UnevenInOneTarget reach-shared-workers UnevenInOneTarget --select-tests reach --shared-process --workers 2
  EXPECTED=expected.json
}

# A slow suite comes before the suite that detects the mutants of one function, whose switches one test evaluates in
# the first run of a process only: each mutant runs by itself against all tests. With --select-tests reach, once one
# of them is detected, the others run that suite first, by themselves; a detection there is the result (marked as
# resting on narrowed tests), a pass sends the mutant on to a run of all tests. Same verdicts in every mode.
fixture_KillerSuitesFirst() {
  run KillerSuitesFirst reach KillerSuitesFirst --select-tests reach
  run KillerSuitesFirst reach-shared KillerSuitesFirst --select-tests reach --shared-process
  EXPECTED=expected-whole.json
  run KillerSuitesFirst one-process-per-mutant KillerSuitesFirst
  run KillerSuitesFirst reach-full KillerSuitesFirst --select-tests reach --confirm-kills full
  EXPECTED=expected.json
}

# @inlinable bodies of a library and of a module that uses it, which the tests see only through that module. With
# optimization the other modules compile these bodies into their own code and call the switches from there. Each
# verdict is that of the one change written into the source.
fixture_InlinableBodies() {
  run InlinableBodies one-process-per-mutant InlinableBodies
  run InlinableBodies shared-process InlinableBodies --shared-process
  run InlinableBodies optimized InlinableBodies --build-arg=SWIFT_OPTIMIZATION_LEVEL=-O
}

# The test that saw a surviving mutant's value differ (infectedBy): named with --select-tests reach, where the run that
# compares the values writes the trace of the tests; never named without it
fixture_InfectionWitness() {
  run InfectionWitness reach InfectionWitness --select-tests reach
  run InfectionWitness reach-shared InfectionWitness --select-tests reach --shared-process
  EXPECTED=expected-without-reach.json
  run InfectionWitness one-process-per-mutant InfectionWitness
  EXPECTED=expected.json
}

# The operators for a hand-written init(from:), off by default: turned on in the fixture's xcmutate.yml, and narrowed to
# one of them on the command line. A test that only decodes lets each change survive; tests of each value detect them.
fixture_CodableDecoding() {
  run CodableDecoding one-process-per-mutant CodableDecoding
  run CodableDecoding reach-shared CodableDecoding --select-tests reach --shared-process
  EXPECTED=expected-wrong-key.json
  run CodableDecoding one-operator CodableDecoding --disable-operator decode-if-present-nil --disable-operator decode-error-to-nil
  EXPECTED=expected.json
}

# A test process that the tool starts itself gets the environment that xcodebuild gives a test, not the tool's own:
# with CI set, a test that skips itself on CI runs under xcodebuild and must run in a shared process too
fixture_ToolEnvironment() {
  CI=true run ToolEnvironment one-process-per-mutant ToolEnvironment
  CI=true run ToolEnvironment shared-process ToolEnvironment --shared-process
}
if [ "$LIST" = 0 ]; then
  # The files that the tests of StateLeak, SharedState and LeftoverElsewhere leave or hold across test processes go to a
  # folder of this invocation's own, not to fixed names in the temporary folder: invocations at the same time (from two
  # clones or worktrees on one Mac) would otherwise meet in those files and fail. The tool hands TEST_RUNNER_<name> to
  # every test process as <name>, as xcodebuild does; the fixtures fall back to the temporary folder without it. A new
  # folder also leaves behind nothing of an interrupted earlier run.
  SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/xcmutate-regression.XXXXXX")" || { echo "mktemp failed"; exit 1; }
  trap 'rm -rf "$SCRATCH"' EXIT
  export TEST_RUNNER_XCMUTATE_REGRESSION_TMPDIR="$SCRATCH"
  [ -z "$REPLACED" ] || echo "XCMUTATE_REGRESSION_CHECKER: the reports are compared by $REPLACED, not by scripts/check-regression.py"
  [ -z "$first" ] || [ -n "$ONLY" ] || echo "first: $first; then the rest of the fixtures"
fi

for fixture in $order; do
  if in_list "$fixture" $first; then group=first; else group=rest; fi
  EXPECTED=expected.json
  "fixture_$fixture"
done

if [ "$LIST" = 0 ]; then
  for fixture in $FIXTURES; do
    if [ -z "$ONLY" ] || [ "$ONLY" = "$fixture" ]; then "$BIN" clean --work-dir "$OUT/work-$fixture" >/dev/null 2>&1 || true; fi
  done
fi
# A fixture that has no run here (a new directory not added above, or a misspelt name) must not pass unnoticed: the
# run of all fixtures fails for a directory of Fixtures/Regression without a function above, and CI runs this script
# once per directory
if [ "$runs" -eq 0 ]; then
  echo "no run of ${ONLY:-any fixture}: add its runs to $0"
  exit 1
fi
missing=""
if [ -z "$ONLY" ]; then
  for directory in "$REPO"/Fixtures/Regression/*/; do
    name="$(basename "$directory")"
    in_list "$name" $FIXTURES || missing="$missing $name"
  done
fi
if [ -n "$missing" ]; then
  echo "no runs for these directories of Fixtures/Regression:$missing: add them to $0"
  exit 1
fi
[ "$LIST" = 0 ] || exit 0
echo "$runs runs in $SECONDS s; first failure: ${first_failure:-none}"
[ -z "$outside" ] || echo "failures outside the first group ($first):$outside"
if [ "$failures" -gt 0 ]; then
  echo "$failures regression check(s) failed"
  exit 1
fi
if [ -n "$REPLACED" ]; then
  echo "all runs passed $REPLACED, which replaced scripts/check-regression.py: not a regression check"
  exit 0
fi
echo "all regression checks passed"
