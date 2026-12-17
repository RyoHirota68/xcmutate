#!/bin/bash
# Checks the experimental commands for pull requests that change only tests, `test-scope` and `compare`, on
# Fixtures/Impact, a package on macOS, in a temporary git repository (the runs need commits of their own):
#
#   1. a run of whole files writes an impact map;
#   2. a change that adds an assertion to PriceTests and leaves production code alone: run --since selects nothing,
#      test-scope selects PriceTests and, from the map, Price.swift only;
#   3. runs of Price.swift with the tests before and after the change: compare reports the boundary mutant as added
#      detection, by a selected test;
#   4. the same comparison with Price.swift changed in between: unavailable, not added;
#   5. a changed test helper and a suite that the map does not know: the fallback to every file, with the reasons.
#
#   scripts/verify-test-scope.sh
set -uo pipefail
# A run without a --shared-process option decides by itself whether to use shared processes (auto, the default). This
# check expects one test process per mutant unless its arguments ask for shared processes or --launch-directly.
one_process_unless_asked() { local a; for a in "$@"; do case "$a" in --shared-process*|--launch-directly) return 0 ;; esac; done; printf '%s\n' --shared-process off; }
cd "$(dirname "$0")/.."
REPO="$PWD"
BIN="${XCMUTATE_BIN:-}"
if [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null || { echo "swift build failed"; exit 1; }
  BIN="$REPO/.build/debug/xcmutate"
fi
OUT="$REPO/.build/test-scope"
rm -rf "$OUT"
mkdir -p "$OUT"
PROJECT="$OUT/Shop"
cp -R "$REPO/Fixtures/Impact" "$PROJECT"
rm -rf "$PROJECT/.build"
git_() { git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid "$@"; }
git_ init -q -b main && git_ add -A && git_ commit -q -m base
failures=0
check() {   # check <description> <command...>
  local what="$1"
  shift
  if "$@"; then echo "  ok: $what"; else echo "  FAILED: $what"; failures=$((failures + 1)); fi
}
run() {   # run <label> [options...]
  local label="$1"
  shift
  (cd "$PROJECT" && "$BIN" run --package . --scheme Shop --destination 'platform=macOS' --no-caffeinate --work-dir "$OUT/work" \
      --reporter json --json-output "$OUT/$label.json" $(one_process_unless_asked "$@") "$@") >"$OUT/$label.log" 2>&1
}
scope() {   # scope <label> [options...]
  local label="$1"
  shift
  (cd "$PROJECT" && "$BIN" test-scope --format json "$@") >"$OUT/$label.json" 2>"$OUT/$label.log"
}
json() { /usr/bin/python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print($2)" "$OUT/$1.json"; }
seconds() { /usr/bin/python3 -c "import time; print(time.time())"; }

echo "== 1. the map of a run of whole files"
start=$(seconds)
run nightly --select-tests reach --write-impact-map "$OUT/map.json"
check "the run passes and writes the map" test -s "$OUT/map.json"
echo "  (run of whole files with the map: $(/usr/bin/python3 -c "print(round($(seconds) - $start))") s)"

echo "== 2. a change that only adds an assertion"
git_ switch -q -c tests
sed -i '' 's/XCTAssertEqual(Price.discounted(50), 50) }/XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(100), 100) }/' "$PROJECT/Tests/ShopTests/PriceTests.swift"
git_ commit -q -am "check the total of 100"
check "list --since selects no production line" \
  test "$(cd "$PROJECT" && "$BIN" list --since main 2>/dev/null | tail -1)" = "0 mutants, 0 ignored, 0 files"
scope scope --since main --impact-map "$OUT/map.json"
check "test-scope selects PriceTests and, from the map, Price.swift only" \
  test "$(json scope "r['plan']['tests'], r['plan']['files'], r['plan']['basis']")" = "['ShopTests/PriceTests'] ['Sources/Shop/Price.swift'] map"
check "it says that Cart.swift is left out because no selected suite reached it" \
  test "$(json scope "any('1 of 2 production files are left out' in o for o in r['plan']['omissions'])")" = "True"
scope explicit --since main --impact-map "$OUT/map.json" --test ShopTests/CartTests
check "with --test, the given tests are used and compared with the changed files" \
  test "$(json explicit "r['plan']['tests'], r['plan']['files'], r['plan']['notGiven'], r['plan']['notChanged']")" = "['ShopTests/CartTests'] ['Sources/Shop/Cart.swift'] ['ShopTests/PriceTests'] ['ShopTests/CartTests']"

echo "== 3. the tests before and after the change, on the same Price.swift"
git_ switch -q --detach main
start=$(seconds)
run before Sources/Shop/Price.swift
git_ switch -q tests
run after Sources/Shop/Price.swift
echo "  (two runs of Price.swift: $(/usr/bin/python3 -c "print(round($(seconds) - $start))") s)"
BOUNDARY="Sources/Shop/Price.swift::Price.discounted(_:)::boundary"
check "the boundary mutant survives the tests before the change and is killed after it" \
  test "$(json before "[x['status'] for x in r['results'] if x['mutant']['key'].startswith('$BOUNDARY')]")$(json after "[x['status'] for x in r['results'] if x['mutant']['key'].startswith('$BOUNDARY')]")" = "['Survived']['Killed']"
(cd "$PROJECT" && "$BIN" compare "$OUT/before.json" "$OUT/after.json" --test ShopTests/PriceTests --format json) >"$OUT/compare.json" 2>"$OUT/compare.log"
check "compare: one added detection, by a selected test, and nothing unavailable" \
  test "$(json compare "r['counts']['added'], r['counts']['unavailable'], r['counts']['unmatched'], [e['key'].startswith('$BOUNDARY') and e['bySelectedTest'] for e in r['entries'] if e['outcome'] == 'added']")" = "1 0 0 [True]"

echo "== 4. production code changed between the two runs"
sed -i '' 's/items.isEmpty ? 0 : items.reduce(0, +)/items.isEmpty ? 0 : items.reduce(0) { $0 + $1 }/' "$PROJECT/Sources/Shop/Price.swift"
git_ commit -q -am "rewrite total"
run changed Sources/Shop/Price.swift
(cd "$PROJECT" && "$BIN" compare "$OUT/before.json" "$OUT/changed.json" --format json) >"$OUT/compare-changed.json" 2>"$OUT/compare-changed.log"
check "compare: no added detection; the mutants of Price.swift are unavailable or unmatched, with the reason" \
  test "$(json compare-changed "r['counts']['added'], r['counts']['unavailable'] > 0, all('differs' in (e['reason'] or '') for e in r['entries'] if e['outcome'] == 'unavailable')")" = "0 True True"
git_ reset -q --hard HEAD~1

echo "== 5. a changed helper and a suite that the map does not know"
echo "func moreItems() -> [Int] { [4] }" >>"$PROJECT/Tests/ShopTests/Helpers.swift"
cat >"$PROJECT/Tests/ShopTests/BulkTests.swift" <<'EOF'
import XCTest
@testable import Shop

final class BulkTests: XCTestCase {
    func testBulk() { XCTAssertEqual(Price.discounted(200), 190) }
}
EOF
scope fallback --since main --impact-map "$OUT/map.json"
check "the fallback: every file, the whole target for the helper, and both reasons" \
  test "$(json fallback "r['plan']['basis'], r['plan']['files'], 'ShopTests' in r['plan']['tests'], any('Helpers.swift' in x for x in r['plan']['fallbackReasons']), any('BulkTests is not in the map' in x for x in r['plan']['fallbackReasons'])")" = "fallback ['Sources/Shop/Cart.swift', 'Sources/Shop/Price.swift'] True True True"
scope nomap --since main
check "without a map: the fallback, and the reason" \
  test "$(json nomap "r['plan']['basis'], any('no impact map' in x for x in r['plan']['fallbackReasons'])")" = "fallback True"

"$BIN" clean --work-dir "$OUT/work" >/dev/null 2>&1 || true
if [ "$failures" -gt 0 ]; then echo "$failures test-scope check(s) failed (logs: $OUT)"; exit 1; fi
echo "all test-scope checks passed"
