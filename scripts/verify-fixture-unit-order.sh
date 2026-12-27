#!/bin/bash
# Runs the cases of the fixture that need two unit-test targets of one test-plan configuration
# (Fixtures/SampleApp/SampleApp/Units/UnitOrderCases.swift, scheme SampleAppUnitOrder) and checks the runs of a mutant
# alone against all tests made one target after another (a process per target, stopped at the first target whose tests
# fail with the mutant evaluated there) against one process per mutant under xcodebuild:
#
#   1. reference: test plan UnitOrder.xctestplan, --shared-process off
#   2. test plan UnitOrder.xctestplan, --shared-process
#   3. test plan UnitOrderReversed.xctestplan (the targets in the other order), --shared-process
#   4. test plan UnitOrder.xctestplan, --shared-process --confirm-kills full
#
# Then the cases of Fixtures/SampleApp/SampleApp/Units/UnitFirstCases.swift (their tests run only with
# XCMUTATE_UNIT_FIRST=1, given as TEST_RUNNER_XCMUTATE_UNIT_FIRST=1), with --select-tests reach: the suite that detects
# the mutants is in the second target, after a slow suite of the first, so the later mutants of the declaration run
# that suite first, by itself (#528):
#
#   5. reference: --shared-process off (the suite run first under xcodebuild)
#   6. --shared-process (the suite run first in a process of its own target, stopped at its first failing test)
#
# Run 6 must give the verdict of run 5 for every mutant; both must give the verdicts the cases were written for; run
# 6 must have detected a mutant with the suite run first, in a process of the second target.
#
# The values of the cases are computed once and cached, so a shared process sends their mutants back to run alone
# against all tests. Runs 2 to 4 must give the verdict of the reference for every mutant (scripts/compare-reports.py);
# the reference must give the verdicts that the cases were written for; runs 2 and 3 must have stopped at a detection
# in a target before the last one at least once, without a run made again under xcodebuild.
#
#   scripts/verify-fixture-unit-order.sh <SIMULATOR-UDID> [additional run arguments...]
#
# The caller prepares the simulator (boot it first). Artifacts are placed in .build/unit-order/.
# Set XCMUTATE_BIN to use an executable that is already built; otherwise the script builds .build/debug/xcmutate.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: $0 <SIMULATOR-UDID> [run options...]" >&2
  exit 64
fi
UDID="$1"
shift

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)}"
OUT=.build/unit-order
mkdir -p "$OUT"

BIN="${XCMUTATE_BIN:-}"
if [[ -z "$BIN" ]]; then
  swift build --product xcmutate >/dev/null
  BIN=".build/debug/xcmutate"
fi

CASES=Fixtures/SampleApp/SampleApp/Units/UnitOrderCases.swift
run() {
  local name="$1" plan="$2"
  shift 2
  local start
  start=$(date +%s)
  echo "== $name: test plan $plan $*"
  "$BIN" run \
    --root Fixtures/SampleApp \
    --project Fixtures/SampleApp/SampleApp.xcodeproj \
    --scheme SampleAppUnitOrder \
    --test-plan "$plan" \
    --destination "id=$UDID" \
    --prepare "'$XCODEGEN' generate --quiet" \
    --work-dir ".build/mutator-work-unit-order" \
    --reporter text --reporter json --json-output "$OUT/$name.json" \
    "$@" \
    "$CASES"
  echo "$name finished in $(( $(date +%s) - start ))s"
}

run reference UnitOrder --shared-process off "$@"
run shared UnitOrder --shared-process "$@"
run reversed UnitOrderReversed --shared-process "$@"
run full UnitOrder --shared-process --confirm-kills full "$@"
CASES=Fixtures/SampleApp/SampleApp/Units/UnitFirstCases.swift
export TEST_RUNNER_XCMUTATE_UNIT_FIRST=1
run first-reference UnitOrder --shared-process off --select-tests reach "$@"
# The sessions of suites run first in a process of one target (first-suites-w<worker>-u<unit>) are kept in the work
# directory: those of this run only
rm -rf .build/mutator-work-unit-order/shared-process/first-suites-*
run first-shared UnitOrder --shared-process --select-tests reach "$@"
FIRST_SESSIONS="$(cd .build/mutator-work-unit-order/shared-process 2>/dev/null && ls -d first-suites-* 2>/dev/null | tr '\n' ' ' || true)"
unset TEST_RUNNER_XCMUTATE_UNIT_FIRST

STATUS=0
python3 - "$OUT" "$FIRST_SESSIONS" <<'EOF' || STATUS=1
import json, sys
out = sys.argv[1]
def load(name):
    with open(f"{out}/{name}.json") as f:
        return json.load(f)
failures = []
# The verdicts the cases were written for, by the marker on the line of the mutant
expected = {"O1": "Killed", "O2": "Killed", "O3": "Survived", "O4": "Killed"}
with open("Fixtures/SampleApp/SampleApp/Units/UnitOrderCases.swift") as f:
    markers = {number: line.split("@case ")[1].strip() for number, line in enumerate(f, 1) if "@case " in line}
reference = load("reference")
seen = set()
for result in reference["results"]:
    marker = markers.get(result["mutant"]["start"]["line"])
    seen.add(marker)
    if marker in expected and result["status"] != expected[marker]:
        failures.append(f"reference: {marker} is {result['status']}, expected {expected[marker]}")
for marker in expected:
    if marker not in seen:
        failures.append(f"reference: no mutant for {marker}")
for name in ("shared", "reversed"):
    breakdown = (load(name).get("durations") or {}).get("breakdown") or {}
    skipped = breakdown.get("unitLaunchesSkipped") or 0
    fallbacks = breakdown.get("unitFallbacks") or {}
    print(f"{name}: {breakdown.get('wholeSelectionMutants', 0)} mutants alone against all tests, {breakdown.get('wholeSelectionStopped', 0)} stopped at the first failing test, "
          f"{skipped} target launches skipped, runs made again under xcodebuild: {fallbacks or 'none'}")
    if skipped < 1:
        failures.append(f"{name}: no target launch was skipped after a detection in an earlier target")
    if fallbacks:
        failures.append(f"{name}: runs one target after another were made again under xcodebuild: {fallbacks}")
# The suites run first (UnitFirstCases.swift): the verdicts by marker and operator, in the reference, and in the run
# with shared processes a detection by the suite of the second target run first, in a process of that target
with open("Fixtures/SampleApp/SampleApp/Units/UnitFirstCases.swift") as f:
    first_markers = {number: line.split("@case ")[1].strip() for number, line in enumerate(f, 1) if "@case " in line}
first_expected = {("F1", "condition-constant"): "Killed", ("F1", "boundary"): "Survived", ("F1-return", "return-value"): "Killed",
                  ("F1-return", "arithmetic"): "Killed", ("F1-default", "return-value"): "NotReached"}
seen = set()
for result in load("first-reference")["results"]:
    key = (first_markers.get(result["mutant"]["start"]["line"]), result["mutant"]["operator"])
    seen.add(key)
    if key not in first_expected:
        failures.append(f"first-reference: no expectation for {key}")
    elif result["status"] != first_expected[key]:
        failures.append(f"first-reference: {key} is {result['status']}, expected {first_expected[key]}")
for key in first_expected:
    if key not in seen:
        failures.append(f"first-reference: no mutant for {key}")
for name in ("first-reference", "first-shared"):
    breakdown = (load(name).get("durations") or {}).get("breakdown") or {}
    print(f"{name}: {breakdown.get('firstRuns', 0)} mutants ran the suites that detected others of their declaration first, which detected {breakdown.get('firstRunDetected', 0)}")
    if (breakdown.get("firstRunDetected") or 0) < 1:
        failures.append(f"{name}: no mutant was detected by the suites run first")
sessions = sys.argv[2].split()
print(f"first-shared: sessions of suites run first in a process of one target: {' '.join(sessions) or 'none'}")
if "first-suites-w0-u1" not in sessions:
    failures.append("first-shared: the suites run first did not run in a process of the second target (first-suites-w0-u1)")
for failure in failures:
    print("FAIL: " + failure)
sys.exit(1 if failures else 0)
EOF
for name in shared reversed full first-shared; do
  reference=reference
  [[ $name == first-* ]] && reference=first-reference
  echo "== compare $reference with $name"
  python3 scripts/compare-reports.py "$OUT/$reference.json" "$OUT/$name.json" || STATUS=1
done
if [[ $STATUS -eq 0 ]]; then
  echo "unit order: the runs of both target orders, with --confirm-kills full and with suites run first agree with one process per mutant, stopped at a detection before the last target, and detected with suites run first in their own target"
else
  echo "unit order: FAILED (see above)"
fi
exit $STATUS
