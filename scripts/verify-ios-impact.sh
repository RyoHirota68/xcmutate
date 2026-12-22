#!/bin/bash
# Checks --select-tests impact on iOS apps against runs of all tests (issue #61). For each app, in a temporary git
# repository on a simulator that the script creates and deletes:
#
#   1. a run with --select-tests reach --shared-process writes the impact map (as a nightly run would);
#   2. a commit makes a change that keeps the behavior (an integer boundary written another way);
#   3. the changed lines are run twice with new work directories: against all tests, and with --select-tests impact.
#
# The check fails when impact fell back to the whole selection, did not narrow the tests of the baseline, chose other
# suites than the map has for the changed file, gave no mutants, or gave a verdict that differs from the run of all
# tests for any stable key. The times are of one pair of runs per app, in a fixed order: they say how the two runs
# compared on that machine, not what another app saves.
#
#   scripts/verify-ios-impact.sh <checkout of RyoHirota68/xcmutate-action-test> [SampleApp|App|Bench ...]
#
# SampleApp is Fixtures/SampleApp of this repository (it needs XcodeGen; without it, it is skipped with a message).
# App and Bench come from the checkout of the test repository, at the commit that the benchmark workflow uses.
# Set XCMUTATE_BIN to use an executable that is already built; otherwise .build/debug/xcmutate is used.
set -euo pipefail
# A run without a --shared-process option decides by itself whether to use shared processes (auto, the default). This
# check expects one test process per mutant unless its arguments ask for shared processes or --launch-directly.
one_process_unless_asked() { local a; for a in "$@"; do case "$a" in --shared-process*|--launch-directly) return 0 ;; esac; done; printf '%s\n' --shared-process off; }
repo="$(cd "$(dirname "$0")/.." && pwd)"
bin="${XCMUTATE_BIN:-$repo/.build/debug/xcmutate}"
source_dir="$(cd "$1" && pwd)"
shift
apps=("$@")
[[ ${#apps[@]} -gt 0 ]] || apps=(SampleApp App Bench)
xcodegen="${XCODEGEN:-$(command -v xcodegen || true)}"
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
udid="$(xcrun simctl create "xcmutate-verify-ios-impact-$$" "${device% *}" "${device#* }")"
trap 'xcrun simctl delete "$udid" || true; rm -rf "$out"' EXIT
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl privacy "$udid" grant all dev.xcmutate.SampleApp
git_local() { git -c user.name=check -c user.email=check@example.invalid "$@"; }
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

for app in "${apps[@]}"; do
  root="$out/$app"
  mkdir "$root"
  cd "$root"
  case "$app" in
    SampleApp)
      if [[ -z "$xcodegen" ]]; then
        echo "SampleApp: skipped, XcodeGen is not installed (set XCODEGEN)" | tee -a "$summary"
        continue
      fi
      # The files that git knows, and the project generated from them (committed below with the sources, because
      # the work copy holds the files that git knows)
      # Through a file, not a pipe: tar can stop before the archive's trailing padding, and git archive would then end
      # with SIGPIPE, which pipefail counts as a failure
      git -C "$repo" archive -o "$out/SampleApp.tar" HEAD Fixtures/SampleApp
      tar -x -f "$out/SampleApp.tar" --strip-components 2
      rm -f "$out/SampleApp.tar"
      "$xcodegen" generate --quiet
      # The UI tests are left out, as in scripts/verify-fixture.sh (impact takes no --only-testing)
      project=(--project SampleApp.xcodeproj --scheme SampleApp --skip-testing SampleAppUITests)
      # FeatureA/Validator.swift has a namesake in SampleKit (FeatureB/Validator.swift): both go into the map
      nightly=(SampleApp/Infrastructure/FeatureA/Validator.swift Packages/SampleKit/Sources/SampleKit/FeatureB/Validator.swift)
      file=SampleApp/Infrastructure/FeatureA/Validator.swift
      change='s/s.count >= 3/s.count > 2/'
      ;;
    App)
      cp -R "$source_dir/App/." .
      # Keep the cart out of the code that runs at launch, so that the map can tell the suites apart, and add a
      # suite that does not run Cart.swift
      sed -i '' 's/Text(Cart(.*)/Text("Shop")/' App/AppMain.swift
      echo 'final class OtherTests: XCTestCase { func testOther() { XCTAssertEqual(1, 1) } }' >> AppTests/CartTests.swift
      project=(--project App.xcodeproj --scheme App)
      nightly=(App/*.swift)
      file=App/Cart.swift
      change='s/sum >= 1000/sum > 999/'
      ;;
    Bench)
      cp -R "$source_dir/Bench/." .
      project=(--project Bench.xcodeproj --scheme Bench)
      nightly=(Bench/*.swift)
      file=Bench/Shipping.swift
      change='s/quantity <= 20/quantity < 21/'
      ;;
    *) echo "unknown app: $app (SampleApp, App or Bench)" >&2; exit 64 ;;
  esac
  git_local init -q
  git_local add -A
  git_local commit -qm baseline
  run() {
    local label="$1"
    shift
    local start=$SECONDS
    "$bin" run "${project[@]}" --destination "id=$udid" \
      --work-dir "$out/$app-$label" --no-caffeinate --report "json:$out/$app-$label.json" $(one_process_unless_asked "$@") "$@"
    echo "$((SECONDS-start))" > "$out/$app-$label.seconds"
  }
  map="$out/$app-map.json"
  run nightly --select-tests reach --write-impact-map "$map" --shared-process "${nightly[@]}"
  sed -i '' "$change" "$file"
  if git diff --quiet; then echo "$app: the change did not apply to $file" >&2; exit 1; fi
  git_local commit -qam "Equivalent integer boundary"
  run all --since HEAD~1
  run impact --since HEAD~1 --select-tests impact --impact-map "$map"
  /usr/bin/python3 - "$out" "$app" "$file" <<'PY' | tee -a "$summary"
import json, sys
from pathlib import Path
root, app, changed = sys.argv[1:]
def path(s): return Path(root, app + "-" + s)
full, impact = [json.loads(path(label + ".json").read_bytes()) for label in ("all", "impact")]
def verdicts(r):
    assert not r.get("interrupted") and not r.get("pendingKeys")
    results = sorted((x["mutant"]["key"], x["status"]) for x in r["results"])
    assert results and all(s in ("Killed", "Survived", "NotReached") for _, s in results), results
    return results
a, b = verdicts(full), verdicts(impact)
assert a == b, (a, b)
selection = impact["testSelection"]
assert selection["mode"] == "impact" and selection["onlyTesting"], selection
assert not selection["impact"].get("fallbackReasons"), selection["impact"]
assert not any(w["kind"] == "impactFallback" for w in impact["warnings"]), impact["warnings"]
counts = [r["baseline"]["testCount"] for r in (full, impact)]
assert 0 < counts[1] < counts[0], counts
m = json.loads(path("map.json").read_bytes())
assert changed in m["files"], (changed, sorted(m["files"]))
# SampleApp: the namesake in SampleKit has an entry of its own under its own path (the same suite tests both)
if app == "SampleApp":
    assert "Packages/SampleKit/Sources/SampleKit/FeatureB/Validator.swift" in m["files"], sorted(m["files"])
assert sorted(m["files"][changed]) == sorted(selection["onlyTesting"]), (m["files"][changed], selection["onlyTesting"])
times = [int(path(label + ".seconds").read_text()) for label in ("all", "impact")]
killed = sum(1 for _, s in a if s == "Killed")
print(f"**{app}**: {len(a)} mutants with the same verdict in both runs ({killed} Killed); "
      f"baseline {counts[0]} -> {counts[1]} tests ({', '.join(selection['onlyTesting'])}); "
      f"run {times[0]} s -> {times[1]} s; map {path('map.json').stat().st_size} bytes, "
      f"{len(m['files'])} files, {len(m['suites'])} suites; map for {changed}: {', '.join(m['files'][changed])}")
PY
done
