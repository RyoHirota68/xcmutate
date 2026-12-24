#!/bin/bash
# Checks --runner swiftpm against --runner xcodebuild on macOS (no simulator).
#
#   scripts/verify-swiftpm-runner.sh
#
# 1. Fixtures/LogicKit (XCTest and Swift Testing) with both runners: the same mutants and the same verdict for each.
# 2. A copy with cases that must give each kind of result with swift test: a crash in an XCTest test and in a Swift
#    Testing test (Crash), a loop that never ends (Timeout, and no test process left running afterwards), a mutant that
#    does not compile (CompileError, removed by one rebuild), assertions that fail (Killed, with the assertion's
#    message), survivors, and a library that ends the test process with exit(1) and no failed test (RunnerError,
#    whose detail names swift test and the Swift Testing test that did not end, and says what the process printed
#    last).
# 2b. On macOS, where XCTest's lines give the results: a test that prints a line like XCTest's own makes the run of a
#    mutant unreadable (RunnerError, not Killed); tests that print such lines without mutants make the run without
#    mutants and all later runs use --parallel; so do tests that pass only with a process of their own.
# 2c. A library that ends the test process with exit(0) or exit(1) in the middle of a test, under --parallel (on
#    macOS with --test-arg=--parallel and with --select-tests reach): RunnerError, not Survived or Killed.
#
# 3. LogicKit with --only-testing and with --skip-testing, of one suite and of a Swift Testing function with argument
#    labels, with both runners: the same verdicts, and the counts of tests that the baseline ran.
# 3b. --only-testing of a Swift Testing function outside a suite with --skip-testing of its name without parentheses:
#    swift test leaves the function out and the --only-testing value gets no warning testFilterUnmatched, since the
#    skip overlaps it; xcodebuild runs the function.
# 4. LogicKit with --workers 3: the verdicts of one worker, and a build directory of its own for each worker.
# 5. LogicKit with --select-tests reach with both runners: the same verdicts, the same tests that reach each
#    mutant, and the same narrowed selections.
# 6. --shared-process: LogicKit gives the verdicts of one process per mutant, in a shared process that the tool
#    started itself; the cases of step 2 give the same kinds of result there.
#
# On Linux (no xcodebuild, no Python) only the steps that need neither run, and the verdicts are compared with the
# counts that xcodebuild gives on macOS: LogicKit, --only-testing and --skip-testing, the cases of steps 2 and 2c,
# --workers 3, and the refusal of --shared-process and --select-tests reach, which are macOS only.
#
# Reports and logs go to .build/swiftpm-runner/; the cases of step 2 also keep the result files of every run of swift
# test (work-kinds/results/). On Linux, when those cases do not give the expected results, the end of the log of each
# run without a verdict is printed.
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
BIN="${XCMUTATE_BIN:-}"
OUT="$REPO/.build/swiftpm-runner"
if [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null || { echo "swift build failed"; exit 1; }
  BIN="$REPO/.build/debug/xcmutate"
fi
rm -rf "$OUT"
mkdir -p "$OUT"
failures=0
check() { if "$@"; then echo "  ok: $CHECK"; else echo "  FAILED: $CHECK"; failures=$((failures + 1)); fi; }
# The processes whose command line holds a path, other than this script's own commands
running() { ps -eo args | grep -F -- "$1" | grep -v -e "grep -F" -e "bash -c" -e "verify-swiftpm-runner" | wc -l | tr -d ' '; }

copy() {   # copy <name>: a git repository with Fixtures/LogicKit
  mkdir -p "$OUT/$1"
  cp -R "$REPO/Fixtures/LogicKit/." "$OUT/$1/"
  rm -rf "$OUT/$1/.build"
  git -C "$OUT/$1" init -q
  git -C "$OUT/$1" add -A
  git -C "$OUT/$1" -c user.name=check -c user.email=check@example.invalid commit -q -m fixture
}

summary_line() { grep -m1 -E '^  (Killed|Crash|Timeout|Survived)' "$1"; }

if [[ "$(uname)" == Linux ]]; then
  echo "== Linux: LogicKit"
  copy same
  (cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-swiftpm" --report "text:$OUT/swiftpm.txt" >"$OUT/swiftpm.log" 2>&1)
  CHECK="the counts of xcodebuild on macOS: Killed 18, Survived 5"
  check bash -c "summary_line() { grep -m1 -E '^  (Killed|Crash|Timeout|Survived)' \"\$1\"; }; [ \"\$(summary_line '$OUT/swiftpm.txt')\" = '  Killed 18, Survived 5, Ignored 1' ]"
  (cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --workers 3 --work-dir "$OUT/work-workers" --report "text:$OUT/workers.txt" >"$OUT/workers.log" 2>&1)
  CHECK="--workers 3: the same counts, a clone of the build for each worker"
  check bash -c "[ -d '$OUT/work-workers/DerivedData/SwiftPM-w2' ] && grep -q '^  Killed 18, Survived 5, Ignored 1' '$OUT/workers.txt'"
  # The tests that a run selects are the only ones that run: the baseline counts and the verdicts of xcodebuild on macOS
  for option in only:3:'Killed 6, Survived 3, NotReached 14, Ignored 1' skip:3:'Killed 14, Survived 8, NotReached 1, Ignored 1'; do
    IFS=: read -r name tests line <<<"$option"
    (cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-swiftpm" \
      --$name-testing LogicKitTests/SubtotalTests --report "text:$OUT/swiftpm-$name.txt" >"$OUT/swiftpm-$name.log" 2>&1)
    CHECK="--$name-testing LogicKitTests/SubtotalTests: the baseline ran $tests tests, $line (as on macOS)"
    check bash -c "grep -q 'baseline passed: $tests tests' '$OUT/swiftpm-$name.log' && grep -q '^  $line\$' '$OUT/swiftpm-$name.txt'"
  done
  CHECK="--shared-process and --select-tests reach are refused (exit code 64)"
  check bash -c "cd '$OUT/same' && ! '$BIN' run --package . --runner swiftpm --shared-process >/dev/null 2>&1; [ \$? -eq 0 ] && '$BIN' run --package . --runner swiftpm --select-tests reach 2>&1 | grep -q 'reach (macOS only)'"
  LINUX=1
fi

if [[ -z "${LINUX:-}" ]]; then
echo "== 1. LogicKit with xcodebuild and with swift test"
copy same
(cd "$OUT/same" && "$BIN" run --shared-process off --package . --scheme LogicKit --destination platform=macOS --work-dir "$OUT/work-xcodebuild" \
  --reporter json --json-output "$OUT/xcodebuild.json" >"$OUT/xcodebuild.log" 2>&1)
(cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-swiftpm" \
  --reporter json --json-output "$OUT/swiftpm.json" >"$OUT/swiftpm.log" 2>&1)
CHECK="the same mutants and the same verdicts (and at least one Killed and one Survived)"
check /usr/bin/python3 - "$OUT/xcodebuild.json" "$OUT/swiftpm.json" <<'PY'
import json, sys
a, b = ({r["mutant"]["key"]: r["status"] for r in json.load(open(p))["results"]} for p in sys.argv[1:3])
sys.exit(0 if a == b and "Killed" in a.values() and "Survived" in a.values() else 1)
PY

fi

echo "== 2. Each kind of result with swift test"
copy kinds
cat >"$OUT/kinds/Sources/LogicKit/Edge.swift" <<'SWIFT'
public enum Edge {
    public static func firstOrZero(_ values: [Int]) -> Int {
        values.isEmpty ? 0 : values[0]
    }
    public static func countUp(to limit: Int) -> Int {
        var i = 0
        while i < limit {
            i += 1
        }
        return i
    }
    public static func join(_ a: String, _ b: String) -> String {
        a + b
    }
    public static func head(_ values: [Int]) -> Int {
        values.count > 0 ? values[0] : -1
    }
}
SWIFT
cat >"$OUT/kinds/Tests/LogicKitTests/EdgeXCTests.swift" <<'SWIFT'
import LogicKit
import XCTest

final class EdgeXCTests: XCTestCase {
    func testFirstOrZero() {
        XCTAssertEqual(Edge.firstOrZero([]), 0)
        XCTAssertEqual(Edge.firstOrZero([7]), 7)
    }
    func testCountUp() {
        XCTAssertEqual(Edge.countUp(to: 3), 3)
    }
}
SWIFT
cat >"$OUT/kinds/Tests/LogicKitTests/EdgeTests.swift" <<'SWIFT'
import LogicKit
import Testing

@Test func headOfEmptyIsMinusOne() {
    #expect(Edge.head([]) == -1)
    #expect(Edge.head([4]) == 4)
}

@Test func joinConcatenates() {
    #expect(Edge.join("a", "b") == "ab")
}
SWIFT
# A library that ends the process when it is used wrongly, as some argument parsers do: with the condition negated,
# the test's valid name is refused and the test process exits with status 1 in the middle of the test, without a
# signal and without a failed test. No test is known to have failed, so the mutant gets no verdict
cat >"$OUT/kinds/Sources/LogicKit/Exit.swift" <<'SWIFT'
import Foundation

public enum NameCheck {
    public static func validated(_ name: String) -> String {
        if name.hasPrefix("-") {
            print("Invalid name '\(name)': it must not start with a dash")
            exit(1)
        }
        return name
    }
}
SWIFT
cat >"$OUT/kinds/Tests/LogicKitTests/ExitTests.swift" <<'SWIFT'
import LogicKit
import Testing

@Test func validNameIsKept() {
    #expect(NameCheck.validated("name") == "name")
}
SWIFT
git -C "$OUT/kinds" add -A
git -C "$OUT/kinds" -c user.name=check -c user.email=check@example.invalid commit -q -m edge
(cd "$OUT/kinds" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-kinds" --keep-results --enable-operator arithmetic \
  --enable-operator compound-assignment --timeout-constant 15 --reporter json --json-output "$OUT/kinds.json" \
  Sources/LogicKit/Edge.swift Sources/LogicKit/Exit.swift >"$OUT/kinds.log" 2>&1)
CHECK="no test process of the run is left after the timeout"
left="$(running "$OUT/work-kinds/DerivedData/SwiftPM/")"
check test "$left" = 0
if [[ -z "${LINUX:-}" ]]; then
status() { /usr/bin/python3 -c 'import json,sys; r=[x for x in json.load(open(sys.argv[1]))["results"] if x["mutant"]["start"]["line"]==int(sys.argv[2]) and x["mutant"]["operator"]==sys.argv[3] and x["mutant"]["file"].endswith(sys.argv[4])]; print(r[0]["status"] if r else "none")' "$OUT/kinds.json" "$1" "$2" "${3:-Edge.swift}"; }
CHECK="an XCTest test that crashes: Crash (ternary-swap of firstOrZero)"
check test "$(status 3 ternary-swap)" = Crash
CHECK="a Swift Testing test that crashes: Crash (boundary of head)"
check test "$(status 16 boundary)" = Crash
CHECK="a loop that never ends: Timeout (compound-assignment of countUp)"
check test "$(status 8 compound-assignment)" = Timeout
CHECK="String + String turned into -: CompileError, with the compiler's message, and one rebuild"
compile_status="$(status 13 arithmetic)"
check bash -c "[ '$compile_status' = CompileError ] && /usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d[\"durations\"][\"buildCount\"] == 2 and any(\"cannot be applied to two\" in (r.get(\"detail\") or \"\") for r in d[\"results\"]) else 1)' '$OUT/kinds.json'"
CHECK="a library that ends the test process with exit(1): RunnerError, naming swift test, the Swift Testing test that did not end and what it printed last (condition-negation of validated)"
check /usr/bin/python3 - "$OUT/kinds.json" <<'PY'
import json, sys
r = [x for x in json.load(open(sys.argv[1]))["results"]
     if x["mutant"]["file"].endswith("Exit.swift") and x["mutant"]["operator"] == "condition-negation"]
d = (r[0].get("detail") or "") if r else ""
print("    " + (r[0]["status"] if r else "none") + ": " + d[:300])
sys.exit(0 if r and r[0]["status"] == "RunnerError"
         and d.startswith("swift test exited with status 1 and no test failures were recorded; the Swift Testing process ended during ")
         and "validNameIsKept()" in d.split("; it printed last")[0]
         and "it printed last: \"Invalid name 'name': it must not start with a dash\";" in d and "/logs/mutant-" in d else 1)
PY
CHECK="a failing XCTest assertion: Killed, with its message (boundary of countUp)"
killed_status="$(status 7 boundary)"
check bash -c "[ '$killed_status' = Killed ] && grep -q 'XCTAssertEqual failed' '$OUT/kinds.json'"

fi
if [[ -n "${LINUX:-}" ]]; then
  CHECK="the cases with swift test: Killed 3, Crash 3, Timeout 1, CompileError 1, RunnerError 1 (the exit(1) case) (as on macOS)"
  before="$failures"
  check bash -c "grep -q '\"Crash\" : 3' '$OUT/kinds.json' && grep -q '\"Killed\" : 3' '$OUT/kinds.json' && grep -q '\"Timeout\" : 1' '$OUT/kinds.json' && grep -q '\"CompileError\" : 1' '$OUT/kinds.json' && grep -q '\"RunnerError\" : 1' '$OUT/kinds.json' && grep -q 'swift test exited with status 1 and no test failures were recorded; the Swift Testing process ended during [^;]*validNameIsKept()[^;]*; it printed last' '$OUT/kinds.json'"
  echo "    $(tr -d '\n ' <"$OUT/kinds.json" | grep -o '"counts":{[^}]*}')"
  grep -o '"detail" : "[^"]*exited with status[^"]*' "$OUT/kinds.json" | sed 's/^/    /' | cut -c1-300
  # A failure seen once in many runs (issue #161): the end of the log of each run of a mutant without a verdict, in
  # the job's log, which lasts longer than an artifact
  if [ "$failures" -gt "$before" ]; then
    grep -o 'log: [^";]*mutant-[0-9][^";]*\.log' "$OUT/kinds.json" | sed -e 's/^log: //' -e 's#\\/#/#g' | sort -u | while read -r log; do
      id="$(basename "$log" .log | sed -e 's/^mutant-//' -e 's/-run[0-9]*$//')"
      for run in "$(dirname "$log")/mutant-$id.log" "$(dirname "$log")/mutant-$id"-run*.log; do
        [ -f "$run" ] || continue
        echo "    -- the last 150 lines of $run"
        tail -n 150 "$run" | sed 's/^/      /'
      done
    done
  fi
fi

# With --parallel (Linux, --test-arg=--parallel, the run without mutants of --select-tests reach) SwiftPM records an
# XCTest test as passed when its process exits with status 0, also when a library ends it with exit(0) in the middle
# of the test, as one does after printing its help, and as failed when it exits with status 1 (exit(1) after an error
# message), without a line of XCTest that the test failed. The mutants that lead there get no verdict, not Survived or
# Killed
echo "== 2c. A library that ends the test process with exit(0) or exit(1) under --parallel"
copy exits
cat >"$OUT/exits/Sources/LogicKit/Help.swift" <<'SWIFT'
import Foundation

public enum Help {
    public static func handled(_ arguments: [String]) -> Int {
        if arguments.contains("--help") {
            print("usage: tool [--help]")
            exit(0)
        }
        return arguments.count
    }
    public static func checked(_ name: String) -> String {
        if name.isEmpty {
            print("error: a name is needed")
            exit(1)
        }
        return name
    }
}
SWIFT
cat >"$OUT/exits/Tests/LogicKitTests/HelpTests.swift" <<'SWIFT'
import LogicKit
import XCTest

final class HelpTests: XCTestCase {
    func testCountsArguments() {
        XCTAssertEqual(Help.handled(["a", "b"]), 2)
    }
    func testKeepsTheName() {
        XCTAssertEqual(Help.checked("n"), "n")
    }
}
SWIFT
git -C "$OUT/exits" add -A
git -C "$OUT/exits" -c user.name=check -c user.email=check@example.invalid commit -q -m exits
exit_modes="parallel"
[[ -z "${LINUX:-}" ]] && exit_modes="parallel reach"
for mode in $exit_modes; do
  if [[ "$mode" == reach ]]; then args=(--select-tests reach); elif [[ -z "${LINUX:-}" ]]; then args=(--test-arg=--parallel); else args=(); fi
  (cd "$OUT/exits" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-exits-$mode" ${args[@]+"${args[@]}"} \
    --reporter json --json-output "$OUT/exits-$mode.json" Sources/LogicKit/Help.swift >"$OUT/exits-$mode.log" 2>&1)
  CHECK="exit(0) and exit(1) in the middle of a test ($mode): RunnerError that names the test and what it printed last (condition-negation of both), Killed for return-value, Survived for condition-constant"
  # grep, not Python: Linux has no Python
  check bash -c "grep -q '\"RunnerError\" : 2' '$OUT/exits-$mode.json' && grep -q '\"Killed\" : 2' '$OUT/exits-$mode.json' && grep -q '\"Survived\" : 2' '$OUT/exits-$mode.json' && grep -qF \"XCTest's lines do not tell what ran (the process of HelpTests/testCountsArguments() ended before the test did, without a signal\" '$OUT/exits-$mode.json' && grep -qF 'it printed last: \\\"usage: tool [--help]\\\"' '$OUT/exits-$mode.json' && grep -qF \"XCTest's lines do not tell what ran (the process of HelpTests/testKeepsTheName() ended before the test did, without a signal\" '$OUT/exits-$mode.json' && grep -qF 'it printed last: \\\"error: a name is needed\\\"' '$OUT/exits-$mode.json'"
  grep -o '"detail" : "XCTest[^"]*' "$OUT/exits-$mode.json" | sed 's/^/    /' | cut -c1-300
done

if [[ -z "${LINUX:-}" ]]; then
if [[ -z "${LINUX:-}" ]]; then
# On macOS XCTest runs in one process and its lines give the results. A line that a test prints like XCTest's own
# (here a failure of the running test, followed by XCTest's own line that it passed) makes the run unreadable: no
# verdict. Read as they stand, the lines would say Killed
echo "== 2b. A test that prints a line like XCTest's own"
copy printing
cat >"$OUT/printing/Sources/LogicKit/Echo.swift" <<'SWIFT'
public enum Echo {
    public static func report(_ ok: Bool) -> Int {
        if !ok {
            print("Test Case '-[LogicKitTests.EchoTests testReport]' failed (0.001 seconds).")
        }
        return 1
    }
}
SWIFT
cat >"$OUT/printing/Tests/LogicKitTests/EchoTests.swift" <<'SWIFT'
import LogicKit
import XCTest

final class EchoTests: XCTestCase {
    func testReport() {
        XCTAssertEqual(Echo.report(true), 1)
    }
}
SWIFT
git -C "$OUT/printing" add -A
git -C "$OUT/printing" -c user.name=check -c user.email=check@example.invalid commit -q -m echo
(cd "$OUT/printing" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-printing" \
  --reporter json --json-output "$OUT/printing.json" Sources/LogicKit/Echo.swift >"$OUT/printing.log" 2>&1)
CHECK="a printed line like XCTest's own: RunnerError, saying why (negation-removal of report), and Killed for return-value"
check /usr/bin/python3 - "$OUT/printing.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))["results"]
def one(op):
    m = [x for x in r if x["mutant"]["operator"] == op]
    return m[0] if m else {"status": "none"}
printed, value = one("negation-removal"), one("return-value")
print("    " + printed["status"] + ": " + (printed.get("detail") or "")[:200])
sys.exit(0 if printed["status"] == "RunnerError" and (printed.get("detail") or "").startswith("XCTest's lines do not tell what ran (")
         and value["status"] == "Killed" else 1)
PY
# Tests that print such a line without any mutant: the run without mutants is made again with --parallel, and all
# later runs use --parallel at once
copy printing-always
cat >"$OUT/printing-always/Tests/LogicKitTests/LoudTests.swift" <<'SWIFT'
import XCTest

final class LoudTests: XCTestCase {
    func testLoud() {
        print("Test Case '-[LogicKitTests.LoudTests testLoud]' passed (0.001 seconds).")
    }
}
SWIFT
git -C "$OUT/printing-always" add -A
git -C "$OUT/printing-always" -c user.name=check -c user.email=check@example.invalid commit -q -m loud
(cd "$OUT/printing-always" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-printing-always" \
  --report "text:$OUT/printing-always.txt" Sources/LogicKit/Pricing.swift >"$OUT/printing-always.log" 2>&1)
CHECK="tests that always print such a line: the baseline is made again with --parallel, the mutants run with --parallel at once, and Killed for Pricing.swift"
check bash -c "grep -q \"the run without mutants in one process\" '$OUT/work-printing-always/logs/baseline.log' && ! grep -lq \"the run without mutants in one process\" '$OUT/work-printing-always/logs/'mutant-*.log && grep -q '^\\[1/' \$(ls '$OUT/work-printing-always/logs/'mutant-*.log | head -1) && grep -qE '^  Killed [1-9]' '$OUT/printing-always.txt'"
# Tests that pass only with a process of their own: one leaves state that another does not expect. The run without
# mutants fails in one process, runs again with --parallel and passes, and all later runs use --parallel
copy isolated
cat >"$OUT/isolated/Tests/LogicKitTests/IsolatedTests.swift" <<'SWIFT'
import XCTest

nonisolated(unsafe) var leftBehind = false

final class IsolatedTests: XCTestCase {
    func testA() { leftBehind = true }
    func testB() { XCTAssertFalse(leftBehind) }
}
SWIFT
git -C "$OUT/isolated" add -A
git -C "$OUT/isolated" -c user.name=check -c user.email=check@example.invalid commit -q -m isolated
(cd "$OUT/isolated" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-isolated" \
  --report "text:$OUT/isolated.txt" Sources/LogicKit/Pricing.swift >"$OUT/isolated.log" 2>&1)
CHECK="tests that pass only with a process of their own: the baseline runs again with --parallel and passes, and Killed for Pricing.swift"
check bash -c "grep -q 'the run without mutants in one process did not pass (IsolatedTests/testB()' '$OUT/work-isolated/logs/baseline.log' && grep -qE '^  Killed [1-9]' '$OUT/isolated.txt'"
fi

echo "== 3. --only-testing and --skip-testing"
# The last two name a Swift Testing function with argument labels, whose identifier in SwiftPM goes on with its
# source location (#289)
for filter in only:LogicKitTests/SubtotalTests skip:LogicKitTests/SubtotalTests \
  "only-labeled:LogicKitTests/DiscountTests/discountSteps(subtotal:expected:)" \
  "skip-labeled:LogicKitTests/DiscountTests/discountSteps(subtotal:expected:)"; do
  option="${filter%%:*}"; value="${filter#*:}"; flag="--${option%-labeled}-testing"
  (cd "$OUT/same" && "$BIN" run --shared-process off --package . --scheme LogicKit --destination platform=macOS --work-dir "$OUT/work-xcodebuild" \
    "$flag" "$value" --reporter json --json-output "$OUT/xcodebuild-$option.json" >"$OUT/xcodebuild-$option.log" 2>&1)
  (cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-swiftpm" \
    "$flag" "$value" --reporter json --json-output "$OUT/swiftpm-$option.json" >"$OUT/swiftpm-$option.log" 2>&1)
  CHECK="$flag $value: the same verdicts with both runners, and the baseline ran the same number of tests"
  check /usr/bin/python3 - "$OUT/xcodebuild-$option.json" "$OUT/swiftpm-$option.json" "$OUT/xcodebuild-$option.log" "$OUT/swiftpm-$option.log" <<'PY'
import json, re, sys
a, b = ({r["mutant"]["key"]: r["status"] for r in json.load(open(p))["results"]} for p in sys.argv[1:3])
counts = [re.search(r"baseline passed: (\d+) tests", open(p).read()) for p in sys.argv[3:5]]
sys.exit(0 if a == b and a and all(counts) and counts[0].group(1) == counts[1].group(1) else 1)
PY
done

echo "== 3b. --only-testing Target/f() with --skip-testing Target/f"
# swift test's pattern for LogicKitTests/freeCheck matches the function freeCheck(), so the skip leaves it out; with
# xcodebuild, -skip-testing:LogicKitTests/freeCheck does not (Xcode 27.2). Under swift test the --only-testing value
# lost its test to the skip, and is not reported as selecting no test (#330)
copy free
cat >"$OUT/free/Tests/LogicKitTests/FreeTests.swift" <<'SWIFT'
import Testing

@Test func freeCheck() {
    #expect(1 + 1 == 2)
}
SWIFT
git -C "$OUT/free" add -A
git -C "$OUT/free" -c user.name=check -c user.email=check@example.invalid commit -q -m "free function"
free_args=(--only-testing LogicKitTests/SubtotalTests --only-testing 'LogicKitTests/freeCheck()' --skip-testing LogicKitTests/freeCheck)
(cd "$OUT/free" && "$BIN" run --shared-process off --package . --scheme LogicKit --destination platform=macOS --work-dir "$OUT/work-free-xcodebuild" \
  "${free_args[@]}" --reporter json --json-output "$OUT/free-xcodebuild.json" >"$OUT/free-xcodebuild.log" 2>&1)
(cd "$OUT/free" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work-free-swiftpm" \
  "${free_args[@]}" --reporter json --json-output "$OUT/free-swiftpm.json" >"$OUT/free-swiftpm.log" 2>&1)
CHECK="the baseline ran freeCheck() with xcodebuild (4 tests) and left it out with swift test (3), which gives no testFilterUnmatched"
check /usr/bin/python3 - "$OUT/free-xcodebuild.log" "$OUT/free-swiftpm.log" "$OUT/free-swiftpm.json" <<'PY'
import json, re, sys
counts = [re.search(r"baseline passed: (\d+) tests", open(p).read()) for p in sys.argv[1:3]]
warnings = [w for w in json.load(open(sys.argv[3])).get("warnings", []) if w.get("kind") == "testFilterUnmatched"]
sys.exit(0 if all(counts) and [c.group(1) for c in counts] == ["4", "3"] and not warnings else 1)
PY

echo "== 4. --workers 3"
(cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --workers 3 --work-dir "$OUT/work-workers" \
  --reporter json --json-output "$OUT/workers.json" >"$OUT/workers.log" 2>&1)
CHECK="three workers give the verdicts of one, each with a clone of the build directory"
check bash -c "[ -d '$OUT/work-workers/DerivedData/SwiftPM-w1' ] && [ -d '$OUT/work-workers/DerivedData/SwiftPM-w2' ] && /usr/bin/python3 -c 'import json,sys; a,b=({r[\"mutant\"][\"key\"]: r[\"status\"] for r in json.load(open(p))[\"results\"]} for p in sys.argv[1:3]); sys.exit(0 if a == b else 1)' '$OUT/swiftpm.json' '$OUT/workers.json'"

echo "== 5. --select-tests reach"
(cd "$OUT/same" && "$BIN" run --shared-process off --package . --scheme LogicKit --destination platform=macOS --select-tests reach --work-dir "$OUT/work-xcodebuild" \
  --reporter json --json-output "$OUT/reach-xcodebuild.json" >"$OUT/reach-xcodebuild.log" 2>&1)
(cd "$OUT/same" && "$BIN" run --shared-process off --package . --runner swiftpm --select-tests reach --work-dir "$OUT/work-swiftpm" \
  --reporter json --json-output "$OUT/reach-swiftpm.json" >"$OUT/reach-swiftpm.log" 2>&1)
CHECK="the same verdicts, the same tests reaching each mutant and the same narrowed selections, some of them narrowed"
check /usr/bin/python3 - "$OUT/reach-xcodebuild.json" "$OUT/reach-swiftpm.json" <<'PY'
import json, sys
def facts(path):
    return {r["mutant"]["key"]: (r["status"], tuple(r.get("selectedTests") or []), tuple(sorted(r.get("coveredBy") or []))) for r in json.load(open(path))["results"]}
a, b = facts(sys.argv[1]), facts(sys.argv[2])
sys.exit(0 if a == b and any(v[1] for v in a.values()) else 1)
PY

echo "== 6. --shared-process"
(cd "$OUT/same" && "$BIN" run --package . --runner swiftpm --shared-process --work-dir "$OUT/work-shared" \
  --reporter json --json-output "$OUT/shared.json" >"$OUT/shared.log" 2>&1)
CHECK="LogicKit in shared processes: the verdicts of one process per mutant, in a process that the tool started (no xcodebuild)"
check /usr/bin/python3 - "$OUT/swiftpm.json" "$OUT/shared.json" <<'PY'
import json, sys
a, b = ({r["mutant"]["key"]: r["status"] for r in json.load(open(p))["results"]} for p in sys.argv[1:3])
shared = json.load(open(sys.argv[2]))["durations"]["sharedProcess"]
sys.exit(0 if a == b and shared["processes"] >= 1 and shared["directProcesses"] == shared["processes"] else 1)
PY
(cd "$OUT/kinds" && "$BIN" run --package . --runner swiftpm --shared-process --work-dir "$OUT/work-kinds-shared" --enable-operator arithmetic \
  --enable-operator compound-assignment --timeout-constant 15 --reporter json --json-output "$OUT/kinds-shared.json" \
  Sources/LogicKit/Edge.swift Sources/LogicKit/Exit.swift >"$OUT/kinds-shared.log" 2>&1)
CHECK="the cases of step 2 in shared processes: the same verdicts (crashes, timeout, compile error, kills), no test process left"
check bash -c "/usr/bin/python3 -c 'import json,sys; a,b=({r[\"mutant\"][\"key\"]: r[\"status\"] for r in json.load(open(p))[\"results\"]} for p in sys.argv[1:3]); sys.exit(0 if a == b else 1)' '$OUT/kinds.json' '$OUT/kinds-shared.json'"
left="$(running "$OUT/work-kinds-shared/DerivedData/")"
CHECK="no test process of the shared run is left"
check test "$left" = 0

fi

if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed (logs: $OUT)"
  exit 1
fi
echo "all checks of --runner swiftpm passed"
