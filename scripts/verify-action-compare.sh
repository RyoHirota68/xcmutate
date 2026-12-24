#!/bin/bash
# Checks the action's input test-only-pull-requests: compare (action/run.sh, action/compare-tests.py) on this Mac,
# with the environment variables of a pull_request event, on a git repository made from Fixtures/Impact:
#
#   1. a pull request that adds an assertion at 100 to PriceTests: the boundary mutant of discounted(_:) goes from
#      Survived to Killed (added), in comparison.json and in the comment; neither report is of a dirty checkout
#   2. a pull request that leaves testDiscount without assertions: the ternary-swap mutant of discounted(_:) goes
#      from Killed to Survived (lost), shown apart from the boundary mutant that stays undetected; with
#      fail-on-survived, the exit code stays 0 (the gates are not applied in this mode)
#      2b. the same with fail-on-lost: the outputs say lost (1), the tool's exit code 0 stays in the outputs, the last
#          step (result.sh) fails, and the comment (comment.sh, with a stand-in gh) names exactly the one lost key
#   3. a pull request that also changes production code: one run as usual, no comparison
#   4. an unknown value of the input: exit code 64 in the outputs
#
#   scripts/verify-action-compare.sh      (after swift build; uses .build/debug/xcmutate; 3 to 5 minutes)
#
# scripts/verify-action-gate.py checks the decisions of fail-on-lost for every other kind of comparison, without runs.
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
  GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main INPUT_SINCE=main INPUT_TEST_ONLY_PULL_REQUESTS="${COMPARE:-compare}" INPUT_FAIL_ON_SURVIVED="${GATE:-false}" INPUT_FAIL_ON_LOST="${LOST_GATE:-false}" \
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

echo "== 2b. the same pull request with fail-on-lost"
GATE=true LOST_GATE=true run_case lost-gate
value() { sed -n "s/^$1=//p" "$tmp/output"; }
[[ "$(grep -c '^exit-code=' "$tmp/output")" == 1 && "$(value exit-code)" == 0 ]] || fail "lost-gate: the tool's exit code: $(cat "$tmp/output")"
[[ "$(value comparison-status)" == lost && "$(value comparison-lost)" == 1 ]] || fail "lost-gate: $(cat "$tmp/output")"
mkdir -p "$tmp/bin"
printf '#!/bin/bash\nfor a in "$@"; do [[ "$a" == body=* ]] && printf "%%s" "${a#body=}" >"%s"; done; exit 0\n' "$tmp/comment.txt" >"$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
steps=(EXIT_CODE="$(value exit-code)" FAIL_ON_LOST=true COMPARISON_STATUS="$(value comparison-status)"
       COMPARISON_LOST="$(value comparison-lost)" COMPARISON_REASON="$(value comparison-reason)")
env PATH="$tmp/bin:$PATH" "${steps[@]}" COMMENT_FILE=mutation-report/comment.md GITHUB_EVENT_NAME=pull_request \
  GITHUB_REF=refs/pull/1/merge GITHUB_REPOSITORY=owner/shop GATES_REQUESTED=fail-on-lost "$root/action/comment.sh" >"$tmp/log-comment" 2>&1
grep -q '\*\*Gate failed\*\*: fail-on-lost: the tests of this pull request no longer detect 1 mutant' "$tmp/comment.txt" \
  || fail "lost-gate: the comment has no failed gate: $(cat "$tmp/comment.txt" "$tmp/log-comment")"
lost_key="$(/usr/bin/python3 -c 'import json; print([e["key"] for e in json.load(open("mutation-report/comparison.json"))["entries"] if e["outcome"] == "lost"][0])')"
[[ "$(grep -c '^- `.*`$' <(sed -n '/Detected before, not now: 1/,/^\*\*/p' "$tmp/comment.txt"))" == 1 ]] && grep -qF "\`$lost_key\`" "$tmp/comment.txt" \
  || fail "lost-gate: the comment does not name exactly the lost key $lost_key: $(cat "$tmp/comment.txt")"
if env "${steps[@]}" GITHUB_STEP_SUMMARY="$tmp/summary" "$root/action/result.sh" >"$tmp/log-result" 2>&1; then
  fail "lost-gate: the last step passed: $(cat "$tmp/log-result")"
fi
grep -q '::error::xcmutate: fail-on-lost: the tests of this pull request no longer detect 1 mutant' "$tmp/log-result" || fail "lost-gate: $(cat "$tmp/log-result")"
grep -q 'Gate failed' "$tmp/summary" || fail "lost-gate: the job summary has no failed gate"
echo "  ok: comparison-status lost, comparison-lost 1, exit-code 0, the last step fails, the comment names $lost_key"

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
