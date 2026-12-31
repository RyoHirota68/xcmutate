#!/bin/bash
# Checks `--reuse`: a run that takes over results must give the same verdict for every mutant as a full run of
# the same state. Run on a copy of Fixtures/LogicKit (a Swift package, on macOS; no simulator) and, when a simulator
# is given, also on a copy of Fixtures/SampleApp (app-hosted tests; one source file, with --shared-process).
#
#   scripts/verify-reuse.sh [<SIMULATOR-UDID>]
#
# States, each run once with --reuse and once without, and compared with scripts/compare-reports.py:
#   1. nothing changed since the run that stored the results   → every Killed is taken over
#   2. a test file was added (it kills mutants that survived)   → every Killed is taken over, the survivors are run
#   3. an existing test file was changed (a test was removed)   → mutants killed by tests of that file are run again
#   4. product code was changed (a function was added)          → nothing is taken over
#
# Then, on a fresh copy of Fixtures/LogicKit with a test that takes its input from a helper declared in another file
# with tests (issue #658):
#   1. nothing changed                                          → every Killed is taken over
#   2. only the helper changed (the boundary mutant survives now) → nothing is taken over
#
# The copies live in .build/reuse-check (git repositories of their own); nothing in Fixtures/ is modified.
#
#   scripts/verify-reuse.sh --two-states
#
# runs instead the experiment of issue #303: whether keeping the latest results of two states in one work directory
# helps when switching between branches. On a copy of Fixtures/LogicKit it goes through a sequence of states (A, B,
# back to A and B, a removed killing test, an unreadable stored result, a changed helper, changed options, an unseen
# state C, an evicted state) and runs each three times: without --reuse (the reference), with --reuse and the tool's
# single store, and with --reuse and a two-entry store that scripts/reuse-two-states.py keeps outside the tool.
# Every verdict must equal the reference's, and the counts of results taken over must be as expected. The table goes
# to .build/reuse-check/reports/two-states.md. The tool itself is not changed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BIN="${XCMUTATE_BIN:-}"
if [[ -z "$BIN" ]]; then
  swift build --product xcmutate >/dev/null
  BIN="$ROOT/.build/debug/xcmutate"
fi
CHECK="$ROOT/.build/reuse-check"
UDID="${1:-}"
TWO_STATES=no
if [[ "$UDID" == "--two-states" ]]; then TWO_STATES=yes; UDID=""; fi
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)}"
rm -rf "$CHECK"
mkdir -p "$CHECK/reports"
FAILED=0
PROJECT=""
RUN_ARGS=()

copy() { # fixture directory name
  PROJECT="$1"
  cp -R "$ROOT/Fixtures/$1" "$CHECK/$1"
  rm -rf "$CHECK/$1/SampleApp.xcodeproj"
  cd "$CHECK/$1"
  git init -q
  git add -A
  git -c user.name=check -c user.email=check@example.invalid commit -qm "$1"
}
run() { # report name, extra arguments...
  local name="$PROJECT-$1"
  shift
  "$BIN" run --root . "${RUN_ARGS[@]}" --shared-process \
    --reporter json --json-output "$CHECK/reports/$name.json" "$@" > "$CHECK/reports/$name.log" 2>&1 || { echo "run $name failed; see $CHECK/reports/$name.log" >&2; exit 1; }
}
reused() { python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print((r.get('reuse') or {}).get('reusedCount', 0))" "$CHECK/reports/$PROJECT-$1.json"; }
killed() { python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print(r['counts'].get('Killed', 0))" "$CHECK/reports/$PROJECT-$1.json"; }
check() { # state, expected number of results taken over: all | some | none | <n>
  local state="$1" expected="$2"
  run "$state-full" --work-dir "$CHECK/work-$PROJECT-full"
  run "$state-reuse" --work-dir "$CHECK/work-$PROJECT-reuse" --reuse
  local count; count=$(reused "$state-reuse")
  local same=ok
  python3 "$ROOT/scripts/compare-reports.py" "$CHECK/reports/$PROJECT-$state-full.json" "$CHECK/reports/$PROJECT-$state-reuse.json" > "$CHECK/reports/$PROJECT-$state-compare.txt" || same=DIFFERENT
  local counted=ok
  case "$expected" in
    none) [[ "$count" -eq 0 ]] || counted="expected none" ;;
    some) [[ "$count" -gt 0 && "$count" -lt "$(killed "$state-full")" ]] || counted="expected some but not all" ;;
    all) [[ "$count" -eq "$(killed "$state-full")" ]] || counted="expected every Killed" ;;
    *) [[ "$count" -eq "$expected" ]] || counted="expected $expected" ;;
  esac
  echo "$PROJECT $state: $(grep -m1 'have the same verdict' "$CHECK/reports/$PROJECT-$state-compare.txt") [$same]; Killed $(killed "$state-full"), taken over $count [$counted]"
  [[ "$same" == ok && "$counted" == ok ]] || FAILED=1
}
store() { # the run that stores the results (nothing to take over yet)
  run "0-store" --work-dir "$CHECK/work-$PROJECT-reuse" --reuse
  STORED=$(killed "0-store")
  echo "$PROJECT 0-store: Killed $STORED, taken over $(reused 0-store)"
}
finish() {
  "$BIN" clean --work-dir "$CHECK/work-$PROJECT-full" >/dev/null 2>&1 || true
  "$BIN" clean --work-dir "$CHECK/work-$PROJECT-reuse" >/dev/null 2>&1 || true
}

# --- The two-state experiment (issue #303)
two_states() {
  copy LogicKit
  local base=(--package . --scheme LogicKit --destination 'platform=macOS')
  local helper="$ROOT/scripts/reuse-two-states.py" archive="$CHECK/two-states-archive" log="$CHECK/reports/two-states.jsonl"
  local commit=(git -c user.name=check -c user.email=check@example.invalid commit -q)
  # States, as tags of the copy: A, B and C differ in product code; the others are A with test-side changes. A has a
  # second test file, so that removing a test from the first leaves the Killed of the second to take over
  cat > Tests/LogicKitTests/ShippingBoundaryTests.swift <<'SWIFT'
import LogicKit
import Testing

@Suite struct ShippingBoundaryTests {
    @Test func freeFromThreeThousandAndForEmptyOrders() {
        #expect(Pricing.shipping(for: 3_000, itemCount: 1) == 0)
        #expect(Pricing.shipping(for: 2_999, itemCount: 1) == 500)
        #expect(Pricing.shipping(for: 100, itemCount: 0) == 0)
    }
}
SWIFT
  git add -A && "${commit[@]}" -m A && git tag A
  git checkout -qb state-b A
  printf '\nextension Pricing {\n    public static func isFree(_ amount: Int) -> Bool { amount == 0 }\n}\n' >> Sources/LogicKit/Pricing.swift
  "${commit[@]}" -am B && git tag B
  git checkout -qb state-c A
  printf '\nextension Pricing {\n    public static func isLarge(_ amount: Int) -> Bool { amount >= 10_000 }\n}\n' >> Sources/LogicKit/Pricing.swift
  "${commit[@]}" -am C && git tag C
  git checkout -qb state-a-killer A
  python3 - <<'PY'
p = "Tests/LogicKitTests/PricingTests.swift"
s = open(p).read()
start = s.index("    func testLinesWithoutQuantityAreIgnored()")
end = s.index("    func testTaxCountsTaxableLinesOnly()")
open(p, "w").write(s[:start] + s[end:])
PY
  "${commit[@]}" -am "A without a killing test" && git tag A-killer
  printf 'enum Samples {\n    static let amount = 1_200\n}\n' > Tests/LogicKitTests/Samples.swift
  git add -A && "${commit[@]}" -m "A with a helper" && git tag A-helper
  git checkout -q A
  : > "$log"

  # step, state, options (plain or other), what to do first, expected taken over: single, two-state. First: none;
  # corrupt (truncate the archived store of this state); probe (give the two-state arm the archived store made with
  # the plain options, so that the tool itself must refuse it, as it must refuse the single store, for the options)
  local steps=(
    "1-A A plain none none none"
    "2-B B plain none none none"
    "3-A-again A plain none none all"
    "4-B-again B plain none none all"
    "5-A-without-killer A-killer plain none none some"
    "6-A-unreadable-store A-killer plain corrupt all none"
    "7-A-changed-helper A-helper plain none none none"
    "8-A-without-killer-again A-killer plain none none all"
    "9-A-other-options A-killer other probe none none"
    "10-C-unseen C plain none none none"
    "11-B-evicted B plain none none none"
  )
  local line step state options first want_single want_two started fresh_wall single_wall pair_wall
  now() { python3 -c 'import time; print(time.time())'; }
  since() { python3 -c "import time; print(round(time.time() - $1, 1))"; }
  modified() { python3 -c "import os, sys; print(os.stat(sys.argv[1]).st_mtime_ns if os.path.exists(sys.argv[1]) else 'missing')" "$1"; }
  for line in "${steps[@]}"; do
    read -r step state options first want_single want_two <<< "$line"
    git checkout -q "$state"
    RUN_ARGS=("${base[@]}")
    # Another option for building and testing (skipping a test that does not exist): another environment
    if [[ "$options" == other ]]; then RUN_ARGS+=(--skip-testing LogicKitTests/NoSuchTests); fi
    started=$(now); run "$step-fresh" --work-dir "$CHECK/work-two-fresh"; fresh_wall=$(since "$started")
    local single_store="$CHECK/work-two-single/reuse/killed.json" state_store written_before
    written_before=$(modified "$single_store")
    started=$(now); run "$step-single" --work-dir "$CHECK/work-two-single" --reuse; single_wall=$(since "$started")
    if [[ "$first" == corrupt ]]; then python3 "$helper" corrupt "$archive" "$options" > "$CHECK/reports/$step-corrupt.json"; fi
    # The single store's run has just written the state of this tree; the two-entry store looks it up there. A run
    # that did not write it (interrupted, state leak) leaves the previous step's state: then the state is unknown
    state_store="$single_store"
    [[ "$(modified "$single_store")" != "$written_before" ]] || state_store="$CHECK/no-current-state.json"
    local lookup="$options"
    if [[ "$first" == probe ]]; then lookup=plain; fi
    python3 "$helper" before "$archive" "$CHECK/work-two-pair" "$state_store" "$lookup" > "$CHECK/reports/$step-before.json"
    started=$(now); run "$step-pair" --work-dir "$CHECK/work-two-pair" --reuse; pair_wall=$(since "$started")
    python3 "$helper" after "$archive" "$CHECK/work-two-pair" "$options" > "$CHECK/reports/$step-after.json"
    python3 - "$CHECK/reports" "$PROJECT-$step" "$step" "$want_single" "$want_two" "$fresh_wall" "$single_wall" "$pair_wall" "$ROOT/scripts/compare-reports.py" "$first" >> "$log" <<'PY'
import json, subprocess, sys
reports, name, step, want_single, want_two, fresh_wall, single_wall, pair_wall, compare, first = sys.argv[1:]
def report(kind): return json.load(open(f"{reports}/{name}-{kind}.json"))
def arm(kind, wall):
    r = report(kind)
    d = r["durations"]
    same = subprocess.run([sys.executable, compare, f"{reports}/{name}-fresh.json", f"{reports}/{name}-{kind}.json"],
                          capture_output=True, text=True).returncode == 0
    reuse = r.get("reuse") or {}
    return {"same": same, "reused": reuse.get("reusedCount", 0), "refusal": reuse.get("refusal"),
            "executed": d.get("executedMutants", 0), "buildSeconds": round(d.get("buildSeconds", 0), 1),
            "mutantSeconds": round(d.get("mutantPhaseSeconds") or d.get("mutantSeconds", 0), 1),
            "totalSeconds": round(d.get("totalSeconds", 0), 1), "wallSeconds": float(wall)}
fresh = report("fresh")
row = {"step": step, "mutants": len(fresh["results"]), "killed": fresh["counts"].get("Killed", 0),
       "fresh": arm("fresh", fresh_wall), "single": arm("single", single_wall), "pair": arm("pair", pair_wall),
       "want": {"single": want_single, "pair": want_two},
       "before": json.load(open(f"{reports}/{step}-before.json")), "after": json.load(open(f"{reports}/{step}-after.json"))}
def counted(value, want, killed):
    return {"none": value == 0, "some": 0 < value < killed, "all": value == killed and killed > 0}[want]
row["ok"] = row["single"]["same"] and row["pair"]["same"] and counted(row["single"]["reused"], want_single, row["killed"]) \
    and counted(row["pair"]["reused"], want_two, row["killed"])
if first == "probe":
    # Both arms were given a store of this state made with other options: the tool must refuse it for that reason
    options = "the tool, the toolchain, the runner or the options for building and testing differ from the earlier run"
    row["ok"] = row["ok"] and row["before"]["hit"] and row["single"]["refusal"] == options and row["pair"]["refusal"] == options
print(json.dumps(row))
PY
    if ! tail -1 "$log" | python3 -c "
import json, sys
r = json.loads(sys.stdin.read())
print(f\"{r['step']}: Killed {r['killed']}; taken over: single {r['single']['reused']}, two-state {r['pair']['reused']}; same verdicts: {r['single']['same']}, {r['pair']['same']} [{'ok' if r['ok'] else 'UNEXPECTED'}]\")
sys.exit(0 if r['ok'] else 1)"; then FAILED=1; fi
  done
  python3 - "$log" > "$CHECK/reports/two-states.md" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print("| Step | Mutants | Killed (fresh) | Taken over: single / two-state | Executed: fresh / single / two-state | Build s: fresh / single / two-state | Mutant phase s: fresh / single / two-state | Two-state lookup | Stored bytes: single / two-state | Same verdicts |")
print("|---|---|---|---|---|---|---|---|---|---|")
for r in rows:
    f, s, p, b, a = r["fresh"], r["single"], r["pair"], r["before"], r["after"]
    lookup = f"{'hit' if b['hit'] else 'miss: ' + b['reason']} ({b['lookupMs']} ms, {b['candidates']} archived)"
    print(f"| {r['step']} | {r['mutants']} | {r['killed']} | {s['reused']} / {p['reused']} | {f['executed']} / {s['executed']} / {p['executed']} | "
          f"{f['buildSeconds']} / {s['buildSeconds']} / {p['buildSeconds']} | {f['mutantSeconds']} / {s['mutantSeconds']} / {p['mutantSeconds']} | "
          f"{lookup} | {a['storeBytes']} / {a['archiveBytes']} | {'yes' if s['same'] and p['same'] else 'NO'}{'' if r['ok'] else ' (UNEXPECTED)'} |")
PY
  for arm in fresh single pair; do "$BIN" clean --work-dir "$CHECK/work-two-$arm" >/dev/null 2>&1 || true; done
  cat "$CHECK/reports/two-states.md"
  if [[ $FAILED -ne 0 ]]; then
    echo "verify-reuse --two-states: FAILED (reports in $CHECK/reports)"
    exit 1
  fi
  echo "verify-reuse --two-states: every run gave the same verdicts as the run without --reuse, and took over what was expected"
  exit 0
}
if [[ "$TWO_STATES" == yes ]]; then
  python3 "$ROOT/scripts/reuse-two-states.py" self-test
  two_states
fi

# --- LogicKit: a package, on macOS
copy LogicKit
RUN_ARGS=(--package . --scheme LogicKit --destination 'platform=macOS')
store
check "1-unchanged" all

cat > Tests/LogicKitTests/ShippingBoundaryTests.swift <<'SWIFT'
import LogicKit
import Testing

@Suite struct ShippingBoundaryTests {
    @Test func freeFromThreeThousandAndForEmptyOrders() {
        #expect(Pricing.shipping(for: 3_000, itemCount: 1) == 0)
        #expect(Pricing.shipping(for: 2_999, itemCount: 1) == 500)
        #expect(Pricing.shipping(for: 100, itemCount: 0) == 0)
    }
}
SWIFT
check "2-test-file-added" "$STORED"

# Remove one test from the existing test file: mutants that only it killed must come out as survivors
python3 - <<'PY'
p = "Tests/LogicKitTests/PricingTests.swift"
s = open(p).read()
start = s.index("    func testLinesWithoutQuantityAreIgnored()")
end = s.index("    func testTaxCountsTaxableLinesOnly()")
open(p, "w").write(s[:start] + s[end:])
PY
check "3-test-file-changed" some

cat >> Sources/LogicKit/Pricing.swift <<'SWIFT'

extension Pricing {
    public static func isFree(_ amount: Int) -> Bool { amount == 0 }
}
SWIFT
check "4-product-changed" none
finish

# --- LogicKit: a helper declared next to other tests (#658). The boundary of shipping is checked with the value of
# a helper that another file with tests declares; a change of that helper alone lets the mutant `>` survive
cd "$ROOT"
rm -rf "$CHECK/LogicKit"
copy LogicKit
PROJECT=LogicKit-mixed
cat > Tests/LogicKitTests/ShippingFromHelperTests.swift <<'SWIFT'
import LogicKit
import Testing

@Suite struct ShippingFromHelperTests {
    @Test func freeAtTheSampleAmount() {
        #expect(Pricing.shipping(for: freeShippingSample(), itemCount: 1) == 0)
    }
}
SWIFT
cat > Tests/LogicKitTests/SampleTests.swift <<'SWIFT'
import LogicKit
import Testing

@Suite struct SampleTests {
    @Test func emptyOrderHasNoSubtotal() {
        #expect(Pricing.subtotal([]) == 0)
    }
}

func freeShippingSample() -> Int { 3_000 }
SWIFT
store
check "1-unchanged" all
sed -i.bak 's/func freeShippingSample() -> Int { 3_000 }/func freeShippingSample() -> Int { 3_001 }/' Tests/LogicKitTests/SampleTests.swift
rm Tests/LogicKitTests/SampleTests.swift.bak
check "2-shared-helper-changed" none
finish

# --- SampleApp: app-hosted tests on a simulator, one source file
if [[ -n "$UDID" ]]; then
  copy SampleApp
  RUN_ARGS=(--project SampleApp.xcodeproj --scheme SampleApp --destination "id=$UDID" --only-testing SampleAppTests
            --prepare "'$XCODEGEN' generate --quiet" SampleApp/Operators/OperatorCases.swift)
  store
  check "1-unchanged" all

  cat > SampleAppTests/ReuseAddedTests.swift <<'SWIFT'
import Testing
@testable import SampleApp

@MainActor
@Suite struct ReuseAddedTests {
    @Test func unlinkedMasterHasNoVariant() {
        #expect(NewOperators.variantSetting(masterId: nil, settings: [:]) == .noVariant)
    }
}
SWIFT
  check "2-test-file-added" "$STORED"

  python3 - <<'PY'
p = "SampleAppTests/NewOperatorTests.swift"
s = open(p).read()
start = s.index("    @Test func o2CombineTested()")
end = s.index("    @Test func o3Conditions()")
open(p, "w").write(s[:start] + s[end:])
PY
  check "3-test-file-changed" some

  cat >> SampleApp/Operators/OperatorCases.swift <<'SWIFT'

extension NewOperators {
    static func isBlank(_ text: String) -> Bool { text.isEmpty }
}
SWIFT
  check "4-product-changed" none
  finish
fi

if [[ $FAILED -ne 0 ]]; then
  echo "verify-reuse: FAILED (reports in $CHECK/reports)"
  exit 1
fi
echo "verify-reuse: every state gave the same verdicts with and without --reuse"
