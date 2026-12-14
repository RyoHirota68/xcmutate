#!/bin/bash
# Pass a checkout of the sample repository at the benchmark commit. Only temporary copies are edited.
set -euo pipefail
bin="${XCMUTATE_BIN:-$PWD/.build/debug/xcmutate}"
source_dir="$(cd "$1" && pwd)"
out="$(mktemp -d)"
device="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
devices=json.load(sys.stdin)["devices"]
for key in sorted((k for k in devices if ".iOS-" in k),key=lambda k:tuple(map(int,k.split(".iOS-")[1].split("-"))),reverse=True):
    for d in devices[key]:
        if d["name"].startswith("iPhone") and "deviceTypeIdentifier" in d:
            print(d["deviceTypeIdentifier"], key)
            sys.exit()
sys.exit("no iPhone runtime")')"
udid="$(xcrun simctl create "xcmutate-verify-crash-cleanup-$$" "${device% *}" "${device#* }")"
trap 'xcrun simctl delete "$udid" || true; rm -rf "$out"' EXIT
xcrun simctl bootstatus "$udid" -b
git_local() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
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
