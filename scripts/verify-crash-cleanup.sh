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
# Read the list first: python stops reading at the first match, which would end simctl with SIGPIPE under pipefail
runtimes_json="$(xcrun simctl list runtimes available -j)"
device="$(/usr/bin/python3 -c '
import json,re,sys
# The newest iOS runtime that is not one for a single device model (named like iOS-27-2-iPhone19-4), and its first iPhone
runtimes=[r for r in json.load(sys.stdin)["runtimes"] if r.get("platform")=="iOS" and re.fullmatch(r".*\.iOS-[0-9]+(-[0-9]+)*",r["identifier"])]
for runtime in sorted(runtimes,key=lambda r:tuple(map(int,r["version"].split("."))),reverse=True):
    for d in runtime.get("supportedDeviceTypes",[]):
        if d.get("productFamily")=="iPhone":
            print(d["identifier"], runtime["identifier"])
            sys.exit()
sys.exit("no iPhone runtime")' <<<"$runtimes_json")"
udid="$(xcrun simctl create "xcmutate-verify-crash-cleanup-$$" "${device% *}" "${device#* }")"
trap 'xcrun simctl delete "$udid" || true; rm -rf "$out"' EXIT
xcrun simctl bootstatus "$udid" -b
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
