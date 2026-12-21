#!/bin/bash
# Creates and deletes iOS simulators for the checks of this repository, so that a check never needs a simulator that
# someone else uses. Every simulator it creates is named xcmutate-tmp-<label>-<random>, and it deletes only simulators
# with such a name.
#
#   scripts/temp-simulator.sh create [--label <text>] [--shut-down] [--grant <bundle id>]... [--device-type <id>] [--runtime <id>]
#       Creates a simulator of the newest iOS runtime (not one made for a single device model) and its first iPhone,
#       boots it and waits until it has booted, and grants it every privacy service for each --grant (default:
#       dev.xcmutate.SampleApp, the fixture app; simctl grants only on a booted simulator). With --shut-down it then
#       shuts it down again. Prints the UDID, and only that, on standard output:
#           udid="$(scripts/temp-simulator.sh create)"
#       The label defaults to the name of the checkout's directory (a worktree's branch, as a rule). The UDID is
#       recorded in .build/temp-simulators of this checkout, for delete-mine.
#   scripts/temp-simulator.sh delete <UDID>...
#       Shuts down and deletes these simulators. Refuses a simulator whose name does not start with xcmutate-tmp-.
#   scripts/temp-simulator.sh delete-mine
#       Deletes the simulators recorded in .build/temp-simulators of this checkout (those that still exist): for what
#       was left behind, when no check of this checkout is running. After a check, delete its own UDID instead.
#   scripts/temp-simulator.sh list
#       The simulators named xcmutate-tmp-*, with their state; "here" marks those this checkout created.
#
# Environment: TEMP_SIMULATOR_RECORD (default <checkout>/.build/temp-simulators).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="xcmutate-tmp-"
RECORD="${TEMP_SIMULATOR_RECORD:-$REPO/.build/temp-simulators}"

die() { echo "temp-simulator: $*" >&2; exit 1; }
usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 64
}

# name_of <UDID>: the simulator's name, empty when there is none with this UDID
name_of() {
  local devices
  # Read the list first: python stops reading early, which would end simctl with SIGPIPE under pipefail
  devices="$(xcrun simctl list devices -j)"
  /usr/bin/python3 -c '
import json, sys
for runtime in json.load(sys.stdin)["devices"].values():
    for d in runtime:
        if d["udid"].upper() == sys.argv[1].upper():
            print(d["name"])
' "$1" <<<"$devices"
}

# with_record <command...>: runs the command while holding the lock of the record, so that two invocations in one
# checkout do not lose each other's lines
with_record() {
  local lock="$RECORD.lock" tries=0
  mkdir -p "$(dirname "$RECORD")"
  until mkdir "$lock" 2>/dev/null; do
    tries=$((tries + 1))
    [[ $tries -lt 300 ]] || die "the record is locked by $lock; remove it if no other invocation is running"
    sleep 0.1
  done
  local status=0
  "$@" || status=$?
  rmdir "$lock"
  return $status
}
remember_now() { echo "$1 $2" >>"$RECORD"; }
forget_now() {
  [[ -f "$RECORD" ]] || return 0
  local new
  new="$(mktemp "$RECORD.XXXXXX")"
  grep -v "^$1 " "$RECORD" >"$new" || true
  mv "$new" "$RECORD"
}
forget() { with_record forget_now "$1"; }   # forget <UDID>: remove it from the record

upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

delete_one() {
  local udid name
  udid="$(upper "$1")"   # simctl lists UDIDs in upper case
  name="$(name_of "$udid")"
  if [[ -z "$name" ]]; then
    echo "temp-simulator: no simulator $udid (already deleted)" >&2
    forget "$udid"
    return 0
  fi
  [[ "$name" == "$PREFIX"* ]] || die "$udid is \"$name\", which this script did not create: not deleted"
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid"
  forget "$udid"
  echo "temp-simulator: deleted $name ($udid)" >&2
}

command="${1:-}"
[[ $# -gt 0 ]] && shift
case "$command" in
  create)
    label="$(basename "$REPO")"
    shut_down=0
    grants=()
    device_type=""
    runtime=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --label) label="${2:?--label needs a text}"; shift ;;
        --shut-down) shut_down=1 ;;
        --grant) grants+=("${2:?--grant needs a bundle id}"); shift ;;
        --device-type) device_type="${2:?--device-type needs an identifier}"; shift ;;
        --runtime) runtime="${2:?--runtime needs an identifier}"; shift ;;
        *) usage ;;
      esac
      shift
    done
    [[ ${#grants[@]} -gt 0 ]] || grants=(dev.xcmutate.SampleApp)
    label="$(printf '%s' "$label" | tr -c 'A-Za-z0-9.-' '-' | cut -c1-40)"
    if [[ -z "$device_type" || -z "$runtime" ]]; then
      runtimes_json="$(xcrun simctl list runtimes available -j)"
      chosen="$(/usr/bin/python3 -c '
import json, re, sys
# The newest iOS runtime that is not one for a single device model (named like iOS-27-2-iPhone19-4), and its first iPhone
# (or the given runtime, and the newest runtime that supports the given device type)
wanted_runtime, wanted_device = sys.argv[1], sys.argv[2]
runtimes = [r for r in json.load(sys.stdin)["runtimes"] if r.get("platform") == "iOS"
            and (r["identifier"] == wanted_runtime if wanted_runtime else re.fullmatch(r".*\.iOS-[0-9]+(-[0-9]+)*", r["identifier"]))]
for runtime in sorted(runtimes, key=lambda r: tuple(map(int, r["version"].split("."))), reverse=True):
    for d in runtime.get("supportedDeviceTypes", []):
        if (d["identifier"] == wanted_device) if wanted_device else d.get("productFamily") == "iPhone":
            print(d["identifier"], runtime["identifier"])
            sys.exit()
sys.exit("temp-simulator: no available iOS runtime with " + (wanted_device or "an iPhone") + (f" ({wanted_runtime})" if wanted_runtime else ""))
' "$runtime" "$device_type" <<<"$runtimes_json")"
      [[ -n "$device_type" ]] || device_type="${chosen% *}"
      [[ -n "$runtime" ]] || runtime="${chosen#* }"
    fi
    name="$PREFIX$label-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
    udid="$(xcrun simctl create "$name" "$device_type" "$runtime")"
    with_record remember_now "$udid" "$name"
    # From here on, a failure deletes the simulator again
    trap 'delete_one "$udid" || true' EXIT
    xcrun simctl boot "$udid"
    xcrun simctl bootstatus "$udid" -b >/dev/null
    for bundle in "${grants[@]}"; do
      xcrun simctl privacy "$udid" grant all "$bundle"
    done
    state=booted
    if [[ $shut_down -eq 1 ]]; then
      xcrun simctl shutdown "$udid"
      state="shut down"
    fi
    trap - EXIT
    echo "temp-simulator: created $name ($udid, ${device_type##*.}, ${runtime##*.}), $state" >&2
    echo "$udid"
    ;;
  delete)
    [[ $# -gt 0 ]] || usage
    for udid in "$@"; do delete_one "$udid"; done
    ;;
  delete-mine)
    if [[ ! -s "$RECORD" ]]; then echo "temp-simulator: none recorded in $RECORD" >&2; exit 0; fi
    while read -r udid _; do
      [[ -n "$udid" ]] && delete_one "$udid"
    done < <(cat "$RECORD")
    ;;
  list)
    devices="$(xcrun simctl list devices -j)"
    mine="$(cut -d ' ' -f 1 "$RECORD" 2>/dev/null || true)"
    /usr/bin/python3 -c '
import json, sys
mine = set(sys.argv[2].split())
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["name"].startswith(sys.argv[1]):
            print(d["udid"], d["state"], d["name"], runtime.rsplit(".", 1)[-1], "here" if d["udid"] in mine else "")
' "$PREFIX" "$mine" <<<"$devices"
    ;;
  *) usage ;;
esac
