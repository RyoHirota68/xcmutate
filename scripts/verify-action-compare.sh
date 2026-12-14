#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$root/.build/debug:$PATH"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -R "$root/Fixtures/Impact" "$tmp/shop"
cd "$tmp/shop"
git init -q -b main
git_local() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
git add .
git_local commit -qm base
git switch -qc tests
sed -i '' 's/XCTAssertEqual(Price.discounted(50), 50) }/XCTAssertEqual(Price.discounted(50), 50); XCTAssertEqual(Price.discounted(100), 100) }/' Tests/ShopTests/PriceTests.swift
git_local commit -qam boundary
GITHUB_EVENT_NAME=pull_request INPUT_TEST_ONLY_PULL_REQUESTS=compare INPUT_SINCE=main \
  INPUT_PACKAGE=. INPUT_SCHEME=Shop INPUT_FILES=Sources/Shop/Price.swift \
  INPUT_PULL_REQUEST_COMMENT=true INPUT_WORK_DIR="$tmp/work" GITHUB_OUTPUT="$tmp/output" \
  "$root/action/run.sh"
grep -qx exit-code=0 "$tmp/output"
test -s mutation-report/progress.jsonl
grep -F 'Newly detected (1)' mutation-report/comment.md
python3 - <<'PY'
import json
for name in ("before", "mutation"):
    commit=json.load(open("mutation-report/"+name+".json"))["commit"]
    assert not commit["dirty"],commit
r=json.load(open("mutation-report/comparison.json"))
assert [e["after"] for e in r["entries"] if e["outcome"]=="added" and "::boundary::" in e["key"]]==["Killed"]
PY
test "$(git branch --show-current)" = tests
