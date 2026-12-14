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
udid="$(xcrun simctl create "xcmutate-verify-ios-impact-$$" "${device% *}" "${device#* }")"
trap 'xcrun simctl delete "$udid" || true; rm -rf "$out"' EXIT
xcrun simctl bootstatus "$udid" -b
git_local() { git -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
for app in App Bench; do
  root="$out/$app"
  mkdir "$root"
  cp -R "$source_dir/$app" "$root/"
  cd "$root"
  if [[ "$app" == App ]]; then
    # Separate the code exercised at launch from the file whose tests the map will select.
    sed -i '' 's/Text(Cart(.*)/Text("Shop")/' App/App/AppMain.swift
    echo 'final class OtherTests: XCTestCase { func testOther() { XCTAssertEqual(1, 1) } }' >> App/AppTests/CartTests.swift
    file=App/App/Cart.swift
  else
    file=Bench/Bench/Shipping.swift
  fi
  git_local init -q
  git_local add .
  git_local commit -qm baseline
  run() {
    local label="$1"
    shift
    local start=$SECONDS
    "$bin" run --project "$app/$app.xcodeproj" --scheme "$app" --destination "id=$udid" \
      --work-dir "$out/$app-$label" --no-caffeinate --report "json:$out/$app-$label.json" "$@"
    echo "$((SECONDS-start))" > "$out/$app-$label.seconds"
  }
  map="$out/$app-map.json"
  run nightly --select-tests reach --write-impact-map "$map" --shared-process "$app/$app/"*.swift
  if [[ "$app" == App ]]; then
    sed -i '' 's/sum >= 1000/sum > 999/' "$file"
  else
    sed -i '' 's/quantity <= 20/quantity < 21/' "$file"
  fi
  git_local commit -qam "Equivalent integer boundary"
  run all --since HEAD~1
  run impact --since HEAD~1 --select-tests impact --impact-map "$map"
  python3 - "$out" "$app" <<'PY' | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
import json,sys,time,statistics
from pathlib import Path
root,app=sys.argv[1:]
def path(s): return Path(root,app+"-"+s)
full,impact=[json.loads(path(label+".json").read_bytes()) for label in ("all","impact")]
def verdicts(r):
    assert not r.get("interrupted") and not r.get("pendingKeys")
    results=sorted((x["mutant"]["key"],x["status"]) for x in r["results"])
    assert results and all(s in ("Killed","Survived","NotReached") for _,s in results), results
    return results
a,b=verdicts(full),verdicts(impact)
assert a==b,(a,b)
selected=impact["testSelection"]["onlyTesting"]
assert selected and not any(w["kind"]=="impactFallback" for w in impact["warnings"]),impact["warnings"]
counts=[r["baseline"]["testCount"] for r in (full,impact)]
assert 0 < counts[1] < counts[0],counts
times=[int(path(label+".seconds").read_text()) for label in ("all","impact")]
m=path("map.json")
samples=[]
for _ in range(25):
    start=time.perf_counter()
    json.loads(m.read_bytes())
    samples.append((time.perf_counter()-start)*1000)
print(f"**{app}** — {len(a)} identical verdicts, {counts[0]} → {counts[1]} tests ({selected}), {times[0]} → {times[1]} s ({times[0]-times[1]} s saved). Map {m.stat().st_size} bytes, median warm Python read + JSON decode {statistics.median(samples):.3f} ms.")
PY
done
