#!/bin/bash
# Checks the action's input test-only-pull-requests: compare (action/run.sh, action/compare-tests.py) on this Mac,
# with the environment variables of a pull_request event, on a git repository made from Fixtures/Impact:
#
#   1. a pull request that adds an assertion at 100 to PriceTests: the boundary mutant of discounted(_:) goes from
#      Survived to Killed (added), in comparison.json and in the comment, which names the test that fails on it now;
#      neither report is of a dirty checkout
#   2. a pull request that leaves testDiscount without assertions: the ternary-swap mutant of discounted(_:) goes
#      from Killed to Survived (lost), shown apart from the boundary mutant that stays undetected; with
#      fail-on-survived, the exit code stays 0 (the gates are not applied in this mode)
#      2b. the same with fail-on-lost: the outputs say lost (1), the tool's exit code 0 stays in the outputs, the last
#          step (result.sh) fails, and the comment (comment.sh, with a stand-in gh) names exactly the one lost key,
#          with the test that failed on it before (#487); the summary of a comparison.json written before that field
#          gives the key alone, and a test name with Markdown punctuation stays code
#   3. a pull request that also changes production code: one run as usual, no comparison
#   4. an unknown value of the input: exit code 64 in the outputs
#   5. a test with companions (README.md, CHANGELOG.md, docs/, changelog.d/): compared, the companions listed
#   6. the shape of a pull request that changes tests and xcmutate.accepted.json: the assertions of testDiscount
#      removed and the lost mutant accepted, with no accepted file at the merge base: the loss is still reported,
#      both runs read one empty policy outside the checkout, and the accepted key is listed apart; with
#      fail-on-lost the outputs say lost and the last step fails
#   7. from a base whose accepted file accepts the boundary mutant: the file removed with a test that detects that
#      mutant (added: no run accepts it), and a reason edited with a key added and a test that behaves the same (no
#      added or lost detection); from a base that accepts the swap, which its tests kill: the key removed with the
#      assertions (lost, not incomplete)
#   8. a malformed accepted file, --accepted in args naming the changed file, and a profile: one run, and the
#      outputs say incomplete
#   9. --accepted in args naming another file: kept, and no copy of the merge base's file
#  10. one run as usual: a rename from docs/ to a folder that is not a companion, Markdown beside the tests, a
#      workflow, documents alone and the accepted file alone
#  11. test-only-impact-map, with a map that a run of whole files wrote on main: the pull requests of 1 and 2 without
#      the input files, once with every file and once narrowed by the map. The narrowed runs take Price.swift only on
#      both sides and are labelled partial; their added and lost keys are those of the full comparison within
#      Price.swift. The narrowed runs read the map from inside the checkout, and neither report is of a dirty checkout;
#      the output comparison-scope says full and partial. The file counts, mutants and times of both are printed
#  Each case checks how many runs there were and that the checkout is clean, with no worktree left behind.
#
# scripts/verify-action-scope.py runs first: the files that each kind of map and change gives the runs, in seconds.
#
#   scripts/verify-action-compare.sh      (after swift build; uses .build/debug/xcmutate; 4 to 8 minutes)
#
# scripts/verify-action-gate.py checks the decisions of fail-on-lost for every other kind of comparison, without runs.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$root/.build/debug:$PATH"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
echo "== 0. the files of the runs, for each kind of map and change (verify-action-scope.py)"
"$root/scripts/verify-action-scope.py" || fail "verify-action-scope.py"
git_local() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }

cp -R "$root/Fixtures/Impact" "$tmp/shop"
cd "$tmp/shop"
mkdir docs
echo "# Shop" >README.md
echo "# Guide" >docs/guide.md
git init -q -b main
git add .
git_local commit -qm base

# Runs the action's run step as in a pull request from the current branch into main; $1 names the case
run_case() {
  rm -rf mutation-report "$tmp/output"
  GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF="${BASE:-main}" INPUT_SINCE="${BASE:-main}" INPUT_TEST_ONLY_PULL_REQUESTS="${COMPARE:-compare}" INPUT_FAIL_ON_SURVIVED="${GATE:-false}" INPUT_FAIL_ON_LOST="${LOST_GATE:-false}" \
    INPUT_PACKAGE=. INPUT_SCHEME=Shop INPUT_FILES="${FILES-Sources/Shop/Price.swift}" INPUT_TEST_ONLY_IMPACT_MAP="${MAP:-}" INPUT_PULL_REQUEST_COMMENT=true INPUT_ARGS="${ARGS:-}" \
    INPUT_WORK_DIR="$tmp/work-$1" GITHUB_OUTPUT="$tmp/output" "$root/action/run.sh" >"$tmp/log-$1" 2>&1 \
    || fail "$1: run.sh exited with $?: $(tail -20 "$tmp/log-$1")"
  local runs
  runs="$(grep -c '^xcmutate run ' "$tmp/log-$1" || true)"
  [[ "$runs" == "${RUNS:-2}" ]] || fail "$1: $runs runs of the tool, not ${RUNS:-2}: $(grep 'test-only-pull-requests' "$tmp/log-$1")"
  [[ -z "$(git status --porcelain --untracked-files=all -- . ':!mutation-report')" ]] || fail "$1: the checkout is not clean: $(git status --short)"
  [[ "$(git worktree list | wc -l | tr -d ' ')" == 1 ]] || fail "$1: a worktree is left: $(git worktree list)"
}
# One run as usual for the pull request of the current branch, with the reason $2 in the log; $1 names the case
one_run() {
  RUNS=1 run_case "$1"
  grep -F "one run as usual" "$tmp/log-$1" | grep -qF "$2" || fail "$1: no message about one run: $(grep 'test-only' "$tmp/log-$1" | tail -5)"
  [[ ! -e mutation-report/comparison.json ]] || fail "$1: there is a comparison"
  echo "  ok: $1: one run, no comparison"
}
accepted_file() {   # an accepted file with the keys and reasons of the arguments, as `xcmutate accept` writes it
  /usr/bin/python3 - "$@" >xcmutate.accepted.json <<'PY'
import json, sys
pairs = list(zip(sys.argv[1::2], sys.argv[2::2]))
entries = [{"acceptedAt": "2026-01-01T00:00:00Z", "key": key, "reason": reason} for key, reason in pairs]
print(json.dumps({"accepted": entries, "keyVersion": 1, "version": 1}, indent=2, sort_keys=True))
PY
}
changes() {   # the lengths of the lists of acceptance-changes.json, as "added removed reasonChanged"
  /usr/bin/python3 -c 'import json; c = json.load(open("mutation-report/acceptance-changes.json")); print(len(c["added"]), len(c["removed"]), len(c["reasonChanged"]))'
}
counts() {   # the added and lost detections of comparison.json, as "added lost"
  /usr/bin/python3 -c 'import json; c = json.load(open("mutation-report/comparison.json"))["counts"]; print(c.get("added", 0), c.get("lost", 0))'
}
key_of() {   # the stable key of the mutant of discounted(_:) with operator $1 in comparison.json
  /usr/bin/python3 - "$1" <<'PY'
import json, sys
print(next(e["key"] for e in json.load(open("mutation-report/comparison.json"))["entries"]
           if "discounted" in e["key"] and e["key"].split("::")[2] == sys.argv[1]))
PY
}
accepted_arguments() {   # the values of --accepted in the commands of the log of case $1, one per line
  grep '^xcmutate run ' "$tmp/log-$1" | grep -oE -- '--accepted [^ ]+' | cut -d' ' -f2 || true
}
add_assertion() { sed -i '' 's/XCTAssertEqual(Price.discounted(50), 50) }/XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(100), 100) }/' Tests/ShopTests/PriceTests.swift; }
drop_assertions() { sed -i '' 's/XCTAssertEqual(Price.discounted(200), 190); XCTAssertEqual(Price.discounted(50), 50)/_ = Price.discounted(200)/' Tests/ShopTests/PriceTests.swift; }
stage() { git add -A -- . ':!mutation-report'; }   # every change but the reports of the case before
touch_test() { echo "// A comment" >>Tests/ShopTests/PriceTests.swift; }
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
add_assertion
git_local commit -qam "Test the discount at 100"
run_case added
grep -qx exit-code=0 "$tmp/output" || fail "added: $(cat "$tmp/output")"
[[ "$(outcome added)" == "boundary Survived Killed" ]] || fail "added: $(outcome added)"
grep -q 'Detected now, not before: 1' mutation-report/comment.md || fail "added: the comment has no comparison"
grep -qE '^  - Now `[^`]*testDiscount[^`]*` failed on this mutation\.$' mutation-report/comment.md \
  || fail "added: the comment does not name the test that fails on it now: $(cat mutation-report/comment.md)"
test -s mutation-report/progress.jsonl || fail "added: no progress file"
test -s mutation-report/progress-before.jsonl || fail "added: no progress file of the run before"
not_dirty added
[[ "$(git branch --show-current)" == added ]] || fail "added: the checkout is not on its branch any more"
echo "  ok: $(outcome added) (added); $(grep 'Detected\|Undetected' mutation-report/comment.md | tr '\n' ' ')"

echo "== 2. a pull request that removes the assertions of a test (lost)"
git switch -qc lost main
drop_assertions
git diff --quiet HEAD && fail "lost: the test did not change"
git_local commit -qam "Drop the assertions of testDiscount"
GATE=true run_case lost
grep -qx exit-code=0 "$tmp/output" || fail "lost: fail-on-survived was applied: $(cat "$tmp/output")"
[[ "$(outcome lost)" == "ternary-swap Killed Survived" ]] || fail "lost: $(outcome lost)"
[[ "$(outcome undetected)" == "boundary Survived Survived" ]] || fail "lost: undetected $(outcome undetected)"
grep -q 'Detected before, not now: 1' mutation-report/comment.md || fail "lost: the comment does not show it"
# The test that failed on it before, from the report of the run before; none in the field of the run after (#487)
/usr/bin/python3 - <<'PY' || fail "lost: the tests that failed on it: $(cat mutation-report/comparison.json)"
import json
[entry] = [e for e in json.load(open("mutation-report/comparison.json"))["entries"] if e["outcome"] == "lost"]
assert entry["killedBy"] == [] and any("testDiscount" in name for name in entry["beforeKilledBy"]), entry
assert entry["original"] and entry["operator"] == "ternary-swap", entry
PY
grep -qE '^  - Before, `[^`]*testDiscount[^`]*` failed on this mutation\. After, the tests that ran passed with it \(Survived\)\.$' mutation-report/comment.md \
  || fail "lost: the comment does not name the test that failed on it before: $(cat mutation-report/comment.md)"
not_dirty lost
echo "  ok: $(outcome lost | tr '\n' ';') (lost); $(grep 'Detected\|Undetected' mutation-report/comment.md | tr '\n' ' ')"
lost_key="$(key_of ternary-swap)"
boundary_key="$(key_of boundary)"
[[ -z "$(accepted_arguments lost)" ]] || fail "lost: --accepted without a change of the accepted file"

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
grep -q 'failed on this mutation' "$tmp/comment.txt" || fail "lost-gate: the comment does not name the test that failed before"
# A comparison.json of an earlier version, without the fields of #487: the key alone. A name with Markdown punctuation:
# as code, unescaped inside it
/usr/bin/python3 - "$root/action/compare-tests.py" <<'PY' || fail "lost-gate: the summary of an older or unusual comparison.json"
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("compare_tests", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
result = json.load(open("mutation-report/comparison.json"))
[lost] = [e for e in result["entries"] if e["outcome"] == "lost"]
older = json.loads(json.dumps(result))
for entry in older["entries"]:
    for name in ("beforeKilledBy", "operator", "original", "replacement", "hint"):
        entry.pop(name, None)
text = module.summary(older)
assert "- `%s`\n  - `%s:%d`\n" % (lost["key"], lost["file"], lost["line"]) in text and "failed on this mutation" not in text, text
for entry in result["entries"]:
    if entry["outcome"] == "lost":
        entry["beforeKilledBy"] = ["ShopTests/PriceTests/test_a*b[c]|<d>()"]
text = module.summary(result)
assert "Before, `ShopTests/PriceTests/test_a*b[c]|<d>()` failed on this mutation." in text, text
PY
echo "  ok: comparison-status lost, comparison-lost 1, exit-code 0, the last step fails, the comment names $lost_key"

echo "== 3. a pull request that also changes production code: one run"
git switch -qc mixed added
sed -i '' 's/total > 100 ? total - 10 : total }/total > 100 ? total - 10 : total + 0 }/' Sources/Shop/Price.swift
git diff --quiet HEAD && fail "mixed: the production file did not change"
git_local commit -qam "Change production code too"
one_run mixed "the pull request changes Swift files that are not tests"
grep -qx exit-code=0 "$tmp/output" || fail "mixed: $(cat "$tmp/output")"

echo "== 4. an unknown value"
RUNS=0 COMPARE=yes run_case unknown
grep -qx exit-code=64 "$tmp/output" || fail "unknown: $(cat "$tmp/output")"
echo "  ok: exit code 64"

echo "== 5. a test with companions"
git switch -qc companions main
add_assertion
echo "More." >>README.md
echo "## Unreleased" >CHANGELOG.md
echo "More." >>docs/guide.md
mkdir -p docs/more changelog.d
echo "# Testing" >docs/more/testing.md
printf '### Added\n\n- A test.\n' >changelog.d/1.md
stage
git_local commit -qm "Test the discount at 100 and say so"
run_case companions
[[ "$(outcome added)" == "boundary Survived Killed" ]] || fail "companions: $(outcome added)"
grep -qF 'companions of the tests, allowed: CHANGELOG.md, README.md, changelog.d/1.md, docs/guide.md, docs/more/testing.md' "$tmp/log-companions" \
  || fail "companions: not listed: $(grep test-only "$tmp/log-companions")"
grep -q 'Also changed by this pull request, besides tests: `CHANGELOG.md`' mutation-report/comment.md || fail "companions: the comment does not list them"
[[ ! -e mutation-report/acceptance-changes.json ]] || fail "companions: acceptance-changes.json without a change of the file"
echo "  ok: compared, $(grep -o 'allowed: .*' "$tmp/log-companions")"

echo "== 6. tests and an accepted file in one pull request: the lost mutant accepted"
git switch -qc accept-lost main
drop_assertions
accepted_file "$lost_key" "The assertions are gone"
stage
git_local commit -qm "Drop the assertions of testDiscount and accept its mutant"
LOST_GATE=true run_case accept-lost
[[ "$(value comparison-status)" == lost && "$(value comparison-lost)" == 1 ]] || fail "accept-lost: $(cat "$tmp/output")"
if env EXIT_CODE="$(value exit-code)" FAIL_ON_LOST=true COMPARISON_STATUS="$(value comparison-status)" \
    COMPARISON_LOST="$(value comparison-lost)" COMPARISON_REASON="$(value comparison-reason)" "$root/action/result.sh" >"$tmp/log-result" 2>&1; then
  fail "accept-lost: the last step passed with fail-on-lost: $(cat "$tmp/log-result")"
fi
[[ "$(outcome lost)" == "ternary-swap Killed Survived" ]] || fail "accept-lost: the loss is hidden: lost $(outcome lost)"
[[ "$(changes)" == "1 0 0" ]] || fail "accept-lost: acceptance changes $(changes)"
grep -q 'Detected before, not now: 1' mutation-report/comment.md || fail "accept-lost: the comment does not show the loss"
grep -q 'Accepted now, not before: 1' mutation-report/comment.md || fail "accept-lost: the comment does not show the accepted key"
grep -q 'Accepted mutants in both runs: 0 that `xcmutate.accepted.json` accepts both' mutation-report/mutation.md || fail "accept-lost: the report does not name the policy"
policy="$(accepted_arguments accept-lost | sort -u)"
[[ "$(accepted_arguments accept-lost | wc -l | tr -d ' ')" == 2 && "$(wc -l <<<"$policy" | tr -d ' ')" == 1 ]] \
  || fail "accept-lost: not one --accepted for both runs: $(accepted_arguments accept-lost)"
[[ "$policy" == /* && "$policy" != "$tmp/shop"/* ]] || fail "accept-lost: the policy is not outside the checkout: $policy"
not_dirty accept-lost
echo "  ok: lost $(outcome lost), acceptance changes (added removed reason) $(changes), policy outside the checkout, fail-on-lost fails"

echo "== 7. from a base that accepts the boundary mutant"
git switch -qc accepting main
accepted_file "$boundary_key" "Discounts start above 100"
stage
git_local commit -qm "Accept the boundary mutant"
git switch -qc unaccept accepting
add_assertion
git rm -q xcmutate.accepted.json
git_local commit -qam "Test the discount at 100 and accept nothing"
BASE=accepting run_case unaccept
[[ "$(outcome added)" == "boundary Survived Killed" ]] || fail "unaccept: added $(outcome added)"
[[ "$(counts)" == "1 0" ]] || fail "unaccept: (added lost) $(counts)"
[[ "$(changes)" == "0 1 0" ]] || fail "unaccept: acceptance changes $(changes)"
echo "  ok: file removed and the mutant detected: (added lost) $(counts), acceptance changes $(changes)"
git switch -qc reason accepting
touch_test
accepted_file "$boundary_key" "Prices of 100 and less have no discount" "$lost_key" "Also this one"
git_local commit -qam "Explain the boundary mutant better and accept the swap"
BASE=accepting run_case reason
[[ "$(counts)" == "0 0" ]] || fail "reason: (added lost) $(counts)"
[[ "$(value comparison-status)" == passed ]] || fail "reason: $(cat "$tmp/output")"
[[ "$(changes)" == "1 0 1" ]] || fail "reason: acceptance changes $(changes)"
grep -q 'Another reason: 1' mutation-report/comment.md || fail "reason: the comment does not show the edit"
echo "  ok: reason edited and a key added, same tests: (added lost) $(counts), acceptance changes $(changes)"
git switch -qc accepting-killed main
accepted_file "$lost_key" "Accepted, though the tests kill it"
stage
git_local commit -qm "Accept the swap"
git switch -qc unaccept-lost accepting-killed
drop_assertions
git rm -q xcmutate.accepted.json
git_local commit -qam "Stop accepting the swap and drop the assertions that kill it"
BASE=accepting-killed LOST_GATE=true run_case unaccept-lost
[[ "$(outcome lost)" == "ternary-swap Killed Survived" ]] || fail "unaccept-lost: lost $(outcome lost)"
[[ "$(value comparison-status)" == lost ]] || fail "unaccept-lost: $(cat "$tmp/output")"
echo "  ok: a key no longer accepted whose detection is lost: lost $(outcome lost)"

echo "== 8. a malformed accepted file; --accepted naming the changed file"
git switch -qc malformed main
touch_test
echo '{"accepted": [' >xcmutate.accepted.json
stage
git_local commit -qm "Break the accepted file"
one_run malformed "xcmutate.accepted.json of the pull request cannot be read"
grep -q 'xcmutate.accepted.json of the pull request cannot be read' "$tmp/log-malformed" || fail "malformed: no reason"
[[ "$(value comparison-status)" == incomplete ]] || fail "malformed: $(cat "$tmp/output")"
git switch -q accept-lost
ARGS=$'--accepted\nxcmutate.accepted.json' one_run explicit-root "not the keys that both ends accept"
grep -q 'not the keys that both ends accept' "$tmp/log-explicit-root" || fail "explicit-root: no reason"
INPUT_PROFILE=ci one_run profile "a profile or a config file of args may hold gates"
grep -q 'a profile or a config file of args may hold gates' "$tmp/log-profile" || fail "profile: no reason"

echo "== 9. --accepted in args naming another file, by a path relative to the checkout"
# An ignored file, which the worktree of the merge base does not have
mkdir -p ci && echo '{"accepted": [], "version": 1}' >ci/custom.json && echo /ci/ >>.git/info/exclude
ARGS="--accepted=ci/custom.json" run_case explicit
custom="$(pwd -P)/ci/custom.json"
[[ "$(accepted_arguments explicit | sort -u)" == "$custom" && "$(accepted_arguments explicit | wc -l | tr -d ' ')" == 2 ]] \
  || fail "explicit: not the file of args in both runs: $(accepted_arguments explicit)"
grep '^xcmutate run ' "$tmp/log-explicit" | grep -q -- '--accepted=' && fail "explicit: --accepted twice in a run"
grep -q 'both read the file given with --accepted in args' mutation-report/comment.md || fail "explicit: the comment does not name the file of args"
[[ "$(changes)" == "1 0 0" ]] || fail "explicit: acceptance changes $(changes)"
[[ "$(outcome lost)" == "ternary-swap Killed Survived" ]] || fail "explicit: lost $(outcome lost)"
echo "  ok: the file of args in both runs, lost $(outcome lost)"

echo "== 10. one run as usual"
git switch -qc rename-out main
touch_test
mkdir -p notes && git mv docs/guide.md notes/guide.md
git_local commit -qam "Move the guide"
one_run rename-out "neither Swift tests nor companions (\`notes/guide.md\`)"
git switch -qc test-markdown main
touch_test
echo "# Sample" >Tests/ShopTests/sample.md
stage && git_local commit -qm "Add a Markdown fixture"
one_run test-markdown "neither Swift tests nor companions (\`Tests/ShopTests/sample.md\`)"
git switch -qc workflow main
touch_test
mkdir -p .github/workflows && echo "name: ci" >.github/workflows/ci.yml
stage && git_local commit -qm "Add a workflow"
one_run workflow "neither Swift tests nor companions (\`.github/workflows/ci.yml\`)"
git switch -qc docs-only main
echo "More." >>docs/guide.md
git_local commit -qam "Say more"
one_run docs-only "the pull request changes no Swift file (documents or accepted mutants alone)"
git switch -qc accepted-only main
accepted_file "$boundary_key" "Discounts start above 100"
stage && git_local commit -qm "Accept the boundary mutant"
one_run accepted-only "the pull request changes no Swift file (documents or accepted mutants alone)"

echo "== 11. test-only-impact-map: the full comparison and the one narrowed by a map of main"
# The map comes from a clean clone of main, as a workflow on the base branch would write it (this checkout holds the
# report directories of the cases above)
git clone -q --branch main "$tmp/shop" "$tmp/map-clone"
start=$SECONDS
(cd "$tmp/map-clone" && xcmutate run --package . --scheme Shop --destination platform=macOS --no-caffeinate --select-tests reach \
  --work-dir "$tmp/work-map" --reporter json --json-output "$tmp/map-run.json" --write-impact-map "$tmp/impact.json") >"$tmp/log-map" 2>&1 \
  || fail "map: the run of whole files failed: $(tail -20 "$tmp/log-map")"
echo "  (the map: $((SECONDS - start)) s)"
/usr/bin/python3 -c 'import json, sys; m = json.load(open(sys.argv[1])); assert not m["dirty"] and m["wholeFiles"] is True and m["wholeSuites"] is True and m["generator"] and m["commit"] == sys.argv[2], m' \
  "$tmp/impact.json" "$(git rev-parse main)" || fail "map: not a clean map of main: $(head -c 600 "$tmp/impact.json")"
# "<outcome> <key>" of every entry of Price.swift whose outcome is added or lost, sorted
keys() { /usr/bin/python3 -c '
import json, sys
for e in sorted(json.load(open(sys.argv[1]))["entries"], key=lambda e: e["key"]):
    if e["outcome"] in ("added", "lost") and e["key"].startswith("Sources/Shop/Price.swift::"):
        print(e["outcome"], e["key"])' "$1"; }
measure() {   # measure <branch>: runs the full and the narrowed comparison of a branch and compares them
  local branch="$1" seconds
  git switch -q "$branch"
  for kind in full narrowed; do
    seconds=$SECONDS
    if [[ "$kind" == full ]]; then
      FILES= run_case "$branch-$kind"
    else   # the map inside the checkout, by a relative path, as a workflow may download it
      mkdir -p impact && cp "$tmp/impact.json" impact/impact.json
      FILES= MAP=impact/impact.json run_case "$branch-$kind"
      rm -rf impact
    fi
    seconds=$((SECONDS - seconds))
    not_dirty "$branch-$kind"
    expected=full; [[ "$kind" == narrowed ]] && expected=partial
    [[ "$(sed -n 's/^comparison-scope=//p' "$tmp/output")" == "$expected" ]] || fail "$branch-$kind: comparison-scope: $(cat "$tmp/output")"
    cp mutation-report/comparison.json "$tmp/$branch-$kind.json"
    cp mutation-report/comparison-scope.json "$tmp/$branch-$kind-scope.json"
    cp mutation-report/comment.md "$tmp/$branch-$kind-comment.md"
    /usr/bin/python3 - "$tmp/$branch-$kind.json" "$tmp/$branch-$kind-scope.json" "$kind" "$seconds" <<'PY'
import json, sys
result, scope = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
files = sorted({e["key"].split("::")[0] for e in result["entries"]})
print(f"  {sys.argv[3]}: {scope['basis']}, {scope['selected']} of {scope['total']} files ({', '.join(files)}), "
      f"{len(result['entries'])} mutants compared, {sys.argv[4]} s for both runs; {result['counts']}")
PY
  done
  /usr/bin/python3 - "$tmp/$branch-full-scope.json" "$tmp/$branch-narrowed-scope.json" "$tmp/$branch-narrowed.json" <<'PY' \
    || fail "$branch: the scopes: $(cat "$tmp/$branch-full-scope.json" "$tmp/$branch-narrowed-scope.json")"
import json, sys
full, narrowed, result = (json.load(open(path)) for path in sys.argv[1:])
assert full["basis"] == "full" and full["selected"] == 2, full
assert narrowed["basis"] == "impact-map" and narrowed["files"] == ["Sources/Shop/Price.swift"] and narrowed["partial"], narrowed
assert {e["key"].split("::")[0] for e in result["entries"]} == {"Sources/Shop/Price.swift"}, "the narrowed runs mutated other files"
PY
  grep -q 'Partial comparison' "$tmp/$branch-narrowed-comment.md" || fail "$branch: the comment does not say partial"
  [[ "$(keys "$tmp/$branch-full.json")" == "$(keys "$tmp/$branch-narrowed.json")" ]] \
    || fail "$branch: the added and lost keys of Price.swift differ: full $(keys "$tmp/$branch-full.json"); narrowed $(keys "$tmp/$branch-narrowed.json")"
  [[ -n "$(keys "$tmp/$branch-full.json")" ]] || fail "$branch: no added or lost key to compare"
  echo "  ok: the same added and lost keys within Price.swift: $(keys "$tmp/$branch-narrowed.json" | tr '\n' ';')"
}
measure added
measure lost

echo "all checks of test-only-pull-requests passed"
