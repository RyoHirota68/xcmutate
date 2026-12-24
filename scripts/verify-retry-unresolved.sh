#!/bin/bash
# Checks `run --retry-unresolved` on Fixtures/Impact, a package on macOS, in a temporary git repository (the runs need
# commits of their own):
#
#   1. a change of production code with weak tests, and a run of its changed lines (--since): the diff report holds a
#      Survived boundary mutant and NotReached mutants;
#   2. a change of tests only: the recheck of that diff report finds the boundary mutant and a previously unreached
#      mutant detected now, and an unreached one still undetected; an explicit --only run on the same keys gives the
#      same verdicts;
#   3. a renamed file, a changed expression, an excluded file, a disabled operator and a key accepted since: each gap
#      is accounted for once, none of them as detected, with the reason that can be observed;
#   4. a report whose gaps all have no current match ends with exit code 7; an incompatible key scheme and malformed
#      reports are refused with exit code 64 before anything runs; another selection option is refused.
#
#   scripts/verify-retry-unresolved.sh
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
OUT="$REPO/.build/retry-unresolved"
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
status=0
run() {   # run <label> [options...]; the exit code goes to $status
  local label="$1"
  shift
  (cd "$PROJECT" && "$BIN" run --package . --scheme Shop --destination 'platform=macOS' --no-caffeinate --work-dir "$OUT/work" \
      --reporter json --json-output "$OUT/$label.json" $(one_process_unless_asked "$@") "$@") >"$OUT/$label.log" 2>&1
  status=$?
}
json() { /usr/bin/python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print($2)" "$OUT/$1.json"; }
# The outcome of the recheck for the gaps of one file, sorted: outcomes <label> <file>
outcomes() { json "$1" "sorted(e['outcome'] for e in r['retry']['entries'] if e['file'] == 'Sources/Shop/$2')"; }

echo "== 1. a change of production code, and a run of its changed lines"
git_ switch -q -c feature
cat >"$PROJECT/Sources/Shop/Shipping.swift" <<'EOF'
public enum Shipping {
    public static func fee(_ total: Int) -> Int { total >= 50 ? 0 : 5 }
}
EOF
cat >"$PROJECT/Sources/Shop/Tax.swift" <<'EOF'
public enum Tax {
    public static func rate(_ amount: Int) -> Int {
        if amount > 100 { return 10 }
        return 5
    }
    public static func isExempt(_ amount: Int) -> Bool {
        if amount < 1 { return true }
        return false
    }
}
EOF
cat >"$PROJECT/Sources/Shop/Label.swift" <<'EOF'
public enum Label {
    public static func isShort(_ text: String) -> Bool { text.count < 5 }
}
EOF
cat >"$PROJECT/Sources/Shop/Legacy.swift" <<'EOF'
public enum Legacy {
    public static func isLarge(_ value: Int) -> Bool { value > 1000 }
}
EOF
cat >"$PROJECT/Sources/Shop/Fee.swift" <<'EOF'
public enum Fee {
    public static func isFree(_ count: Int) -> Bool { count > 3 }
}
EOF
cat >"$PROJECT/Tests/ShopTests/ShippingTests.swift" <<'EOF'
import XCTest
@testable import Shop

final class ShippingTests: XCTestCase {
    func testFee() { XCTAssertEqual(Shipping.fee(100), 0); XCTAssertEqual(Shipping.fee(10), 5) }
}
EOF
git_ add -A && git_ commit -q -m "shipping, tax, labels"
run diff --since main
check "the run of the changed lines passes" test "$status" = 0
check "the diff report holds the Survived boundary mutant of Shipping.fee" \
  test "$(json diff "r['scope'], [x['status'] for x in r['results'] if '::Shipping.fee(_:)::boundary::' in x['mutant']['key']]")" = "diff ['Survived']"
check "and NotReached mutants of Tax, Label, Legacy and Fee" \
  test "$(json diff "sorted({x['mutant']['file'].split('/')[-1] for x in r['results'] if x['status'] == 'NotReached'})")" = "['Fee.swift', 'Label.swift', 'Legacy.swift', 'Tax.swift']"
GAPS="$(json diff "len({x['mutant']['key'] for x in r['results'] if x['status'] in ('Survived', 'NotReached')})")"
echo "  ($GAPS gaps in the diff report)"

echo "== 2. a change of tests only"
git_ switch -q -c tests
sed -i '' 's/XCTAssertEqual(Shipping.fee(10), 5) }/XCTAssertEqual(Shipping.fee(10), 5); XCTAssertEqual(Shipping.fee(50), 0) }/' "$PROJECT/Tests/ShopTests/ShippingTests.swift"
cat >"$PROJECT/Tests/ShopTests/TaxTests.swift" <<'EOF'
import XCTest
@testable import Shop

final class TaxTests: XCTestCase {
    func testRate() { XCTAssertEqual(Tax.rate(200), 10); XCTAssertEqual(Tax.rate(50), 5) }
}
EOF
git_ add -A && git_ commit -q -m "test the shipping boundary and the tax"
check "list --since feature selects no production line" \
  test "$(cd "$PROJECT" && "$BIN" list --since feature 2>/dev/null | tail -1)" = "0 mutants, 0 ignored, 0 files"
run retry --retry-unresolved "$OUT/diff.json" --reporter text
check "the recheck passes, with the scope retry and one entry per gap" \
  test "$(json retry "r['scope'], r['retry']['gaps'], len(r['retry']['entries']), len({e['key'] for e in r['retry']['entries']}), sum(r['retry']['counts'].values())")" = "retry $GAPS $GAPS $GAPS $GAPS"
check "  (exit code 0)" test "$status" = 0
check "the boundary mutant of Shipping.fee: Survived then, detected now" \
  test "$(json retry "[(e['earlierStatus'], e['status'], e['outcome']) for e in r['retry']['entries'] if '::Shipping.fee(_:)::boundary::' in e['key']]")" = "[('Survived', 'Killed', 'detected')]"
check "mutants of Tax.rate that were NotReached are detected now" \
  test "$(json retry "any(e['earlierStatus'] == 'NotReached' and e['outcome'] == 'detected' for e in r['retry']['entries'] if '::Tax.rate(_:)::' in e['key'])")" = "True"
check "the boundary mutant of Tax.rate was NotReached and is Survived now: still undetected" \
  test "$(json retry "[(e['earlierStatus'], e['status'], e['outcome']) for e in r['retry']['entries'] if '::Tax.rate(_:)::boundary::' in e['key']]")" = "[('NotReached', 'Survived', 'stillUndetected')]"
check "the mutants of Label, Legacy, Fee and Tax.isExempt are still undetected" \
  test "$(json retry "sorted(set(e['file'].split('/')[-1] for e in r['retry']['entries'] if e['outcome'] == 'stillUndetected')), all(e['outcome'] == 'stillUndetected' for e in r['retry']['entries'] if 'isExempt' in e['key'] or e['file'].split('/')[-1] in ('Label.swift', 'Legacy.swift', 'Fee.swift'))")" = "['Fee.swift', 'Label.swift', 'Legacy.swift', 'Tax.swift'] True"
check "the text report names the recheck and its counts" \
  grep -q "Recheck of $GAPS earlier gaps (--retry-unresolved $OUT/diff.json)" "$OUT/retry.log"
# The same keys with --only: the same verdicts, mutant by mutant
KEYS=()
while IFS= read -r key; do KEYS+=(--only "$key"); done < <(json retry "'\n'.join(e['key'] for e in r['retry']['entries'])")
run only "${KEYS[@]}"
check "--only on the same keys gives the same verdict for every key" \
  test "$(/usr/bin/python3 -c "
import json, sys
retry = {e['key']: e['status'] for e in json.load(open(sys.argv[1]))['retry']['entries']}
only = {x['mutant']['key']: x['status'] for x in json.load(open(sys.argv[2]))['results']}
print(retry == only and len(only) > 0)" "$OUT/retry.json" "$OUT/only.json")" = "True"

echo "== 3. a rename, a changed expression, an excluded file, a disabled operator and a key accepted since"
git_ mv Sources/Shop/Label.swift Sources/Shop/Labels.swift
sed -i '' 's/count > 3/count > 4/' "$PROJECT/Sources/Shop/Fee.swift"
printf 'exclude:\n  - Sources/Shop/Legacy.swift\n' >"$PROJECT/xcmutate.yml"
git_ add -A && git_ commit -q -m "rename, change, exclude"
EXEMPT="$(json retry "[e['key'] for e in r['retry']['entries'] if '::Tax.isExempt(_:)::boundary::' in e['key']][0]")"
(cd "$PROJECT" && "$BIN" accept "$EXEMPT" --reason "a negative amount never reaches this" >/dev/null 2>&1)
git_ add -A && git_ commit -q -m "accept"
DISABLED=boolean-literal
cp "$PROJECT/xcmutate.accepted.json" "$OUT/accepted-before.json"
run changed --retry-unresolved "$OUT/diff.json" --disable-operator "$DISABLED"
check "every gap has one entry" \
  test "$(json changed "r['retry']['gaps'], len({e['key'] for e in r['retry']['entries']})")" = "$GAPS $GAPS"
check "the renamed file: no current match, because the path does not exist" \
  test "$(json changed "sorted(set([(e['outcome'], 'does not exist as a file under the root of this run' in e['reason']) for e in r['retry']['entries'] if e['file'] == 'Sources/Shop/Label.swift']))")" = "[('noCurrentMatch', True)]"
check "the changed expression: no current match, with the general reason" \
  test "$(json changed "sorted(set([(e['outcome'], 'no mutant of the current sources has this key' in e['reason']) for e in r['retry']['entries'] if e['file'] == 'Sources/Shop/Fee.swift' and '::boundary::' in e['key']]))")" = "[('noCurrentMatch', True)]"
check "the excluded file: no current match, excluded" \
  test "$(json changed "sorted(set([(e['outcome'], 'the pattern Sources/Shop/Legacy.swift of `exclude`' in e['reason']) for e in r['retry']['entries'] if e['file'] == 'Sources/Shop/Legacy.swift']))")" = "[('noCurrentMatch', True)]"
check "the disabled operator: no current match, the operator is off" \
  test "$(json changed "sorted(set([(e['outcome'], 'is off now' in e['reason']) for e in r['retry']['entries'] if '::Tax.isExempt(_:)::$DISABLED::' in e['key']]))")" = "[('noCurrentMatch', True)]"
check "the key accepted since: Accepted, accepted since" \
  test "$(json changed "[(e['status'], e['outcome']) for e in r['retry']['entries'] if e['key'] == '$EXEMPT']")" = "[('Accepted', 'acceptedSince')]"
check "no gap without a current match or a verdict counts as detected" \
  test "$(json changed "all(e['status'] in ('Killed', 'Crash', 'Timeout') for e in r['retry']['entries'] if e['outcome'] == 'detected')")" = "True"
check "the keys without a match are unknownKey warnings" \
  test "$(json changed "len([w for w in r['warnings'] if w['kind'] == 'unknownKey']) == r['retry']['counts']['noCurrentMatch'] > 0")" = "True"
check "  (exit code 0 without a gate)" test "$status" = 0
check "the accepted file was not written" cmp -s "$PROJECT/xcmutate.accepted.json" "$OUT/accepted-before.json"
run changed-gate --retry-unresolved "$OUT/diff.json" --fail-under 0
check "with a gate, the gaps without a current match keep it from passing (exit code 7)" test "$status" = 7

echo "== 4. no remaining match, and reports that are refused"
/usr/bin/python3 -c "
import json, sys
r = json.load(open(sys.argv[1]))
r['results'] = [x for x in r['results'] if x['mutant']['file'] == 'Sources/Shop/Label.swift']
json.dump(r, open(sys.argv[2], 'w'))" "$OUT/diff.json" "$OUT/label-only.json"
run nomatch --retry-unresolved "$OUT/label-only.json"
check "no gap has a current match: exit code 7, every gap reported as no current match" \
  test "$status $(json nomatch "r['retry']['counts']['noCurrentMatch'] == r['retry']['gaps'] > 0, len(r['results'])")" = "7 True 0"
mkdir -p "$OUT/outside"
printf 'public enum Util {\n    public static func isBig(_ n: Int) -> Bool { n > 9 }\n}\n' >"$OUT/outside/Util.swift"
cp "$OUT/outside/Util.swift" "$OUT/outside-before.swift"
ln -s "$OUT/outside" "$PROJECT/Sources/Shop/Linked"
/usr/bin/python3 -c "
import json, sys
r = json.load(open(sys.argv[1]))
r['results'] = [{'mutant': {'key': 'Sources/Shop/Linked/Util.swift::Util.isBig(_:)::boundary::0000000000000000', 'file': 'Sources/Shop/Linked/Util.swift', 'start': {'line': 2, 'column': 50}}, 'status': 'Survived'}]
json.dump(r, open(sys.argv[2], 'w'))" "$OUT/diff.json" "$OUT/linked-input.json"
run linked --retry-unresolved "$OUT/linked-input.json"
check "a gap file behind a symbolic link: not mutated, no current match, the file outside untouched" \
  test "$status $(json linked "[(e['outcome'], 'symbolic link' in e['reason']) for e in r['retry']['entries']]")" = "7 [('noCurrentMatch', True)]"
check "  (the file outside is unchanged)" cmp -s "$OUT/outside/Util.swift" "$OUT/outside-before.swift"
rm "$PROJECT/Sources/Shop/Linked"
/usr/bin/python3 -c "
import json, sys
r = json.load(open(sys.argv[1])); r['keyVersion'] = 1
json.dump(r, open(sys.argv[2], 'w'))" "$OUT/diff.json" "$OUT/old-keys.json"
run oldkeys --retry-unresolved "$OUT/old-keys.json"
check "keys of another scheme: exit code 64, with the reason" \
  test "$status $(grep -c 'stable keys of scheme 1' "$OUT/oldkeys.log")" = "64 1"
head -c 200 "$OUT/diff.json" >"$OUT/cut.json"
run cut --retry-unresolved "$OUT/cut.json"
check "a report cut short: exit code 64, not a JSON file" test "$status $(grep -c 'not a JSON file' "$OUT/cut.log")" = "64 1"
echo '{"results": [{"status": "Survived"}], "keyVersion": 2}' >"$OUT/no-key.json"
run nokey --retry-unresolved "$OUT/no-key.json"
check "a result without a key: exit code 64, not a report" test "$status $(grep -c 'not a xcmutate JSON report' "$OUT/nokey.log")" = "64 1"
run overwrite --retry-unresolved "$OUT/diff.json" --report "json:$OUT/diff.json"
check "a report to the same file as the earlier report: exit code 64, and the earlier report is kept" \
  test "$status $(grep -c 'would be written to the same file' "$OUT/overwrite.log") $(json diff "r['scope']")" = "64 1 diff"
run progress-same --retry-unresolved "$OUT/diff.json" --progress-file "$OUT/diff.json"
check "a progress file at the earlier report: exit code 64, and the earlier report is kept" \
  test "$status $(grep -c 'names the same file' "$OUT/progress-same.log") $(json diff "r['scope']")" = "64 1 diff"
run conflict --retry-unresolved "$OUT/diff.json" --since main
check "--since with it: exit code 64" test "$status $(grep -c 'leave out --since' "$OUT/conflict.log")" = "64 1"

"$BIN" clean --work-dir "$OUT/work" >/dev/null 2>&1 || true
if [ "$failures" -gt 0 ]; then echo "$failures retry-unresolved check(s) failed (logs: $OUT)"; exit 1; fi
echo "all retry-unresolved checks passed"
