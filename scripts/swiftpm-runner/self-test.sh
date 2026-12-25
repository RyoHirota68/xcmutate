#!/bin/bash
# Checks the helpers of scripts/verify-swiftpm-runner.sh on stand-ins, without the tool or a fixture:
# expect_exit (expect-exit.sh) and compare-verdicts (compare-verdicts.swift).
#
#   scripts/swiftpm-runner/self-test.sh [<compare-verdicts binary> [<scratch directory>]]
#
# Without a binary it builds one with swiftc. Exits 1 when a helper accepts what it must refuse, or refuses what it
# must accept.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=expect-exit.sh
source "$HERE/expect-exit.sh"
TMP="${2:-$(mktemp -d)}"
mkdir -p "$TMP"
COMPARE="${1:-}"
if [ -z "$COMPARE" ]; then
  COMPARE="$TMP/compare-verdicts"
  swiftc -O "$HERE/compare-verdicts.swift" -o "$COMPARE" >"$TMP/swiftc.log" 2>&1 || { cat "$TMP/swiftc.log"; echo "swiftc failed"; exit 1; }
fi
failures=0
pass() { if "$@" >"$TMP/case.out" 2>&1; then echo "  ok: $CASE"; else echo "  FAILED: $CASE"; sed 's/^/    /' "$TMP/case.out"; failures=$((failures + 1)); fi; }
refuse() { if "$@" >"$TMP/case.out" 2>&1; then echo "  FAILED (accepted): $CASE"; sed 's/^/    /' "$TMP/case.out"; failures=$((failures + 1)); else echo "  ok: $CASE"; fi; }
# status <code> <command...>: the command exits with exactly <code>
status() { local code="$1" rc=0; shift; "$@" || rc=$?; [ "$rc" -eq "$code" ]; }

echo "== expect_exit"
said="--runner swiftpm does not support --shared-process (macOS only) yet."
standin() { echo "$2"; return "$1"; }
for code in 0 1 127; do
  CASE="exit $code with the expected diagnostic is refused"
  refuse expect_exit 64 "--shared-process (macOS only)" "$TMP/exit.log" standin "$code" "$said"
done
CASE="exit 64 with the expected diagnostic passes"
pass expect_exit 64 "--shared-process (macOS only)" "$TMP/exit.log" standin 64 "$said"
CASE="exit 64 with the diagnostic of the other option is refused"
refuse expect_exit 64 "--select-tests reach (macOS only)" "$TMP/exit.log" standin 64 "$said"
CASE="exit 64 with no output is refused"
refuse expect_exit 64 "--shared-process (macOS only)" "$TMP/exit.log" standin 64 ""
CASE="a command that does not exist (127) is refused"
refuse expect_exit 64 "not found" "$TMP/exit.log" "$TMP/no-such-command"
CASE="the expected status of a command that does not exist (127) passes"
pass expect_exit 127 "no-such-command" "$TMP/exit.log" "$TMP/no-such-command"

echo "== compare-verdicts"
report() {   # report <file> <status:key>...: a JSON report with those records, in that order
  local file="$1" sep="" pair
  shift
  { printf '{"summary": {"counts": {}}, "results": ['
    for pair in "$@"; do
      printf '%s{"mutant": {"key": "%s", "operator": "x"}, "status": "%s"}' "$sep" "${pair#*:}" "${pair%%:*}"
      sep=", "
    done
    printf ']}\n'; } >"$file"
}
report "$TMP/a.json" Killed:A.swift::f::x::1 Survived:A.swift::g::x::2 Killed:A.swift::h::x::3 Ignored:A.swift::i::x::4
report "$TMP/reordered.json" Ignored:A.swift::i::x::4 Killed:A.swift::h::x::3 Killed:A.swift::f::x::1 Survived:A.swift::g::x::2
report "$TMP/swapped.json" Survived:A.swift::f::x::1 Killed:A.swift::g::x::2 Killed:A.swift::h::x::3 Ignored:A.swift::i::x::4
report "$TMP/missing.json" Killed:A.swift::f::x::1 Survived:A.swift::g::x::2 Killed:A.swift::h::x::3
report "$TMP/extra.json" Killed:A.swift::f::x::1 Survived:A.swift::g::x::2 Killed:A.swift::h::x::3 Ignored:A.swift::i::x::4 Killed:A.swift::j::x::5
report "$TMP/duplicate.json" Killed:A.swift::f::x::1 Survived:A.swift::g::x::2 Killed:A.swift::h::x::3 Killed:A.swift::f::x::1
report "$TMP/empty-key.json" Killed:A.swift::f::x::1 Survived:
report "$TMP/empty-status.json" Killed:A.swift::f::x::1 :A.swift::g::x::2
report "$TMP/none.json"
echo '{"results": [{"mutant": {"operator": "x"}, "status": "Killed"}]}' >"$TMP/no-key.json"
echo '{"results": [{"mutant": {"key": 7}, "status": "Killed"}]}' >"$TMP/number-key.json"
echo '{"results": [{"status": "Killed"}]}' >"$TMP/no-mutant.json"
echo '{"results": [{"mutant": {"key": "A.swift::f::x::1"}}]}' >"$TMP/no-status.json"
echo '{"summary": {}}' >"$TMP/no-results.json"
echo '{"results": [' >"$TMP/truncated.json"
: >"$TMP/empty.json"
CASE="the same records in another order pass"
pass status 0 "$COMPARE" same "$TMP/a.json" "$TMP/reordered.json"
CASE="two verdicts swapped, with the same totals, are refused"
refuse status 0 "$COMPARE" same "$TMP/a.json" "$TMP/swapped.json"
CASE="the two swapped keys are named with both verdicts"
pass bash -c "'$COMPARE' same '$TMP/a.json' '$TMP/swapped.json' | grep -qF 'changed: A.swift::f::x::1: Killed in' && '$COMPARE' same '$TMP/a.json' '$TMP/swapped.json' | grep -qF 'changed: A.swift::g::x::2: Survived in'"
CASE="a missing key is refused and named"
pass bash -c "'$COMPARE' same '$TMP/a.json' '$TMP/missing.json'; [ \$? -eq 1 ] && '$COMPARE' same '$TMP/a.json' '$TMP/missing.json' | grep -qF 'missing from $TMP/missing.json: A.swift::i::x::4 (Ignored'"
CASE="an extra key is refused and named"
pass bash -c "'$COMPARE' same '$TMP/a.json' '$TMP/extra.json'; [ \$? -eq 1 ] && '$COMPARE' same '$TMP/a.json' '$TMP/extra.json' | grep -qF 'extra in $TMP/extra.json: A.swift::j::x::5 (Killed)'"
CASE="two reports without mutants are refused"
pass status 1 "$COMPARE" same "$TMP/none.json" "$TMP/none.json"
for bad in duplicate empty-key empty-status no-key number-key no-mutant no-status no-results truncated empty; do
  CASE="a malformed report ($bad) is refused before comparing, on either side"
  pass bash -c "'$COMPARE' same '$TMP/a.json' '$TMP/$bad.json'; [ \$? -eq 2 ] && { '$COMPARE' same '$TMP/$bad.json' '$TMP/a.json'; [ \$? -eq 2 ]; }"
done
CASE="pairs and expect: the reviewed lines of a report, matched by the same records in another order"
pass bash -c "'$COMPARE' pairs '$TMP/a.json' >'$TMP/a.tsv' && [ \$(grep -c . '$TMP/a.tsv') -eq 4 ] && '$COMPARE' expect '$TMP/a.tsv' '$TMP/reordered.json'"
CASE="expect refuses swapped verdicts"
pass status 1 "$COMPARE" expect "$TMP/a.tsv" "$TMP/swapped.json"
printf '# a comment\n\nKilled\tA.swift::f::x::1\nKilled\tA.swift::f::x::1\n' >"$TMP/duplicate.tsv"
printf 'Killed A.swift::f::x::1\n' >"$TMP/spaces.tsv"
printf '# only a comment\n' >"$TMP/empty.tsv"
for bad in duplicate spaces empty; do
  CASE="a malformed expectations file ($bad) is refused"
  pass status 2 "$COMPARE" expect "$TMP/$bad.tsv" "$TMP/a.json"
done
echo '{"results": [], "warnings": [{"kind": "testFilterUnmatched"}, {"kind": "other"}, {"kind": "testFilterUnmatched"}]}' >"$TMP/warnings.json"
CASE="warnings: the number of each kind, 0 without the key"
pass bash -c "[ \"\$('$COMPARE' warnings '$TMP/warnings.json' testFilterUnmatched)\" = 2 ] && [ \"\$('$COMPARE' warnings '$TMP/a.json' testFilterUnmatched)\" = 0 ]"
CASE="warnings of a malformed report are refused"
pass status 2 "$COMPARE" warnings "$TMP/truncated.json" testFilterUnmatched

if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) of the helpers failed"
  exit 1
fi
echo "all checks of the helpers passed"
