#!/bin/bash
# Runs a group of the unit tests that need neither Xcode nor macOS, and checks that each of its suites ran.
#
#   scripts/portable-unit-tests.sh
#
# The job `linux` of .github/workflows/ci.yml runs it with each supported Linux toolchain, for an early result when no
# macOS runner is free. It does not replace `swift test` on macOS, which runs every test (the job `unit-tests`).
#
# The test target is built as a whole, so every file of Tests/MutatorCoreTests must compile on Linux; only the suites
# below run. What cannot compile there is wrapped in `#if canImport(…)` (the comparison with CryptoKit in
# PortableSHA256Tests).
# The group is checked three ways: each suite lists at least one test, the run reports as many tests as the suites
# list, and none of them failed or was skipped.
set -uo pipefail
cd "$(dirname "$0")/.."

# Suites that parse and rewrite sources in memory and write only to a temporary directory: no git, no xcrun, no
# xcodebuild, no simulator
SUITES=(
  StableKeyTests
  OperatorTests
  PositionTests
  NestingTests
  FlattenTests
  GateTests
  ShardTests
  PortableSHA256Tests
)

OUT=.build/portable-unit-tests
mkdir -p "$OUT"
pattern="^MutatorCoreTests\\.($(IFS='|'; echo "${SUITES[*]}"))/"
start=$(date +%s)

swift build --build-tests || { echo "portable-unit-tests: swift build --build-tests failed"; exit 1; }
built=$(date +%s)

swift test list --skip-build > "$OUT/list.txt" || { echo "portable-unit-tests: swift test list failed"; exit 1; }
status=0
for suite in "${SUITES[@]}"; do
  n=$(grep -c "^MutatorCoreTests\\.$suite/" "$OUT/list.txt")
  echo "portable-unit-tests: $suite: $n tests"
  if [ "$n" -eq 0 ]; then
    echo "portable-unit-tests: $suite lists no test (renamed, or no longer compiled here?)"
    status=1
  fi
done
listed=$(grep -cE "$pattern" "$OUT/list.txt")

swift test --skip-build --filter "$pattern" 2>&1 | tee "$OUT/test.log"
test_status=${PIPESTATUS[0]}
end=$(date +%s)

# Swift Testing ends with "Test run with N tests in M suites passed" (or "failed")
ran=$(grep -oE 'Test run with [0-9]+ tests? ' "$OUT/test.log" | tail -1 | grep -oE '[0-9]+')
skipped=$(grep -cE 'Test .* skipped(\.|:)' "$OUT/test.log")
echo "portable-unit-tests: listed $listed, ran ${ran:-none}, skipped $skipped, of $(wc -l < "$OUT/list.txt" | tr -d ' ') tests in the target"
echo "portable-unit-tests: build $((built - start))s, list and tests $((end - built))s"
if [ "$test_status" -ne 0 ]; then
  echo "portable-unit-tests: swift test exited with $test_status"
  status=1
fi
if [ "${ran:-}" != "$listed" ]; then
  echo "portable-unit-tests: the run reports ${ran:-no} tests, the suites list $listed"
  status=1
fi
if [ "$skipped" -ne 0 ]; then
  echo "portable-unit-tests: $skipped tests were skipped"
  status=1
fi
exit $status
