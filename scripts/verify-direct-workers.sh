#!/bin/bash
# Pass a checkout of the sample repository at the benchmark commit. Only temporary copies are edited.
set -euo pipefail
# A run without a --shared-process option decides by itself whether to use shared processes (auto, the default). This
# check expects one test process per mutant unless its arguments ask for shared processes or --launch-directly.
one_process_unless_asked() { local a; for a in "$@"; do case "$a" in --shared-process*|--launch-directly) return 0 ;; esac; done; printf '%s\n' --shared-process off; }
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
udid="$(xcrun simctl create "xcmutate-verify-direct-workers-$$" "${device% *}" "${device#* }")"
trap 'xcrun simctl delete "$udid" || true; rm -rf "$out"' EXIT
xcrun simctl bootstatus "$udid" -b
case "${2:-all}" in
  Shipping|Account) files=("Bench/Bench/$2.swift") ;;
  all) files=(Bench/Bench/Shipping.swift Bench/Bench/Account.swift) ;;
  *) echo "Expected Shipping or Account" >&2; exit 64 ;;
esac
cd "$source_dir"
# Hold both modes at the same starting line after installing the second host.
# This debug-only barrier affects scheduling, so wall times include the wait.
export XCMUTATE_TEST_WAIT_FOR_WORKERS=1
for mode in ordinary direct; do
  set -- --workers 2
  if [[ "$mode" == direct ]]; then set -- "$@" --launch-directly; fi
  start=$SECONDS
  "$bin" run --project Bench/Bench.xcodeproj --scheme Bench --destination "id=$udid" \
    --work-dir "$out/$mode" --no-caffeinate --report "json:$out/$mode.json" $(one_process_unless_asked "$@") "$@" \
    "${files[@]}"
  echo "$mode took $((SECONDS-start)) seconds" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
done
python3 - "$out" <<'PY'
import json,sys,pathlib
def report(mode):
    r=json.loads((pathlib.Path(sys.argv[1])/(mode+".json")).read_bytes())
    assert r["durations"]["workers"]==2
    if mode=="direct":
        stats=r["durations"]["launchDirectly"]
        print(stats)
        assert stats["killed"]+stats["survived"]>0
    results=sorted((x["mutant"]["key"],x["status"]) for x in r["results"])
    assert results and all(s in ("Killed","Survived","NotReached") for _,s in results)
    return results
a,b=report("ordinary"),report("direct")
assert a==b,(a,b)
print(len(a),"identical verdicts")
direct=json.loads((pathlib.Path(sys.argv[1])/"direct.json").read_bytes())
assert len(direct["durations"]["launchDirectly"]["runsByWorker"])==2, "both workers must launch mutants"
PY
