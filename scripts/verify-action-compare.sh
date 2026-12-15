#!/bin/bash
# Checks the action's input test-only-pull-requests: compare (action/run.sh, action/compare-tests.py) on this Mac,
# with the environment variables of a pull_request event, on a git repository made from Fixtures/Impact:
#
#   1. a pull request that adds an assertion at 100 to PriceTests: the boundary mutant of discounted(_:) goes from
#      Survived to Killed (added), in comparison.json and in the comment; neither report is of a dirty checkout
#   2. a pull request that leaves testDiscount without assertions: the ternary-swap mutant of discounted(_:) goes
#      from Killed to Survived (lost), shown apart from the boundary mutant that stays undetected; with
#      fail-on-survived, the exit code stays 0 (the gates are not applied in this mode)
#   3. a pull request that also changes production code: one run as usual, no comparison
#   4. an unknown value of the input: exit code 64 in the outputs
#
#   scripts/verify-action-compare.sh      (after swift build; uses .build/debug/xcmutate; 2 to 4 minutes)
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$root/.build/debug:$PATH"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
git_local() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }

cp -R "$root/Fixtures/Impact" "$tmp/shop"
cd "$tmp/shop"
git init -q -b main
git add .
git_local commit -qm base

# Runs the action's run step as in a pull request from the current branch into main; $1 names the case
run_case() {
  rm -rf mutation-report "$tmp/output"
  GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main INPUT_SINCE=main INPUT_TEST_ONLY_PULL_REQUESTS="${COMPARE:-compare}" INPUT_FAIL_ON_SURVIVED="${GATE:-false}" \
    INPUT_PACKAGE=. INPUT_SCHEME=Shop INPUT_FILES=Sources/Shop/Price.swift INPUT_PULL_REQUEST_COMMENT=true \
    INPUT_WORK_DIR="$tmp/work-$1" GITHUB_OUTPUT="$tmp/output" "$root/action/run.sh" >"$tmp/log-$1" 2>&1 \
    || fail "$1: run.sh exited with $?: $(tail -20 "$tmp/log-$1")"
}
outcome() {   # the mutants of discounted(_:) with outcome $1, as "<operator> <before> <after>"
  /usr/bin/python3 - "$1" <<'PY'
import json, sys
result = json.load(open("mutation-report/comparison.json"))
for entry in result["entries"]:
    if entry["outcome"] == sys.argv[1] and "discounted" in entry["key"]:
        print(entry["key"].split("::")[2], entry.get("before"), entry.get("after"))
PY
}
not_dirty() {
  /usr/bin/python3 - <<'PY' || fail "$1: a report records a dirty checkout"
import json
for name in ("before", "mutation"):
    commit = json.load(open("mutation-report/" + name + ".json"))["commit"]
    assert not commit["dirty"], (name, commit)
PY
}

echo "== 1. a pull request that adds an assertion (added)"
git switch -qc added main
sed -i '' 's/XCTAssertEqual(Price.discounted(50), 50) }/XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(100), 100) }/' Tests/ShopTests/PriceTests.swift
git_local commit -qam "Test the discount at 100"
run_case added
grep -qx exit-code=0 "$tmp/output" || fail "added: $(cat "$tmp/output")"
[[ "$(outcome added)" == "boundary Survived Killed" ]] || fail "added: $(outcome added)"
grep -q 'Detected now, not before: 1' mutation-report/comment.md || fail "added: the comment has no comparison"
test -s mutation-report/progress.jsonl || fail "added: no progress file"
test -s mutation-report/progress-before.jsonl || fail "added: no progress file of the run before"
not_dirty added
[[ "$(git branch --show-current)" == added ]] || fail "added: the checkout is not on its branch any more"
echo "  ok: $(outcome added) (added); $(grep 'Detected\|Undetected' mutation-report/comment.md | tr '\n' ' ')"

echo "== 2. a pull request that removes the assertions of a test (lost)"
git switch -qc lost main
sed -i '' 's/XCTAssertEqual(Price.discounted(200), 190); XCTAssertEqual(Price.discounted(50), 50)/_ = Price.discounted(200)/' Tests/ShopTests/PriceTests.swift
git diff --quiet HEAD && fail "lost: the test did not change"
git_local commit -qam "Drop the assertions of testDiscount"
GATE=true run_case lost
grep -qx exit-code=0 "$tmp/output" || fail "lost: fail-on-survived was applied: $(cat "$tmp/output")"
[[ "$(outcome lost)" == "ternary-swap Killed Survived" ]] || fail "lost: $(outcome lost)"
[[ "$(outcome undetected)" == "boundary Survived Survived" ]] || fail "lost: undetected $(outcome undetected)"
grep -q 'Detected before, not now: 1' mutation-report/comment.md || fail "lost: the comment does not show it"
not_dirty lost
echo "  ok: $(outcome lost | tr '\n' ';') (lost); $(grep 'Detected\|Undetected' mutation-report/comment.md | tr '\n' ' ')"

echo "== 3. a pull request that also changes production code: one run"
git switch -qc mixed added
sed -i '' 's/total > 100 ? total - 10 : total }/total > 100 ? total - 10 : total + 0 }/' Sources/Shop/Price.swift
git diff --quiet HEAD && fail "mixed: the production file did not change"
git_local commit -qam "Change production code too"
run_case mixed
grep -q 'changes Swift files that are not tests; one run as usual' "$tmp/log-mixed" || fail "mixed: no message about one run: $(tail -5 "$tmp/log-mixed")"
[[ ! -e mutation-report/comparison.json ]] || fail "mixed: there is a comparison"
grep -qx exit-code=0 "$tmp/output" || fail "mixed: $(cat "$tmp/output")"
echo "  ok: one run, no comparison"

echo "== 4. an unknown value"
COMPARE=yes run_case unknown
grep -qx exit-code=64 "$tmp/output" || fail "unknown: $(cat "$tmp/output")"
echo "  ok: exit code 64"

echo "all checks of test-only-pull-requests passed"
