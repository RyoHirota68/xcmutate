#!/bin/bash
# Runs the unit tests that need neither Xcode nor macOS, and checks that they ran.
#
#   scripts/portable-unit-tests.sh
#
# The job `linux` of .github/workflows/ci.yml runs it with each supported Linux toolchain, for an early result when no
# macOS runner is free. It does not replace `swift test` on macOS, which runs every test (the job `unit-tests`).
#
# Every test of the test targets (MutatorCoreTests, ScriptTests and CommandTests) runs except the suites of EXCLUDED below, so a new
# suite runs here too unless it is added to that list. The test targets are built as a whole, so every file of Tests/
# must compile on Linux:
# what cannot is wrapped in `#if canImport(…)` or `#if os(macOS)` (the comparison with CryptoKit in
# PortableSHA256Tests, the test that compiles for Apple's SDKs). The tests that compile programs run `swiftc` from
# PATH here, and `xcrun swiftc` on macOS (`swiftcCommand` in TestSupport.swift). Some suites run Python scripts and
# git: python3 must be installed, and git must trust the clone (`safe.directory` in a container).
#
# The run is checked four ways: each excluded suite still lists tests (an entry that names nothing is stale), the run
# reports as many tests as the list holds without the excluded suites, and none of them failed or was skipped.
set -uo pipefail
cd "$(dirname "$0")/.."

# Suites that cannot run on Linux, with the reason
EXCLUDED=(
  # scripts/simulator-pool.py against a fake `xcrun simctl`, which needs macOS's plutil
  SimulatorPoolTests
)

OUT=.build/portable-unit-tests
mkdir -p "$OUT"
excluded="^(MutatorCoreTests|ScriptTests|CommandTests)\\.($(IFS='|'; echo "${EXCLUDED[*]}"))/"
start=$(date +%s)

swift build --build-tests || { echo "portable-unit-tests: swift build --build-tests failed"; exit 1; }
built=$(date +%s)

swift test list --skip-build > "$OUT/list.txt" || { echo "portable-unit-tests: swift test list failed"; exit 1; }
status=0
for suite in "${EXCLUDED[@]}"; do
  n=$(grep -cE "^(MutatorCoreTests|ScriptTests|CommandTests)\\.$suite/" "$OUT/list.txt")
  echo "portable-unit-tests: not run here: $suite ($n tests)"
  if [ "$n" -eq 0 ]; then
    echo "portable-unit-tests: the excluded suite $suite lists no test (renamed, or no longer compiled here?)"
    status=1
  fi
done
total=$(wc -l < "$OUT/list.txt" | tr -d ' ')
listed=$(grep -cvE "$excluded" "$OUT/list.txt")
# The tests that run, per suite (a test outside any suite counts under its own name)
grep -vE "$excluded" "$OUT/list.txt" | sed -E 's#^(MutatorCoreTests|ScriptTests|CommandTests)\.([^/]+)/.*#\2#' | sort | uniq -c \
  | awk '{ printf "portable-unit-tests: %s: %d tests\n", $2, $1 }'

swift test --skip-build --skip "$excluded" 2>&1 | tee "$OUT/test.log"
test_status=${PIPESTATUS[0]}
end=$(date +%s)

# Swift Testing ends with "Test run with N tests in M suites passed" (or "failed"). Where each test target runs in a
# process of its own (Swift 6.4 on Linux), there is one such line per target, so the counts of all of them add up.
ran=$(grep -oE 'Test run with [0-9]+ tests? ' "$OUT/test.log" | grep -oE '[0-9]+' | awk '{ n += $1 } END { if (NR) print n }')
skipped=$(grep -cE 'Test .* skipped(\.|:)' "$OUT/test.log")
echo "portable-unit-tests: listed $listed, ran ${ran:-none}, skipped $skipped, of $total tests in the target"
echo "portable-unit-tests: build $((built - start))s, list and tests $((end - built))s"
if [ "$test_status" -ne 0 ]; then
  echo "portable-unit-tests: swift test exited with $test_status"
  status=1
fi
if [ "${ran:-}" != "$listed" ]; then
  echo "portable-unit-tests: the run reports ${ran:-no} tests, the list holds $listed without the excluded suites"
  status=1
fi
if [ "$skipped" -ne 0 ]; then
  echo "portable-unit-tests: $skipped tests were skipped:"
  grep -E 'Test .* skipped(\.|:)' "$OUT/test.log"
  status=1
fi
exit $status
