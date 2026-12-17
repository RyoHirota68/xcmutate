#!/bin/bash
# Times xcmutate and Muter on the same iOS app with app-hosted unit tests (docs/comparison.md#measured-against-muter).
#
#   scripts/benchmark-muter.sh <SIMULATOR-UDID> <output-dir> [--rounds N] [--parts smoke,matched,pr]
#
# The projects come from the sample repository at fixed commits:
#   smoke    App/ of sample pull request 9 (a cart, three tests): each tool on Cart.swift with its default operators
#   matched  Bench/: only == <-> != and && <-> ||, which both tools make in the same way (Muter's operators
#            RelationalOperatorReplacement and ChangeLogicalConnector; xcmutate with Bench/matched.xcmutate.yml)
#   pr       Bench/ at a later commit: Muter on the changed Swift files, xcmutate with --since the earlier commit,
#            each with its default operators
# Each configuration runs once per round; every second round runs them in the opposite order. Every run starts in
# a new clone with nothing built: Muter builds in its copy (<dir>_mutated), xcmutate in its own work directory. The
# simulator stays booted, and the apps are uninstalled from it before each run.
#
# The tools: Muter is built from its tag 17 into <output-dir>/tools (swift build -c release --product muter), and
# xcmutate 0.18.0 is the release archive, checked against its .sha256. MUTER_BIN and XCMUTATE_BIN use other builds.
# Muter's configuration names scripts/muter/xcodebuild as its executable: it gives Muter's coverage run and its
# test-without-building runs a -derivedDataPath in the output directory, and records when each xcodebuild ran.
#
# Output: <output-dir>/runs/<part>-<config>-<round>/ holds the commands, the log, the report and the times of each
# run; <output-dir>/summary.md and summary.json are written by scripts/muter/benchmark-report.py at the end.
set -uo pipefail

if [[ $# -lt 2 ]]; then
  sed -n '2,24p' "$0" >&2
  exit 64
fi
UDID="$1"
OUT="$(mkdir -p "$2" && cd "$2" && pwd)"
shift 2
ROUNDS=3
PARTS="smoke,matched,pr"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds) ROUNDS="$2"; shift 2 ;;
    --parts) PARTS="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 64 ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MUTER_COMMIT=9e46bd62c69ab0c89651dc59d3bca4687ad88a77  # tag 17 (2026-11-25)
XCMUTATE_VERSION=0.18.0
WORKLOAD_REPO="${WORKLOAD_REPO:-https://github.com/RyoHirota68/xcmutate-action-test.git}"
SMOKE_SHA=6e04adb734c744ed273ebc987d3ba9e508462453   # sample pull request 9, branch sample7-ios-simulator
BENCH_BASE=abcad5c796f3b351a7204d8e36c40f6fac963316  # branch benchmark: Bench/ before the change
BENCH_HEAD=264968fefec54cf137dda337dc478d2a68bd9b09  # branch benchmark: Bench/ with the change

now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
log() { echo "[$(date '+%H:%M:%S')] $*"; }

# --- Tools -------------------------------------------------------------------------------------------------------
TOOLS="$OUT/tools"
mkdir -p "$TOOLS"
MUTER="${MUTER_BIN:-}"
if [[ -z "$MUTER" ]]; then
  if [[ ! -x "$TOOLS/muter/.build/release/muter" ]]; then
    log "building Muter $MUTER_COMMIT"
    rm -rf "$TOOLS/muter"
    git init -q "$TOOLS/muter"
    git -C "$TOOLS/muter" remote add origin https://github.com/muter-mutation-testing/muter.git
    git -C "$TOOLS/muter" fetch -q --depth 1 origin "$MUTER_COMMIT" && git -C "$TOOLS/muter" checkout -q FETCH_HEAD || exit 1
    START=$(now)
    (cd "$TOOLS/muter" && swift build -c release --product muter) >"$TOOLS/muter-build.log" 2>&1 || { tail -20 "$TOOLS/muter-build.log"; exit 1; }
    echo "muter build: $(python3 -c "print(round($(now) - $START, 1))") s" >>"$TOOLS/install-times.txt"
  fi
  MUTER="$TOOLS/muter/.build/release/muter"
fi
XCMUTATE="${XCMUTATE_BIN:-}"
if [[ -z "$XCMUTATE" ]]; then
  if [[ ! -x "$TOOLS/xcmutate/bin/xcmutate" ]]; then
    log "downloading xcmutate $XCMUTATE_VERSION"
    START=$(now)
    ARCHIVE="xcmutate-$XCMUTATE_VERSION-macos-universal.tar.gz"
    URL="https://github.com/RyoHirota68/xcmutate/releases/download/v$XCMUTATE_VERSION/$ARCHIVE"
    (cd "$TOOLS" && curl -fsSLO "$URL" && curl -fsSLO "$URL.sha256" && shasum -a 256 -c "$ARCHIVE.sha256") || exit 1
    rm -rf "$TOOLS/xcmutate" && mkdir -p "$TOOLS/xcmutate"
    tar -xzf "$TOOLS/$ARCHIVE" -C "$TOOLS/xcmutate" || exit 1
    found=$(find "$TOOLS/xcmutate" -type f -name xcmutate -perm -u+x | head -1)
    [[ -n "$found" ]] || { echo "no xcmutate binary in $ARCHIVE" >&2; exit 1; }
    mkdir -p "$TOOLS/xcmutate/bin"
    [[ "$found" == "$TOOLS/xcmutate/bin/xcmutate" ]] || ln -sf "$found" "$TOOLS/xcmutate/bin/xcmutate"
    echo "xcmutate download: $(python3 -c "print(round($(now) - $START, 1))") s" >>"$TOOLS/install-times.txt"
  fi
  XCMUTATE="$TOOLS/xcmutate/bin/xcmutate"
fi
"$MUTER" --version >/dev/null || exit 1
"$XCMUTATE" --version >/dev/null || exit 1

# --- What the runs ran on ----------------------------------------------------------------------------------------
{
  echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "muter: $("$MUTER" --version) (commit $MUTER_COMMIT)"
  echo "xcmutate: $("$XCMUTATE" --version)"
  echo "workload: $WORKLOAD_REPO smoke=$SMOKE_SHA base=$BENCH_BASE head=$BENCH_HEAD"
  echo "xcode: $(xcodebuild -version | tr '\n' ' ')"
  echo "macos: $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)"
  echo "cpu: $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) logical cores, $(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || echo '?') performance cores"
  echo "memory: $(( $(sysctl -n hw.memsize) / 1073741824 )) GB"
  echo "runner: ${BENCH_RUNNER:-a local Mac}"
  xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["udid"] == udid:
            model = d.get("deviceTypeIdentifier", "").split(".")[-1]
            print("simulator: %s, %s, %s, %s" % (d["name"], model, runtime.split(".")[-1], d["state"]))' "$UDID"
  [[ -f "$TOOLS/install-times.txt" ]] && sed 's/^/setup, not in the run times: /' "$TOOLS/install-times.txt"
} >"$OUT/environment.txt"
cat "$OUT/environment.txt"
if ! grep -q '^simulator: .*Booted$' "$OUT/environment.txt"; then
  echo "boot the simulator first: xcrun simctl boot $UDID" >&2
  exit 64
fi

# --- The workload ------------------------------------------------------------------------------------------------
MIRROR="$OUT/workload.git"
if [[ ! -d "$MIRROR" ]]; then
  git clone -q --mirror "$WORKLOAD_REPO" "$MIRROR" || exit 1
fi
for sha in "$SMOKE_SHA" "$BENCH_BASE" "$BENCH_HEAD"; do
  git -C "$MIRROR" cat-file -e "$sha^{commit}" || { echo "commit $sha is not in $WORKLOAD_REPO" >&2; exit 1; }
done

# fresh_clone <dir> <sha>: a new clone with nothing built in it
fresh_clone() {
  rm -rf "$1"
  git clone -q "$MIRROR" "$1" && git -C "$1" checkout -q "$2"
}

reset_simulator() {
  xcrun simctl terminate "$UDID" dev.example.App >/dev/null 2>&1
  xcrun simctl terminate "$UDID" dev.example.Bench >/dev/null 2>&1
  xcrun simctl uninstall "$UDID" dev.example.App >/dev/null 2>&1
  xcrun simctl uninstall "$UDID" dev.example.Bench >/dev/null 2>&1
  true
}

# muter_config <file> <project dir name>: Muter's configuration, with scripts/muter/xcodebuild as executable
muter_config() {
  cat >"$1" <<EOF
executable: $ROOT/scripts/muter/xcodebuild
arguments:
- -project
- $2.xcodeproj
- -scheme
- $2
- -destination
- platform=iOS Simulator,id=$UDID
- test
exclude:
- $2Tests/
EOF
}

# run_one <part> <config> <round>
run_one() {
  local part="$1" config="$2" round="$3"
  local dir="$OUT/runs/$part-$config-$round"
  local repo="$dir/repo" sha project
  case "$part" in
    smoke) sha=$SMOKE_SHA; project=App ;;
    matched) sha=$BENCH_BASE; project=Bench ;;
    pr) sha=$BENCH_HEAD; project=Bench ;;
  esac
  rm -rf "$dir" && mkdir -p "$dir"
  fresh_clone "$repo" "$sha" || return 1
  reset_simulator
  local cmd=()
  case "$config" in
    muter)
      muter_config "$dir/muter.conf.yml" "$project"
      cmd=("$MUTER" run --configuration "$dir/muter.conf.yml" --skip-update-check --format json --output "$dir/muter.json")
      case "$part" in
        smoke) cmd+=(--files-to-mutate App/Cart.swift) ;;
        matched) cmd+=(--operators RelationalOperatorReplacement ChangeLogicalConnector) ;;
        pr)
          # Muter takes one file per --files-to-mutate, relative to the directory it runs in.
          local file
          while IFS= read -r file; do
            cmd+=(--files-to-mutate "${file#Bench/}")
          done < <(git -C "$repo" diff --name-only --diff-filter=AM "$BENCH_BASE" "$BENCH_HEAD" -- 'Bench/Bench/*.swift')
          ;;
      esac
      ;;
    xcmutate|xcmutate-shared|xcmutate-pr)
      cmd=("$XCMUTATE" run --project "$project/$project.xcodeproj" --scheme "$project"
           --destination "platform=iOS Simulator,id=$UDID" --only-testing "${project}Tests"
           --work-dir "$dir/work" --no-caffeinate
           --reporter text --reporter json --json-output "$dir/xcmutate.json" --progress-file "$dir/progress.jsonl")
      case "$part" in
        smoke) cmd+=(App/App/Cart.swift) ;;
        matched) cmd+=(--config Bench/matched.xcmutate.yml) ;;
        pr) cmd+=(--since "$BENCH_BASE") ;;
      esac
      # Without an option the tool would decide itself (auto, the default): "xcmutate" is one process per mutant
      [[ "$config" == xcmutate ]] && cmd+=(--shared-process off)
      [[ "$config" == xcmutate-shared ]] && cmd+=(--shared-process)
      [[ "$config" == xcmutate-pr ]] && cmd+=(--select-tests reach --shared-process)
      ;;
  esac
  printf '%q ' "${cmd[@]}" >"$dir/command.txt"
  echo >>"$dir/command.txt"
  local cwd="$repo"
  [[ "$config" == muter ]] && cwd="$repo/$project"
  echo "cwd: ${cwd#"$dir/"}" >>"$dir/command.txt"
  log "$part $config round $round"
  local start end status
  start=$(now)
  (cd "$cwd" && BENCH_MUTER_DERIVED_DATA="$dir/muter-derived-data" BENCH_MUTER_TIMES="$dir/xcodebuild-times.tsv" \
     "${cmd[@]}") >"$dir/log.txt" 2>&1
  status=$?
  end=$(now)
  printf '{"part": "%s", "config": "%s", "round": %s, "start": %s, "end": %s, "exitStatus": %s}\n' \
    "$part" "$config" "$round" "$start" "$end" "$status" >"$dir/run.json"
  log "  exit status $status after $(python3 -c "print(round($end - $start))") s"
  # Keep the reports and logs, not the clone and the builds.
  if [[ -d "$repo/${project}_muter_logs" ]]; then
    mv "$repo/${project}_muter_logs" "$dir/muter-logs"
    # Muter names its log folder after the date and each log after the
    # mutant, with colons in both; artifact uploads refuse those names.
    find "$dir/muter-logs" -depth -name '*:*' | while IFS= read -r p; do
      mv "$p" "$(dirname "$p")/$(basename "$p" | tr ':' '-')"
    done
  fi
  rm -rf "$repo" "$dir/work" "$dir/muter-derived-data" "$cwd"_mutated
  return 0
}

configs_for() {
  case "$1" in
    smoke) echo "muter xcmutate xcmutate-shared" ;;
    matched) echo "muter xcmutate xcmutate-shared" ;;
    pr) echo "muter xcmutate xcmutate-pr" ;;
  esac
}

IFS=, read -r -a PART_LIST <<<"$PARTS"
for round in $(seq 1 "$ROUNDS"); do
  for part in "${PART_LIST[@]}"; do
    read -r -a configs <<<"$(configs_for "$part")"
    if (( round % 2 == 0 )); then
      reversed=()
      for (( i=${#configs[@]}-1; i>=0; i-- )); do reversed+=("${configs[$i]}"); done
      configs=("${reversed[@]}")
    fi
    for config in "${configs[@]}"; do
      run_one "$part" "$config" "$round"
    done
  done
done
reset_simulator

git -C "$MIRROR" diff -U0 "$BENCH_BASE" "$BENCH_HEAD" -- Bench/Bench >"$OUT/pr.diff"
python3 "$ROOT/scripts/muter/benchmark-report.py" "$OUT"
