#!/bin/bash
# Times xcmutate on the iOS app of Fixtures/Benchmark: a cold run, an unchanged repeat, and a repeat after a test
# gets the assertion it was missing (docs/comparison.md#swift-mutation-testing). Opt-in: no pull request check
# runs it.
#
#   scripts/benchmark-xcmutate.sh <SIMULATOR-UDID> <output-dir> [--rounds N] [--parts matched,pr]
#
# Parts:
#   matched  Bench/Checkout.swift at the base commit with equality-flip only (Fixtures/Benchmark/matched.xcmutate.yml):
#            the five edits that swift-mutation-testing's RelationalOperatorReplacement documents for == and !=
#   pr       the base commit and Fixtures/Benchmark/pr.patch on top, with --since the base commit and the default
#            operators
# Each part has two configurations: matched "one-process" (--shared-process off) and "shared" (--shared-process);
# pr "since" (the defaults) and "pr" (--select-tests reach --shared-process, the settings usage.md suggests for pull
# requests). Each configuration of each round runs in a new copy of the fixture, committed to a new git repository
# with a new xcodegen project, and a new work directory, three times in that order:
#   cold       nothing built, nothing kept for --reuse
#   repeat     the same copy and work directory: the build is incremental, and --reuse takes over the Killed results
#   assertion  after the marked line of the part's test ("// missing assertion (<part>): ...") becomes the assertion
# All three runs pass --reuse. Every second round runs the configurations in the opposite order. The simulator stays
# booted; the app is uninstalled from it before each run.
#
# The tool: XCMUTATE_BIN, or this checkout built with `swift build -c release --product xcmutate` (the time of that
# build is written to environment.txt and is not part of any run's time).
#
# Output, in a new directory (one that already has runs/ is refused): <output-dir>/runs/<part>-<config>-<round>/
# <phase>/ holds the command, the log, the JSON report, the progress file and run.json (start, end, exit status) of
# each run; <output-dir>/summary.md and summary.json are written by scripts/benchmark/report.py, which exits with 1
# when a run failed, an edit is missing, extra or duplicated, or a verdict differs from Fixtures/Benchmark/expected.json.
set -uo pipefail

if [[ $# -lt 2 ]]; then
  sed -n '2,29p' "$0" >&2
  exit 64
fi
UDID="$1"
OUT="$(mkdir -p "$2" && cd "$2" && pwd)"
shift 2
ROUNDS=3
PARTS="matched,pr"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds) ROUNDS="$2"; shift 2 ;;
    --parts) PARTS="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 64 ;;
  esac
done

# The report reads every run under runs/: runs of an earlier invocation would be summarized with this one's
# environment.txt
if [[ -e "$OUT/runs" ]]; then
  echo "$OUT already holds runs of an earlier benchmark: give a new output directory" >&2
  exit 64
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="$ROOT/Fixtures/Benchmark"
BUNDLE_ID=dev.xcmutate.Bench

now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }
log() { echo "[$(date '+%H:%M:%S')] $*"; }

command -v xcodegen >/dev/null || { echo "xcodegen is needed to generate the fixture's project" >&2; exit 1; }

# --- The tool ----------------------------------------------------------------------------------------------------
SETUP=""
XCMUTATE="${XCMUTATE_BIN:-}"
if [[ -z "$XCMUTATE" ]]; then
  log "building xcmutate (release) in $ROOT"
  START=$(now)
  (cd "$ROOT" && swift build -c release --product xcmutate) >"$OUT/xcmutate-build.log" 2>&1 \
    || { tail -20 "$OUT/xcmutate-build.log"; exit 1; }
  SETUP="xcmutate build: $(python3 -c "print(round($(now) - $START, 1))") s"
  XCMUTATE="$ROOT/.build/release/xcmutate"
fi
# The runs start the tool inside the copy of the fixture: a relative path is made absolute here
if [[ "$XCMUTATE" == */* && "$XCMUTATE" != /* ]]; then
  XCMUTATE="$(cd "$(dirname "$XCMUTATE")" && pwd)/$(basename "$XCMUTATE")" || exit 1
fi
"$XCMUTATE" --version >/dev/null || exit 1

# --- What the runs ran on ----------------------------------------------------------------------------------------
{
  echo "date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "xcmutate: $("$XCMUTATE" --version)"
  if [[ -z "${XCMUTATE_BIN:-}" ]]; then
    dirty=""
    [[ -n "$(git -C "$ROOT" status --porcelain -- Sources Package.swift Package.resolved)" ]] && dirty=", with uncommitted changes in Sources"
    echo "xcmutate source: commit $(git -C "$ROOT" rev-parse HEAD)$dirty"
  fi
  echo "fixture: Fixtures/Benchmark at commit $(git -C "$ROOT" log -1 --format=%H -- Fixtures/Benchmark)$( [[ -n "$(git -C "$ROOT" status --porcelain -- Fixtures/Benchmark)" ]] && echo ', with uncommitted changes')"
  echo "xcodegen: $(xcodegen --version 2>/dev/null | tail -1)"
  echo "xcode: $(xcodebuild -version | tr '\n' ' ')"
  echo "macos: $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)"
  echo "cpu: $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.ncpu) logical cores"
  echo "memory: $(( $(sysctl -n hw.memsize) / 1073741824 )) GB"
  echo "load at start: $(sysctl -n vm.loadavg)"
  echo "runner: ${BENCH_RUNNER:-a local Mac}"
  xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["udid"] == udid:
            model = d.get("deviceTypeIdentifier", "").split(".")[-1]
            print("simulator: %s, %s, %s, %s" % (d["name"], model, runtime.split(".")[-1], d["state"]))' "$UDID"
  [[ -n "$SETUP" ]] && echo "setup, not in the run times: $SETUP"
  echo "rounds: $ROUNDS, parts: $PARTS"
} >"$OUT/environment.txt"
cat "$OUT/environment.txt"
if ! grep -q '^simulator: .*Booted$' "$OUT/environment.txt"; then
  echo "boot the simulator first: xcrun simctl boot $UDID" >&2
  exit 64
fi
cp "$FIXTURE/expected.json" "$OUT/expected.json"

reset_simulator() {
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1
  true
}

# git with a fixed author and date, so that every copy of the fixture gets the same commits, and without the
# signing, hooks and default branch of the user's configuration
fixed_git() {
  GIT_AUTHOR_NAME=bench GIT_AUTHOR_EMAIL=bench@example.invalid GIT_AUTHOR_DATE=2026-12-01T00:00:00Z \
  GIT_COMMITTER_NAME=bench GIT_COMMITTER_EMAIL=bench@example.invalid GIT_COMMITTER_DATE=2026-12-01T00:00:00Z \
    git -c commit.gpgsign=false -c core.hooksPath=/dev/null -c init.defaultBranch=main "$@"
}

# make_repo <dir> <part>: a new copy of the fixture, with its project, committed; pr adds pr.patch as a second commit
make_repo() {
  local dir="$1" part="$2" file
  rm -rf "$dir" && mkdir -p "$dir" || return 1
  # The files of the fixture that git tracks, or would track (not ignored ones: builds, DerivedData, xcuserdata)
  git -C "$FIXTURE" ls-files --cached --others --exclude-standard . | while IFS= read -r file; do
    [[ -f "$FIXTURE/$file" ]] || continue
    mkdir -p "$dir/$(dirname "$file")" && cp "$FIXTURE/$file" "$dir/$file"
  done
  (cd "$dir" && xcodegen generate --quiet --spec project.yml) >"$dir.xcodegen.log" 2>&1 || { cat "$dir.xcodegen.log"; return 1; }
  fixed_git -C "$dir" init -q && fixed_git -C "$dir" add -A && fixed_git -C "$dir" commit -qm base || return 1
  if [[ "$part" == pr ]]; then
    # The patch adds a test file: the project is generated again so that the test target has it
    fixed_git -C "$dir" apply pr.patch || return 1
    (cd "$dir" && xcodegen generate --quiet --spec project.yml) >>"$dir.xcodegen.log" 2>&1 || { cat "$dir.xcodegen.log"; return 1; }
    fixed_git -C "$dir" add -A && fixed_git -C "$dir" commit -qm head || return 1
  fi
}

# add_assertion <dir> <part>: the marked line of the part's test becomes its assertion
add_assertion() {
  python3 - "$1" "$2" <<'EOF' || return 1
import pathlib, sys
root, part = pathlib.Path(sys.argv[1]), sys.argv[2]
marker = "// missing assertion (%s): " % part
changed = 0
for path in sorted((root / "BenchTests").glob("*.swift")):
    text = path.read_text()
    if marker in text:
        path.write_text(text.replace(marker, ""))
        changed += 1
if changed != 1:
    sys.exit("expected the marker %r in one test file, found it in %d" % (marker, changed))
EOF
  fixed_git -C "$1" commit -qam assertion
}

# run_phase <run-dir> <repo> <work-dir> <phase> <command...>
run_phase() {
  local base="$1" repo="$2" work="$3" phase="$4"
  shift 4
  local dir="$base/$phase"
  mkdir -p "$dir"
  local cmd=("$@" --work-dir "$work" --reuse --no-caffeinate
             --reporter text --reporter json --json-output "$dir/xcmutate.json" --progress-file "$dir/progress.jsonl")
  printf '%q ' "${cmd[@]}" >"$dir/command.txt"
  echo >>"$dir/command.txt"
  reset_simulator
  local start end status
  start=$(now)
  (cd "$repo" && "${cmd[@]}") >"$dir/log.txt" 2>&1
  status=$?
  end=$(now)
  printf '{"phase": "%s", "start": %s, "end": %s, "exitStatus": %s}\n' "$phase" "$start" "$end" "$status" >"$dir/run.json"
  log "  $phase: exit status $status after $(python3 -c "print(round($end - $start))") s"
}

# run_config <part> <config> <round>
run_config() {
  local part="$1" config="$2" round="$3"
  local dir="$OUT/runs/$part-$config-$round"
  local repo="$dir/repo" work="$dir/work"
  rm -rf "$dir" && mkdir -p "$dir"
  log "$part $config round $round"
  if ! make_repo "$repo" "$part"; then
    echo '{"error": "the copy of the fixture could not be made"}' >"$dir/setup-failed.json"
    return 0
  fi
  local cmd=("$XCMUTATE" run --project Bench.xcodeproj --scheme Bench --destination "platform=iOS Simulator,id=$UDID")
  case "$part" in
    matched) cmd+=(--config matched.xcmutate.yml) ;;
    pr) cmd+=(--since "$(git -C "$repo" rev-parse HEAD~1)") ;;
  esac
  case "$config" in
    one-process) cmd+=(--shared-process off) ;;
    shared) cmd+=(--shared-process) ;;
    since) ;;
    pr) cmd+=(--select-tests reach --shared-process) ;;
  esac
  run_phase "$dir" "$repo" "$work" cold "${cmd[@]}"
  run_phase "$dir" "$repo" "$work" repeat "${cmd[@]}"
  if add_assertion "$repo" "$part"; then
    run_phase "$dir" "$repo" "$work" assertion "${cmd[@]}"
  else
    echo '{"error": "the assertion could not be added"}' >"$dir/assertion-failed.json"
  fi
  # Keep the reports and logs, not the copy and the builds.
  rm -rf "$repo" "$work"
  return 0
}

configs_for() {
  case "$1" in
    matched) echo "one-process shared" ;;
    pr) echo "since pr" ;;
    *) echo "unknown part: $1" >&2; exit 64 ;;
  esac
}

IFS=, read -r -a PART_LIST <<<"$PARTS"
for part in "${PART_LIST[@]}"; do configs_for "$part" >/dev/null; done
for round in $(seq 1 "$ROUNDS"); do
  for part in "${PART_LIST[@]}"; do
    read -r -a configs <<<"$(configs_for "$part")"
    if (( round % 2 == 0 )); then
      reversed=()
      for (( i=${#configs[@]}-1; i>=0; i-- )); do reversed+=("${configs[$i]}"); done
      configs=("${reversed[@]}")
    fi
    for config in "${configs[@]}"; do
      run_config "$part" "$config" "$round"
    done
  done
done
reset_simulator

python3 "$ROOT/scripts/benchmark/report.py" "$OUT"
