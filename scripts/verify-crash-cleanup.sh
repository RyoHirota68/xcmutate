#!/bin/bash
# Runs one file of the sample app twice with --launch-directly on a new simulator, without and with
# --remove-crash-reports, and checks that the verdicts are the same and that only the second run reports on crash reports.
#
#   scripts/verify-crash-cleanup.sh <checkout of RyoHirota68/xcmutate-action-test>
#
# .github/workflows/verify-crash-cleanup.yml pins the commit. Only temporary copies are edited.
set -euo pipefail
bin="${XCMUTATE_BIN:-$PWD/.build/debug/xcmutate}"
source_dir="$(cd "$1" && pwd)"
out="$(mktemp -d)"
# A booted simulator: one of the pool of scripts/temp-simulator.sh when it is on, else a new one
temp_simulator="$(cd "$(dirname "$0")" && pwd)/temp-simulator.sh"
udid="$("$temp_simulator" get --label crash-cleanup --pid $$)"
trap '"$temp_simulator" put "$udid" || true; rm -rf "$out"' EXIT
cd "$source_dir"
for mode in default cleanup; do
  set --
  if [[ "$mode" == cleanup ]]; then set -- --remove-crash-reports; fi
  "$bin" run --project App/App.xcodeproj --scheme App --destination "id=$udid" --launch-directly \
    --no-caffeinate --work-dir "$out/$mode" --report "json:$out/$mode.json" "$@" App/App/Cart.swift
done
python3 - "$out" <<'PY'
import json,pathlib,sys
def check(mode):
    r=json.loads((pathlib.Path(sys.argv[1])/(mode+".json")).read_bytes())
    d=r["durations"]
    assert bool(d.get("crashReportCleanup")) == (mode=="cleanup")
    assert d["launchDirectly"]["runs"]>0
    return sorted((x["mutant"]["key"],x["status"]) for x in r["results"])
a,b=check("default"),check("cleanup")
assert a and a==b,(a,b)
print(len(a),"identical verdicts with and without cleanup")
PY
