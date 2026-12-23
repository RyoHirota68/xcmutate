#!/bin/bash
# Checks the agent report (`--reporter agent`) the way a coding agent uses it, from the first gap to a targeted rerun,
# without an AI service: what docs/agent-integration.md tells a consumer to do, with a test change decided in advance.
#
#   scripts/verify-agent-report.sh            # 2 to 3 minutes on macOS; needs /usr/bin/python3 (or python3)
#   scripts/verify-agent-report.sh --broken   # the same with a test change that does not close the gap: must fail
#
# The fixture is a copy of Fixtures/LogicKit with one more function that no test calls, run with --runner swiftpm
# (no simulator):
# 1. A full run with --reporter agent: stdout is one JSON document, and it agrees with the JSON report of the same run
#    (keys, statuses, counts, one gap per Survived and NotReached mutant); a known Survived gap (the boundary of
#    Pricing.shipping at 3,000) and a NotReached gap (Rounding.clamped) are in it.
# 2. A test-only change for the Survived gap, then `run --only <its key>` with the key from the report: Killed, scope
#    `only`, no gap. The next full run: that key Killed, every other gap still open. The production files are
#    unchanged, no acceptance file was written, and git sees only the new test file.
# 3. Runs that must not pass for a clean full run: --only with one known and one unknown key (scope `only`,
#    complete false, incompleteReasons unknownKeys, warning unknownKey; exit code 0 without a gate, 7 with
#    --fail-on-survived); --only with unknown keys only (exit code 2, no report on stdout); a sample of Killed mutants
#    (--max-mutants: complete false, incompleteReasons sampled, no gap).
# 4. scripts/check-agent-report.py self-test: reports changed the way a wrong report would be are rejected.
#
# With --broken, step 2 adds a test that runs the code without the boundary value: the gap stays open, and the script
# must end with "FAILED" and exit code 1. Each run prints its time and the size of its agent report.
#
# Reports and logs go to .build/agent-report/. Nothing here calls a model or a network service.
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
BROKEN=""
case "${1:-}" in
  "") ;;
  --broken) BROKEN=1 ;;
  *) echo "usage: scripts/verify-agent-report.sh [--broken]"; exit 64 ;;
esac
PYTHON=/usr/bin/python3
[ -x "$PYTHON" ] || PYTHON="$(command -v python3 || true)"
[ -n "$PYTHON" ] || { echo "verify-agent-report.sh needs python3"; exit 2; }
CHECKER=("$PYTHON" -I "$REPO/scripts/check-agent-report.py")
BIN="${XCMUTATE_BIN:-}"
OUT="$REPO/.build/agent-report"
if [ -z "$BIN" ]; then
  swift build --product xcmutate >/dev/null || { echo "swift build failed"; exit 1; }
  BIN="$REPO/.build/debug/xcmutate"
fi
rm -rf "$OUT"
mkdir -p "$OUT"
PKG="$OUT/pkg"
failures=0
started=$SECONDS
check() { if "$@"; then echo "  ok: $CHECK"; else echo "  FAILED: $CHECK"; failures=$((failures + 1)); fi; }

# run <name> <expected exit code> <options...>: one run in the fixture, the agent report on stdout as an agent reads
# it, the JSON report beside it
run() {
  local name="$1" expected="$2"; shift 2
  local start=$SECONDS status
  (cd "$PKG" && "$BIN" run --shared-process off --package . --runner swiftpm --work-dir "$OUT/work" \
    --reporter agent --report "json:$OUT/$name.json" "$@" >"$OUT/$name.agent.json" 2>"$OUT/$name.log")
  status=$?
  echo "  $name: exit code $status, $((SECONDS - start)) s, agent report $(wc -c <"$OUT/$name.agent.json" | tr -d ' ') bytes"
  CHECK="$name: exit code $expected"
  check test "$status" = "$expected"
}

# The production files and the acceptance file, as an agent must leave them
fingerprint() {
  (cd "$PKG" && { find Sources Package.swift -type f | sort | xargs shasum; ls xcmutate.accepted.json 2>/dev/null; })
}

echo "== The fixture: Fixtures/LogicKit and a function that no test calls"
mkdir -p "$PKG"
cp -R "$REPO/Fixtures/LogicKit/." "$PKG/"
rm -rf "$PKG/.build"
cat >"$PKG/Sources/LogicKit/Rounding.swift" <<'SWIFT'
public enum Rounding {
    /// Negative amounts count as zero. No test calls it, so its mutants are NotReached.
    public static func clamped(_ value: Int) -> Int {
        if value < 0 { return 0 }
        return value
    }
}
SWIFT
git -C "$PKG" init -q
git -C "$PKG" add -A
git -C "$PKG" -c user.name=check -c user.email=check@example.invalid commit -q -m fixture

echo "== 1. The first run: the agent report against the JSON report"
run first 0
CHECK="one JSON document on stdout that agrees with the JSON report, scope all, complete"
check "${CHECKER[@]}" pair "$OUT/first.agent.json" "$OUT/first.json" --scope all
SURVIVED="$("${CHECKER[@]}" key "$OUT/first.agent.json" --gap notDetected --declaration 'Pricing.shipping(for:itemCount:)' --mutator boundary)"
NOT_REACHED="$("${CHECKER[@]}" key "$OUT/first.agent.json" --gap notReached --declaration 'Rounding.clamped(_:)' --mutator boundary)"
CHECK="a Survived gap (the boundary of Pricing.shipping) and a NotReached gap (Rounding.clamped) with their keys"
check test -n "$SURVIVED" -a -n "$NOT_REACHED"
if [ -z "$SURVIVED" ] || [ -z "$NOT_REACHED" ]; then
  echo "$failures check(s) failed: the gaps the rest needs are missing (logs: $OUT)"
  exit 1
fi

echo "== 2. A test for the Survived gap, then --only with its key"
before="$(fingerprint)"
if [ -z "$BROKEN" ]; then
  cat >"$PKG/Tests/LogicKitTests/ShippingBoundaryTests.swift" <<'SWIFT'
import LogicKit
import Testing

@Test func shippingIsFreeFromExactlyThreeThousand() {
    #expect(Pricing.shipping(for: 3_000, itemCount: 1) == 0)
}
SWIFT
else
  echo "  --broken: a test that never uses the boundary value"
  cat >"$PKG/Tests/LogicKitTests/ShippingBoundaryTests.swift" <<'SWIFT'
import LogicKit
import Testing

@Test func shippingIsFreeAboveThreeThousand() {
    #expect(Pricing.shipping(for: 3_001, itemCount: 1) == 0)
}
SWIFT
fi
run only 0 --only "$SURVIVED"
CHECK="the --only run agrees with its JSON report: scope only, complete"
check "${CHECKER[@]}" pair "$OUT/only.agent.json" "$OUT/only.json" --scope only
run second 0
CHECK="the next full run agrees with its JSON report"
check "${CHECKER[@]}" pair "$OUT/second.agent.json" "$OUT/second.json" --scope all
CHECK="the selected gap is closed and every other gap of the first run is still open"
check "${CHECKER[@]}" closed "$OUT/first.agent.json" "$OUT/only.agent.json" "$OUT/second.agent.json" --key "$SURVIVED"
CHECK="the production files are unchanged and there is no acceptance file"
check test "$before" = "$(fingerprint)"
CHECK="git sees only the new test file"
check test "$(git -C "$PKG" status --porcelain)" = "?? Tests/LogicKitTests/ShippingBoundaryTests.swift"

echo "== 3. Runs that must not pass for a clean full run"
# Killed mutants of the second run, by key: none of them is a gap
KILLED=()
while IFS= read -r key; do KILLED+=("$key"); done < <("$PYTHON" -I -c '
import json, sys
results = json.loads(open(sys.argv[1]).read())["results"]
print("\n".join(r["key"] for r in results if r["status"] == "Killed" and "Pricing.discount(for:)" in r["key"]))
' "$OUT/second.agent.json")
CHECK="the second run has Killed mutants of Pricing.discount to select"
check test "${#KILLED[@]}" -ge 3
UNKNOWN="Sources/LogicKit/Pricing.swift::Pricing.refund(_:)::boundary::0000000000000000"
run unknown 0 --only "${KILLED[0]}" --only "$UNKNOWN"
CHECK="a known and an unknown key: scope only, complete false, incompleteReasons unknownKeys, no gap"
check "${CHECKER[@]}" pair "$OUT/unknown.agent.json" "$OUT/unknown.json" --scope only --incomplete unknownKeys --no-gaps
CHECK="the warning unknownKey in both reports"
check bash -c "grep -q '\"kind\":\"unknownKey\"' '$OUT/unknown.agent.json' && tr -d ' \n' <'$OUT/unknown.json' | grep -q '\"kind\":\"unknownKey\"'"
run unknown-gate 7 --only "${KILLED[0]}" --only "$UNKNOWN" --fail-on-survived
CHECK="with --fail-on-survived the same report, which the gate does not pass"
check "${CHECKER[@]}" pair "$OUT/unknown-gate.agent.json" "$OUT/unknown-gate.json" --scope only --incomplete unknownKeys --no-gaps
run all-unknown 2 --only "$UNKNOWN"
CHECK="only unknown keys: nothing on stdout, and the reason on stderr"
check bash -c "[ ! -s '$OUT/all-unknown.agent.json' ] && grep -q 'none of the 1 keys given with --only names a mutant' '$OUT/all-unknown.log'"
sample=()
for key in "${KILLED[@]}"; do sample+=(--only "$key"); done
run sampled 0 --max-mutants $((${#KILLED[@]} - 1)) "${sample[@]}"
CHECK="a sample of Killed mutants: scope only, complete false, incompleteReasons sampled, no gap, one mutant left out"
check bash -c "$(printf '%q ' "${CHECKER[@]}") pair '$OUT/sampled.agent.json' '$OUT/sampled.json' --scope only --incomplete sampled --no-gaps && '$PYTHON' -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))[\"sampling\"][\"omittedCount\"] == 1 else 1)' '$OUT/sampled.agent.json'"

echo "== 4. The checker rejects broken reports"
CHECK="each broken report fails the comparison"
check "${CHECKER[@]}" self-test "$OUT/first.agent.json" "$OUT/first.json" "$OUT/unknown.agent.json" "$OUT/unknown.json" --incomplete unknownKeys

echo "elapsed: $((SECONDS - started)) s (the build of the tool not counted); agent reports: first $(wc -c <"$OUT/first.agent.json" | tr -d ' ') bytes, --only $(wc -c <"$OUT/only.agent.json" | tr -d ' ') bytes"
if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) of the agent report FAILED (logs: $OUT)"
  exit 1
fi
echo "all checks of the agent report passed"
