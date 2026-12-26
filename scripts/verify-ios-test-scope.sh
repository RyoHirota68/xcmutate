#!/bin/bash
# Checks the experimental commands for pull requests that change only tests, `test-scope` and `compare`, and the
# action's test-only-pull-requests: compare, on an iOS app that hosts its tests, on a simulator. The app is a
# disposable git repository adapted from Fixtures/SampleApp (its project settings and its two unit-test targets of
# Fixtures/SampleApp/Units.xctestplan, one XCTest and one Swift Testing), cut down to three production files:
#
#   SampleApp/Pricing/Shipping.swift              (app)    shipsFree(total:) is `total > 50`
#   Packages/SampleKit/Sources/SampleKit/Discount.swift (local package) rate(price:) is `price >= 512 ? 10 : 0`
#   SampleApp/Pricing/Receipt.swift               (app)    reached only by ReceiptTests, which no commit changes
#
# Both test targets have a suite named PricingTests. The XCTest one (SampleAppUnitATests) checks free shipping on
# both sides of 50 and only calls the discount at 512; the Swift Testing one (SampleAppUnitBTests, a parameterized
# @Test) checks the discount on both sides of 512 and only calls free shipping at 50. The commits:
#
#   main      the tests above; the boundary mutants of both thresholds survive
#   boundary  tests only: the XCTest suite asserts free shipping at 50, the Swift Testing one adds the argument 512
#   weakened  tests only, on boundary: the assertion at 50 becomes a call and the argument 512 is removed (512 and 50
#             are still reached, by the suite of the other target)
#   changed   on boundary, Shipping.swift gains a function (the negative control: production code changed)
#
# The cases:
#   1. a run of whole files writes an impact map; test-scope on boundary (since main) and on weakened (since
#      boundary) selects both PricingTests suites and, from the map, Shipping.swift and Discount.swift only (the map
#      records both as reached by an unknown suite, a known issue, #519: reported, not counted as a failure)
#   2. on each of main, boundary and weakened: a run scoped as test-scope says (--only-testing both suites) and a run of
#      every test, on the same files with the same options; both baselines pass, and the verdicts of each mutant agree
#   3. compare of the scoped runs: main → boundary adds exactly the two boundary mutants, boundary → weakened loses
#      exactly them, an unrelated detection (the ternary of fee(total:)) stays kept; compare of the runs of every test
#      gives the same added and lost keys
#   4. credit: with --test of one target's PricingTests, its boundary mutant is detected by a selected test, and the
#      boundary mutant that the other target's PricingTests detects is not (a known issue, #519: reported, not
#      counted as a failure)
#   5. a changed production file between the runs: no added detection in it, its mutants unavailable with the reason;
#      the boundary mutant of the unchanged Discount.swift is still added. Runs that selected tests differently
#      (every test before, the scoped selection after): nothing added, every mutant unavailable with the reason
#   6. the action, locally (action/run.sh, compare-tests.py, result.sh, with the environment of a pull_request event):
#      the pull request of boundary with the map (partial, 2 of 3 files, the two added keys, the last step passes);
#      the pull request of weakened into boundary with the map and fail-on-lost (the map not used, every file, lost 2,
#      the last step fails); a malformed accepted file with fail-on-lost (the run fails with exit code 1, the
#      comparison is incomplete; the last step fails, and nothing says passed)
#
#   scripts/verify-ios-test-scope.sh <SIMULATOR-UDID>     (a booted simulator of its own; 10 to 20 minutes)
#
# Set XCMUTATE_BIN to use an executable that is already built; otherwise the script builds .build/debug/xcmutate.
# Artifacts are placed in .build/ios-test-scope (each run's report and log, the comparisons, timings.txt).
set -uo pipefail
if [[ $# -ne 1 ]]; then echo "usage: $0 <SIMULATOR-UDID>" >&2; exit 64; fi
UDID="$1"
cd "$(dirname "$0")/.."
REPO="$PWD"
BIN="${XCMUTATE_BIN:-}"
if [[ -z "$BIN" ]]; then
  swift build --product xcmutate >/dev/null || { echo "swift build failed"; exit 1; }
  BIN="$REPO/.build/debug/xcmutate"
fi
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo /opt/homebrew/bin/xcodegen)}"
OUT="$REPO/.build/ios-test-scope"
rm -rf "$OUT"
mkdir -p "$OUT"
PROJECT="$OUT/App"
TIMES="$OUT/timings.txt"
: >"$TIMES"
START=$SECONDS
failures=0
check() {   # check <description> <command...>
  local what="$1"
  shift
  if "$@"; then echo "  ok: $what"; else echo "  FAILED: $what"; failures=$((failures + 1)); fi
}
fatal() { echo "FAILED: $*"; echo "(logs: $OUT)"; exit 1; }
git_() { git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid "$@"; }

SHIPPING=SampleApp/Pricing/Shipping.swift
DISCOUNT=Packages/SampleKit/Sources/SampleKit/Discount.swift
RECEIPT=SampleApp/Pricing/Receipt.swift
A_SUITE=SampleAppUnitATests/PricingTests
B_SUITE=SampleAppUnitBTests/PricingTests

# ---- the disposable app
mkdir -p "$PROJECT"/{SampleApp/App,SampleApp/Pricing,SampleAppUnitATests,SampleAppUnitBTests,Packages/SampleKit/Sources/SampleKit}
cp "$REPO/Fixtures/SampleApp/Packages/SampleKit/Package.swift" "$PROJECT/Packages/SampleKit/Package.swift"
cat >"$PROJECT/project.yml" <<'EOF'
# Adapted from Fixtures/SampleApp/project.yml: the app, its local package and the two unit-test targets of Units.xctestplan
name: SampleApp
options:
  bundleIdPrefix: dev.xcmutate
  deploymentTarget:
    iOS: "18.0"
settings:
  base:
    SWIFT_VERSION: "6.0"
    CODE_SIGN_STYLE: Manual
    CODE_SIGN_IDENTITY: "-"
    DEVELOPMENT_TEAM: ""
    ENABLE_USER_SCRIPT_SANDBOXING: YES
packages:
  SampleKit:
    path: Packages/SampleKit
targets:
  SampleApp:
    type: application
    platform: iOS
    sources:
      - path: SampleApp
    dependencies:
      - package: SampleKit
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: dev.xcmutate.SampleApp
        GENERATE_INFOPLIST_FILE: YES
        INFOPLIST_KEY_UILaunchScreen_Generation: YES
        INFOPLIST_KEY_UIApplicationSceneManifest_Generation: YES
        SWIFT_DEFAULT_ACTOR_ISOLATION: MainActor
        SWIFT_APPROACHABLE_CONCURRENCY: YES
  SampleAppUnitATests:
    type: bundle.unit-test
    platform: iOS
    sources:
      - path: SampleAppUnitATests
    dependencies:
      - target: SampleApp
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: dev.xcmutate.SampleAppUnitATests
        GENERATE_INFOPLIST_FILE: YES
  SampleAppUnitBTests:
    type: bundle.unit-test
    platform: iOS
    sources:
      - path: SampleAppUnitBTests
    dependencies:
      - target: SampleApp
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: dev.xcmutate.SampleAppUnitBTests
        GENERATE_INFOPLIST_FILE: YES
schemes:
  SampleAppUnits:
    build:
      targets:
        SampleApp: all
        SampleAppUnitATests: [test]
        SampleAppUnitBTests: [test]
    test:
      config: Debug
      gatherCoverageData: false
      targets:
        - SampleAppUnitATests
        - SampleAppUnitBTests
EOF
cat >"$PROJECT/xcmutate.yml" <<'EOF'
# The entry point of the app is left out, so that a run of whole files mutates the three files of the pricing
exclude:
  - "SampleApp/App/**"
EOF
printf 'xcuserdata/\n*.xcresult\n' >"$PROJECT/.gitignore"
cat >"$PROJECT/SampleApp/App/SampleApp.swift" <<'EOF'
import SwiftUI

@main
struct SampleApp: App {
    var body: some Scene {
        WindowGroup { Text("Shop") }
    }
}
EOF
cat >"$PROJECT/$SHIPPING" <<'EOF'
import SampleKit

/// Free shipping from a price threshold.
enum Shipping {
    static func shipsFree(total: Int) -> Bool {
        total > 50
    }

    static func fee(total: Int) -> Int {
        shipsFree(total: total) ? 0 : 5
    }

    /// The discount of the local package, for the tests of the app.
    static func discountRate(price: Int) -> Int {
        Discount.rate(price: price)
    }
}
EOF
cat >"$PROJECT/$RECEIPT" <<'EOF'
enum Receipt {
    static func label(count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }
}
EOF
cat >"$PROJECT/$DISCOUNT" <<'EOF'
/// Ten percent off from a price of 512.
public enum Discount {
    public static func rate(price: Int) -> Int {
        price >= 512 ? 10 : 0
    }
}
EOF
cat >"$PROJECT/SampleAppUnitATests/PricingTests.swift" <<'EOF'
import XCTest
@testable import SampleApp

/// The XCTest suite: free shipping on both sides of 50. It only calls the discount at 512, which the suite of the
/// same name in SampleAppUnitBTests checks.
@MainActor
final class PricingTests: XCTestCase {
    func testShipsFree() {
        XCTAssertTrue(Shipping.shipsFree(total: 120))
        XCTAssertFalse(Shipping.shipsFree(total: 10))
        _ = Shipping.shipsFree(total: 50)
    }

    func testFee() {
        XCTAssertEqual(Shipping.fee(total: 10), 5)
        XCTAssertEqual(Shipping.fee(total: 120), 0)
    }

    func testDiscountReached() {
        _ = Shipping.discountRate(price: 512)
    }
}
EOF
cat >"$PROJECT/SampleAppUnitATests/ReceiptTests.swift" <<'EOF'
import XCTest
@testable import SampleApp

@MainActor
final class ReceiptTests: XCTestCase {
    func testLabel() {
        XCTAssertEqual(Receipt.label(count: 1), "1 item")
        XCTAssertEqual(Receipt.label(count: 3), "3 items")
    }
}
EOF
cat >"$PROJECT/SampleAppUnitBTests/PricingTests.swift" <<'EOF'
import Testing
@testable import SampleApp

/// The Swift Testing suite: the discount on both sides of 512, with parameterized tests. It only calls free shipping
/// at 50, which the suite of the same name in SampleAppUnitATests checks.
@MainActor
@Suite struct PricingTests {
    @Test(arguments: [1000, 600])
    func discounted(price: Int) {
        #expect(Shipping.discountRate(price: price) == 10)
    }

    @Test(arguments: [10, 200])
    func fullPrice(price: Int) {
        #expect(Shipping.discountRate(price: price) == 0)
    }

    @Test func shippingReached() {
        _ = Shipping.shipsFree(total: 50)
    }
}
EOF
(cd "$PROJECT" && "$XCODEGEN" generate --quiet) || fatal "xcodegen generate"
git_ init -q -b main && git_ add -A && git_ commit -q -m base || fatal "git commit"
# boundary: the exact boundaries, each asserted in one target
git_ switch -q -c boundary
sed -i '' 's/        _ = Shipping.shipsFree(total: 50)/        XCTAssertFalse(Shipping.shipsFree(total: 50))/' "$PROJECT/SampleAppUnitATests/PricingTests.swift"
sed -i '' 's/@Test(arguments: \[1000, 600\])/@Test(arguments: [1000, 600, 512])/' "$PROJECT/SampleAppUnitBTests/PricingTests.swift"
[[ "$(git_ diff --stat | tail -1)" == *"2 files changed"* ]] || fatal "boundary: the tests did not change: $(git_ diff --stat)"
git_ commit -q -am "Assert the boundaries" || fatal "git commit"
# weakened: the assertion at 50 becomes a call, the argument 512 is removed
git_ switch -q -c weakened
sed -i '' 's/        XCTAssertFalse(Shipping.shipsFree(total: 50))/        _ = Shipping.shipsFree(total: 50)/' "$PROJECT/SampleAppUnitATests/PricingTests.swift"
sed -i '' 's/@Test(arguments: \[1000, 600, 512\])/@Test(arguments: [1000, 600])/' "$PROJECT/SampleAppUnitBTests/PricingTests.swift"
[[ "$(git_ diff --stat | tail -1)" == *"2 files changed"* ]] || fatal "weakened: the tests did not change: $(git_ diff --stat)"
git_ commit -q -am "Weaken the boundaries" || fatal "git commit"
# changed: production code changed after boundary
git_ switch -q -c changed boundary
cat >>"$PROJECT/$SHIPPING" <<'EOF'

extension Shipping {
    static var threshold: Int { 50 }
}
EOF
git_ commit -q -am "Change Shipping.swift" || fatal "git commit"
git_ switch -q main

# ---- helpers
run() {   # run <label> <options...> -- <files...>: a run of the current commit, its seconds recorded in timings.txt
  local label="$1" s=$SECONDS rc
  shift
  (cd "$PROJECT" && "$BIN" run --project SampleApp.xcodeproj --scheme SampleAppUnits --destination "id=$UDID" --no-caffeinate \
      --shared-process off --work-dir "$OUT/work" --reporter json --json-output "$OUT/$label.json" "$@") >"$OUT/$label.log" 2>&1
  rc=$?
  echo "$label $((SECONDS - s)) s (exit $rc, $(git_ rev-parse --short HEAD))" >>"$TIMES"
  echo "  $label: exit $rc, $((SECONDS - s)) s"
  return $rc
}
py() {   # py <expression> [labels...]: evaluates the expression with r[0], r[1], ... the JSON files $OUT/<label>.json
  local expression="$1"
  shift
  /usr/bin/python3 - "$expression" "$OUT" "$@" <<'PY'
import json, sys
expression, out, labels = sys.argv[1], sys.argv[2], sys.argv[3:]
r = [json.load(open(f"{out}/{label}.json")) for label in labels]
def verdicts(report, files):   # stable key -> status, for the mutants of these files
    return {x["mutant"]["key"]: x["status"] for x in report["results"] if x["mutant"]["key"].split("::")[0] in files}
def boundary(report, file):    # the stable key of the boundary mutant of the threshold of a file
    keys = [x["mutant"]["key"] for x in report["results"] if x["mutant"]["key"].startswith(file + "::") and x["mutant"]["key"].split("::")[2] == "boundary"]
    assert len(keys) == 1, keys
    return keys[0]
def keys(comparison, outcome):
    return sorted(e["key"] for e in comparison["entries"] if e["outcome"] == outcome)
def entry(comparison, key):
    return next(e for e in comparison["entries"] if e["key"] == key)
print(eval(expression))
PY
}
compare() {   # compare <label> <before> <after> [--test ...]
  local label="$1" before="$2" after="$3"
  shift 3
  (cd "$PROJECT" && "$BIN" compare "$OUT/$before.json" "$OUT/$after.json" --format json "$@") >"$OUT/$label.json" 2>"$OUT/$label.log"
  (cd "$PROJECT" && "$BIN" compare "$OUT/$before.json" "$OUT/$after.json" "$@") >"$OUT/$label.txt" 2>&1
}
scope() {   # scope <label> [options...]
  local label="$1"
  shift
  (cd "$PROJECT" && "$BIN" test-scope --format json "$@") >"$OUT/$label.json" 2>"$OUT/$label.log"
}

echo "== 1. the impact map of a run of whole files, and test-scope"
run map-run --select-tests reach --write-impact-map "$OUT/map.json" || fatal "the run of whole files failed: $(tail -20 "$OUT/map-run.log")"
check "the map: three production files, both PricingTests suites and ReceiptTests, of a clean main" \
  test "$(py "sorted(f for f in r[0]['files'] if f != '*'), sorted(r[0]['suites']), r[0]['dirty'], r[0]['wholeFiles'], r[0]['wholeSuites']" map)" \
  = "(['$DISCOUNT', '$RECEIPT', '$SHIPPING'], ['$A_SUITE', 'SampleAppUnitATests/ReceiptTests', '$B_SUITE'], False, True, True)"
# Known issue #519: the trace names the suites without their target, so the files that the two PricingTests reach are
# recorded as reached by an unknown suite (*): safe, test-scope then always selects them
check "the map: the receipt for ReceiptTests" test "$(py "r[0]['files']['$RECEIPT']" map)" = "['SampleAppUnitATests/ReceiptTests']"
if [[ "$(py "r[0]['files']['$SHIPPING'], r[0]['files']['$DISCOUNT']" map)" == "(['*'], ['*'])" ]]; then
  echo "  KNOWN ISSUE (#519): the map records Shipping.swift and Discount.swift as reached by an unknown suite (*)"
else
  echo "  ok: the map names the suites that reach Shipping.swift and Discount.swift: $(py "r[0]['files']" map)"
fi
git_ switch -q boundary
scope scope-boundary --since main --impact-map "$OUT/map.json"
check "test-scope on boundary: both PricingTests suites, Discount.swift and Shipping.swift only, from the map" \
  test "$(py "r[0]['plan']['basis'], sorted(r[0]['plan']['tests']), sorted(r[0]['plan']['files'])" scope-boundary)" = "('map', ['$A_SUITE', '$B_SUITE'], ['$DISCOUNT', '$SHIPPING'])"
git_ switch -q weakened
scope scope-weakened --since boundary --impact-map "$OUT/map.json"
check "test-scope on weakened: the same tests and files" \
  test "$(py "r[0]['plan']['basis'], sorted(r[0]['plan']['tests']), sorted(r[0]['plan']['files'])" scope-weakened)" = "('map', ['$A_SUITE', '$B_SUITE'], ['$DISCOUNT', '$SHIPPING'])"
mapfile_args=()
files=()
while IFS= read -r t; do mapfile_args+=(--only-testing "$t"); done < <(py "'\n'.join(sorted(r[0]['plan']['tests']))" scope-boundary)
[[ ${#mapfile_args[@]} == 4 ]] || fatal "test-scope did not give the two suites: $(cat "$OUT/scope-boundary.json")"
while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done < <(py "'\n'.join(sorted(r[0]['plan']['files']))" scope-boundary)
[[ ${#files[@]} -gt 0 ]] || fatal "test-scope chose no production file: $(cat "$OUT/scope-boundary.json")"

echo "== 2. on each commit, the scoped run and the run of every test, on the same files"
for commit in main boundary weakened; do
  git_ switch -q --detach "$commit"
  run "$commit-scoped" "${mapfile_args[@]}" "${files[@]}" || fatal "$commit-scoped: $(tail -20 "$OUT/$commit-scoped.log")"
  run "$commit-all" "${files[@]}" || fatal "$commit-all: $(tail -20 "$OUT/$commit-all.log")"
  agree="$(py "(lambda a, b: 'same' if a == b and a and all(s in ('Killed', 'Survived', 'NotReached') for s in a.values()) else {k: (a.get(k), b.get(k)) for k in sorted(set(a) | set(b))})(verdicts(r[0], r[2]['plan']['files']), verdicts(r[1], r[2]['plan']['files']))" "$commit-scoped" "$commit-all" scope-boundary)"
  check "$commit: both runs judged every mutant and agree mutant by mutant ($(py "len(r[0]['results'])" "$commit-scoped") mutants)" test "$agree" = same
  [[ "$agree" == same ]] || echo "    scoped, every test: $agree"
  check "$commit: the scoped run selected the two suites, and both runs are of a clean checkout" \
    test "$(py "sorted(r[0]['testSelection']['onlyTesting']), r[1]['testSelection']['onlyTesting'], r[0]['commit']['dirty'], r[1]['commit']['dirty']" "$commit-scoped" "$commit-all")" = "(['$A_SUITE', '$B_SUITE'], [], False, False)"
done
SB="$(py "boundary(r[0], '$SHIPPING')" main-scoped)"
DB="$(py "boundary(r[0], '$DISCOUNT')" main-scoped)"
echo "  the boundary mutants: $SB; $DB"
check "the boundary mutants: Survived on main, Killed on boundary, Survived on weakened (scoped runs)" \
  test "$(py "[[x['status'] for x in report['results'] if x['mutant']['key'] in ('$SB', '$DB')] for report in r]" main-scoped boundary-scoped weakened-scoped)" = "[['Survived', 'Survived'], ['Killed', 'Killed'], ['Survived', 'Survived']]"

echo "== 3. compare"
compare added main-scoped boundary-scoped --test "$A_SUITE" --test "$B_SUITE"
compare lost boundary-scoped weakened-scoped --test "$A_SUITE" --test "$B_SUITE"
compare added-all main-all boundary-all
compare lost-all boundary-all weakened-all
check "main → boundary: exactly the two boundary mutants added, by selected tests; nothing lost or not compared" \
  test "$(py "keys(r[0], 'added') == sorted(['$SB', '$DB']), [entry(r[0], k)['bySelectedTest'] for k in keys(r[0], 'added')], r[0]['counts'].get('lost', 0), r[0]['counts'].get('unavailable', 0), r[0]['counts'].get('skipped', 0), r[0]['counts'].get('unmatched', 0)" added)" = "(True, [True, True], 0, 0, 0, 0)"
check "boundary → weakened: exactly the two boundary mutants lost; nothing added or not compared" \
  test "$(py "keys(r[0], 'lost') == sorted(['$SB', '$DB']), r[0]['counts'].get('added', 0), r[0]['counts'].get('unavailable', 0), r[0]['counts'].get('skipped', 0), r[0]['counts'].get('unmatched', 0)" lost)" = "(True, 0, 0, 0, 0)"
FEE="$(py "[k for k in keys(r[0], 'kept') if '::Shipping.fee(' in k or 'fee(total:)' in k][0]" added)"
check "an unrelated detection, $FEE, is kept in both comparisons" \
  test "$(py "entry(r[0], '$FEE')['outcome'], entry(r[1], '$FEE')['outcome']" added lost)" = "('kept', 'kept')"
check "the runs of every test give the same added and lost keys" \
  test "$(py "keys(r[0], 'added') == keys(r[2], 'added') and keys(r[1], 'lost') == keys(r[3], 'lost') and r[2]['counts'].get('unavailable', 0) == 0" added lost added-all lost-all)" = True
echo "  (main → boundary: $(py "r[0]['counts']" added); boundary → weakened: $(py "r[0]['counts']" lost))"
echo "  (killedBy of the added mutants: $(py "[(k.split('::')[0].split('/')[-1], entry(r[0], k)['killedBy']) for k in keys(r[0], 'added')]" added))"

echo "== 4. credit: a suite of the same name in the other target"
# Known issue #519: with xcodebuild, killedBy names the failing test without its target, and compare credits a
# selected suite with a detection by the suite of the same name in the other target. Reported, not counted as a
# failure, until that issue is fixed; then make these two checks count.
credit() {   # credit <description> <expression that is "(True, True)" when the attribution is right> <label>
  if [[ "$(py "$2" "$3")" == "(True, True)" ]]; then echo "  ok: $1"; else echo "  KNOWN ISSUE (#519): $1"; fi
}
compare credit-a main-scoped boundary-scoped --test "$A_SUITE"
compare credit-b main-scoped boundary-scoped --test "$B_SUITE"
check "with --test $A_SUITE: Shipping's boundary by a selected test" test "$(py "entry(r[0], '$SB')['bySelectedTest']" credit-a)" = True
credit "with --test $A_SUITE: Discount's boundary, which the suite of target B detects, is not claimed" \
  "entry(r[0], '$SB')['bySelectedTest'], entry(r[0], '$DB')['bySelectedTest'] is not True" credit-a
echo "    Discount's boundary: $(py "entry(r[0], '$DB')['killedBy'], entry(r[0], '$DB')['bySelectedTest']" credit-a)"
check "with --test $B_SUITE: Discount's boundary by a selected test" test "$(py "entry(r[0], '$DB')['bySelectedTest']" credit-b)" = True
credit "with --test $B_SUITE: Shipping's boundary, which the suite of target A detects, is not claimed" \
  "entry(r[0], '$DB')['bySelectedTest'], entry(r[0], '$SB')['bySelectedTest'] is not True" credit-b
echo "    Shipping's boundary: $(py "entry(r[0], '$SB')['killedBy'], entry(r[0], '$SB')['bySelectedTest']" credit-b)"

echo "== 5. no conclusion: changed production code, and a different selection"
git_ switch -q --detach changed
run changed-scoped "${mapfile_args[@]}" "${files[@]}" || fatal "changed-scoped: $(tail -20 "$OUT/changed-scoped.log")"
compare changed main-scoped changed-scoped
check "Shipping.swift changed: none of its mutants added, its boundary unavailable because the source differs" \
  test "$(py "[k for k in keys(r[0], 'added') if k.startswith('$SHIPPING')], entry(r[0], '$SB')['outcome'], 'differs' in (entry(r[0], '$SB')['reason'] or ''), all('differs' in (e['reason'] or '') for e in r[0]['entries'] if e['outcome'] == 'unavailable')" changed)" = "([], 'unavailable', True, True)"
check "the boundary of the unchanged Discount.swift is still added" test "$(py "entry(r[0], '$DB')['outcome']" changed)" = added
compare selection main-all boundary-scoped
check "every test before, the scoped selection after: nothing added, every mutant unavailable with the reason" \
  test "$(py "r[0]['counts'].get('added', 0), r[0]['counts'].get('unavailable', 0) == len(r[0]['entries']) > 0, all(e['reason'] for e in r[0]['entries'])" selection)" = "(0, True, True)"
echo "    reason: $(py "sorted({e['reason'] for e in r[0]['entries']})" selection)"

echo "== 6. the action, locally"
# The action's scripts call the xcmutate of PATH: this build, not one installed elsewhere (a map of another version is
# not used)
ACTION_PATH="$(cd "$(dirname "$BIN")" && pwd):$PATH"
[[ "$(PATH="$ACTION_PATH" command -v xcmutate)" -ef "$BIN" ]] || fatal "the action would not run $BIN (name it xcmutate)"
fail_case() { echo "  FAILED: $*"; failures=$((failures + 1)); }
action() {   # action <label> <base>: the run step of the action for the pull request of the current branch into <base>
  local label="$1" base="$2" s=$SECONDS
  rm -rf "$PROJECT/mutation-report" "$OUT/$label.output"
  (cd "$PROJECT" && PATH="$ACTION_PATH" GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF="$base" INPUT_SINCE="$base" INPUT_TEST_ONLY_PULL_REQUESTS=compare \
    INPUT_FAIL_ON_SURVIVED=false INPUT_FAIL_ON_LOST="${LOST_GATE:-true}" INPUT_PROJECT=SampleApp.xcodeproj INPUT_SCHEME=SampleAppUnits \
    INPUT_DESTINATION="id=$UDID" INPUT_SHARED_PROCESS=false INPUT_FILES="${FILES-}" INPUT_TEST_ONLY_IMPACT_MAP="${MAP:-}" \
    INPUT_PULL_REQUEST_COMMENT=true INPUT_ARGS="" INPUT_WORK_DIR="$OUT/work-action" GITHUB_OUTPUT="$OUT/$label.output" \
    "$REPO/action/run.sh") >"$OUT/$label.log" 2>&1 || fail_case "$label: run.sh exited with $?"
  echo "$label (action) $((SECONDS - s)) s, $(grep -c '^xcmutate run ' "$OUT/$label.log") runs" >>"$TIMES"
  echo "  $label: $((SECONDS - s)) s, $(grep -c '^xcmutate run ' "$OUT/$label.log") runs"
  [[ -z "$(git_ status --porcelain --untracked-files=all -- . ':!mutation-report')" ]] || fail_case "$label: the checkout is not clean: $(git_ status --short)"
  [[ "$(git_ worktree list | wc -l | tr -d ' ')" == 1 ]] || fail_case "$label: a worktree is left: $(git_ worktree list)"
  [[ -f "$PROJECT/mutation-report/comparison.json" ]] && cp "$PROJECT/mutation-report/comparison.json" "$OUT/$label-comparison.json"
  [[ -f "$PROJECT/mutation-report/comparison-scope.json" ]] && cp "$PROJECT/mutation-report/comparison-scope.json" "$OUT/$label-scope.json"
  [[ -f "$PROJECT/mutation-report/comment.md" ]] && cp "$PROJECT/mutation-report/comment.md" "$OUT/$label-comment.md"
  return 0
}
value() { sed -n "s/^$2=//p" "$OUT/$1.output"; }
result() {   # result <label>: the last step of the action (result.sh) with the outputs of the case; its exit code
  env PATH="$ACTION_PATH" EXIT_CODE="$(value "$1" exit-code)" FAIL_ON_LOST="${LOST_GATE:-true}" COMPARISON_STATUS="$(value "$1" comparison-status)" \
    COMPARISON_LOST="$(value "$1" comparison-lost)" COMPARISON_REASON="$(value "$1" comparison-reason)" \
    GITHUB_STEP_SUMMARY="$OUT/$1-summary.md" "$REPO/action/result.sh" >"$OUT/$1-result.log" 2>&1
}
git_ switch -q boundary
# Without fail-on-lost: with it, the action takes every file (a map cannot show that nothing was lost outside it)
LOST_GATE=false FILES= MAP="$OUT/map.json" action action-added main
check "action, boundary into main, with the map: two runs, passed, partial on 2 of 3 files" \
  test "$(grep -c '^xcmutate run ' "$OUT/action-added.log") $(value action-added exit-code) $(value action-added comparison-status) $(value action-added comparison-scope) $(py "r[0]['selected'], r[0]['total'], sorted(r[0]['files'])" action-added-scope)" \
  = "2 0 passed partial (2, 3, ['$DISCOUNT', '$SHIPPING'])"
check "action, boundary: the two boundary mutants added, the comment says partial" \
  test "$(py "keys(r[0], 'added') == sorted(['$SB', '$DB'])" action-added-comparison)$(grep -c 'Partial comparison' "$OUT/action-added-comment.md")" = True1
LOST_GATE=false result action-added
check "action, boundary: the last step passes" \
  test "$?$(grep -c 'every requested gate passed' "$OUT/action-added-result.log")" = 01
git_ switch -q weakened
# With the map and without the input files: fail-on-lost takes every file, and says why
FILES= MAP="$OUT/map.json" action action-lost boundary
check "action, weakened into boundary with fail-on-lost: two runs, lost 2, every file, exit code 0 of the tool" \
  test "$(grep -c '^xcmutate run ' "$OUT/action-lost.log") $(value action-lost exit-code) $(value action-lost comparison-status) $(value action-lost comparison-lost) $(value action-lost comparison-scope)" \
  = "2 0 lost 2 full"
check "action, weakened: the map was not used, because of fail-on-lost" \
  test "$(py "r[0]['basis'], r[0]['selected'], r[0]['total'], any('test-only-impact-map was not used: fail-on-lost' in n for n in r[0]['notes'])" action-lost-scope)" = "('full', 3, 3, True)"
check "action, weakened: the lost keys are the two boundary mutants" \
  test "$(py "keys(r[0], 'lost') == sorted(['$SB', '$DB'])" action-lost-comparison)" = True
result action-lost
check "action, weakened: the last step fails with fail-on-lost" \
  test "$?$(grep -c '::error::xcmutate: fail-on-lost: the tests of this pull request no longer detect 2 mutants' "$OUT/action-lost-result.log")" = 11
git_ switch -q -c malformed main
echo "// A comment" >>"$PROJECT/SampleAppUnitATests/PricingTests.swift"
echo '{"accepted": [' >"$PROJECT/xcmutate.accepted.json"
git_ add -A -- . ':!mutation-report' && git_ commit -q -m "Break the accepted file" || fatal "git commit"
FILES="$SHIPPING $DISCOUNT" action action-incomplete main
# The run itself cannot read the file either and ends with exit code 1: the last step fails for that, and the job
# summary still says that the comparison is incomplete (verify-action-gate.py checks the gate's other decisions)
check "action, a malformed accepted file: one run, which fails (exit code 1); the comparison incomplete, with the reason" \
  test "$(grep -c '^xcmutate run ' "$OUT/action-incomplete.log") $(value action-incomplete exit-code) $(value action-incomplete comparison-status) $(grep -c 'xcmutate.accepted.json of the pull request cannot be read' "$OUT/action-incomplete.log")" = "1 1 incomplete 1"
result action-incomplete
check "action, incomplete: the last step fails, the job summary says incomplete, nothing says passed" \
  test "$([[ $? != 0 ]] && echo fails)$(grep -c 'fail-on-lost: the comparison is incomplete' "$OUT/action-incomplete-summary.md")$(cat "$OUT/action-incomplete-result.log" "$OUT/action-incomplete-summary.md" | grep -c 'passed')" = fails10

echo "== timings"
cat "$TIMES"
echo "all: $((SECONDS - START)) s"
"$BIN" clean --work-dir "$OUT/work" >/dev/null 2>&1 || true
"$BIN" clean --work-dir "$OUT/work-action" >/dev/null 2>&1 || true
if [[ "$failures" -gt 0 ]]; then echo "$failures iOS test-scope check(s) failed (logs: $OUT)"; exit 1; fi
echo "all iOS test-scope checks passed"
