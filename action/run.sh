#!/bin/bash
# Step of the GitHub Action (action.yml): runs the tool, writes the Markdown report to the job summary, prints the
# undetected mutants as annotations, and records the exit code for the last step (so that the reports are uploaded
# before the job fails).
#
# Environment: the INPUT_* variables of action.yml, DESTINATION_MODE (check-inputs.sh), and GitHub's GITHUB_OUTPUT, GITHUB_STEP_SUMMARY,
# GITHUB_EVENT_NAME, GITHUB_BASE_REF.
set -uo pipefail

# test-only-pull-requests: compare. In a pull request, compare-tests.py decides whether the pull request changes only
# tests; then it runs this script twice (tests before and after) and compares, otherwise once, as usual. It records
# the state of the comparison (comparison-status, comparison-lost, comparison-reason), which the input fail-on-lost
# turns into the result of the job in the last step (result.sh)
if [[ -n "${INPUT_FAIL_ON_LOST:-}" && "$INPUT_FAIL_ON_LOST" != true && "$INPUT_FAIL_ON_LOST" != false ]]; then
  echo "::error::the input fail-on-lost is true or false, not \"$INPUT_FAIL_ON_LOST\"."
  echo "exit-code=64" >>"$GITHUB_OUTPUT"
  exit 0
fi
if [[ "${INPUT_FAIL_ON_LOST:-false}" == true && "${INPUT_TEST_ONLY_PULL_REQUESTS:-}" != compare ]]; then
  echo "::error::the input fail-on-lost needs test-only-pull-requests: compare (it fails the job for detections that a pull request of tests only loses)."
  echo "exit-code=64" >>"$GITHUB_OUTPUT"
  exit 0
fi
if [[ "${INPUT_FAIL_ON_LOST:-false}" == true && -n "${INPUT_MAX_MUTANTS:-}" && "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then
  # The mutants that a sample leaves out have no verdict before the change, so the comparison is never complete
  echo "::error::the input fail-on-lost cannot be combined with max-mutants: a sample does not show that the pull request keeps its detections."
  echo "exit-code=64" >>"$GITHUB_OUTPUT"
  exit 0
fi
if [[ "${INPUT_FAIL_ON_LOST:-false}" == true && "${INPUT_SINCE:-}" == none && "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then
  # Without a base there is never a comparison, so no pull request could pass the gate
  echo "::error::the input fail-on-lost needs a base to compare with: leave since empty (the base branch of the pull request) or name a ref, not none."
  echo "exit-code=64" >>"$GITHUB_OUTPUT"
  exit 0
fi
if [[ -n "${INPUT_TEST_ONLY_IMPACT_MAP:-}" && -f "$INPUT_TEST_ONLY_IMPACT_MAP" ]] \
  && [[ -n "$(git ls-files --others --exclude-standard -- "$INPUT_TEST_ONLY_IMPACT_MAP" 2>/dev/null)" ]]; then
  # A map that the workflow downloaded into the checkout is not a change of the pull request: a run that found it in
  # git status would be recorded as one of uncommitted changes, whether or not a comparison runs. The characters that
  # a pattern of .gitignore reads as its own are taken literally
  map_dir="$(dirname "$INPUT_TEST_ONLY_IMPACT_MAP")"
  map_path="$(git -C "$map_dir" rev-parse --show-prefix 2>/dev/null)$(basename "$INPUT_TEST_ONLY_IMPACT_MAP")"
  map_pattern="/$(printf '%s' "$map_path" | sed 's/[][*?\\!#]/\\&/g')"
  map_exclude="$(git rev-parse --git-path info/exclude)"
  if ! grep -qxF -- "$map_pattern" "$map_exclude" 2>/dev/null; then
    mkdir -p "$(dirname "$map_exclude")"
    printf '\n# xcmutate action: the map of test-only-impact-map\n%s\n' "$map_pattern" >>"$map_exclude"
  fi
fi
if [[ -n "${INPUT_TEST_ONLY_IMPACT_MAP:-}" && "${INPUT_TEST_ONLY_PULL_REQUESTS:-}" != compare ]]; then
  # The map only narrows the comparison: the usual run is the same with or without it
  echo "::warning::xcmutate: test-only-impact-map is used only with test-only-pull-requests: compare; it is ignored."
fi
if [[ -n "${INPUT_TEST_ONLY_PULL_REQUESTS:-}" ]]; then
  if [[ "$INPUT_TEST_ONLY_PULL_REQUESTS" != compare ]]; then
    echo "::error::the input test-only-pull-requests is empty or compare, not \"$INPUT_TEST_ONLY_PULL_REQUESTS\"."
    echo "exit-code=64" >>"$GITHUB_OUTPUT"
    exit 0
  fi
  if [[ "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then
    if command -v python3 >/dev/null; then
      exec python3 "$(dirname "$0")/compare-tests.py"
    fi
    if [[ "${INPUT_FAIL_ON_LOST:-false}" == true ]]; then
      # Without the comparison no pull request could pass the gate, not even one that changes production code
      echo "::error::the input fail-on-lost needs python3 on the runner, for the comparison of test-only-pull-requests (the swift Docker images have none)."
      echo "exit-code=64" >>"$GITHUB_OUTPUT"
      exit 0
    fi
    echo "::warning::xcmutate: test-only-pull-requests: there is no python3 on this runner, which the comparison needs; one run as usual."
    printf 'comparison-status=incomplete\ncomparison-lost=\ncomparison-reason=there is no python3 on this runner, which the comparison needs\ncomparison-scope=\n' >>"$GITHUB_OUTPUT"
  else
    printf 'comparison-status=not-applicable\ncomparison-lost=\ncomparison-reason=the event is %s, not pull_request\ncomparison-scope=\n' "${GITHUB_EVENT_NAME:-unknown}" >>"$GITHUB_OUTPUT"
  fi
  unset INPUT_TEST_ONLY_PULL_REQUESTS INPUT_FAIL_ON_LOST
fi
unset INPUT_TEST_ONLY_IMPACT_MAP

REPORTS="${INPUT_REPORT_DIRECTORY:-mutation-report}"
# The default work directory is under the runner's temporary directory, as the environment names it (inside a container, too)
if [[ -z "${INPUT_WORK_DIR:-}" && -n "${RUNNER_TEMP:-}" ]]; then INPUT_WORK_DIR="$RUNNER_TEMP/xcmutate-work"; fi
mkdir -p "$REPORTS"
# Reports of an earlier run in the same directory (a self-hosted runner, a restored cache) must not be taken for
# the reports of this one when this one fails before it writes any
for old in mutation.json mutation.md mutation.html mutation.sarif agent.json progress.jsonl comment.md comparison.json before.json acceptance-changes.json comparison-scope.json; do
  if [[ -e "$REPORTS/$old" ]]; then rm -f "${REPORTS:?}/$old"; fi
done
if [[ -d "$REPORTS/warning-logs" ]]; then rm -rf "${REPORTS:?}/warning-logs"; fi
arguments=(run)

containers=0
if [[ -n "${INPUT_PROJECT:-}" ]]; then arguments+=(--project "$INPUT_PROJECT"); containers=$((containers + 1)); fi
if [[ -n "${INPUT_WORKSPACE:-}" ]]; then arguments+=(--workspace "$INPUT_WORKSPACE"); containers=$((containers + 1)); fi
if [[ -n "${INPUT_PACKAGE:-}" ]]; then arguments+=(--package "$INPUT_PACKAGE"); containers=$((containers + 1)); fi
if [[ "$containers" != 1 ]]; then
  echo "::error::give exactly one of the inputs project, workspace and package."
  echo "exit-code=64" >>"$GITHUB_OUTPUT"
  exit 0
fi
if [[ "$(uname -s)" == Linux ]]; then
  if [[ -z "${INPUT_PACKAGE:-}" || -n "${INPUT_SCHEME:-}${INPUT_DESTINATION:-}" ]]; then
    echo "::error::on Linux the action runs a Swift package with swift test: give the input package, and no scheme or destination."
    echo "exit-code=64" >>"$GITHUB_OUTPUT"
    exit 0
  fi
  arguments+=(--runner swiftpm)
else
  if [[ -z "${INPUT_SCHEME:-}" ]]; then
    echo "::error::give the input scheme: on macOS the tests are built and run by xcodebuild."
    echo "exit-code=64" >>"$GITHUB_OUTPUT"
    exit 0
  fi
  arguments+=(--scheme "$INPUT_SCHEME")
  # Where the destination comes from (check-inputs.sh): the input; --destination in args (nothing to add); the config
  # file, with platform=macOS as a default that the tool uses only when the file has none; or platform=macOS
  if [[ -n "${INPUT_DESTINATION:-}" ]]; then
    arguments+=(--destination "$INPUT_DESTINATION")
  elif [[ "${DESTINATION_MODE:-default}" == "profile" ]]; then
    export XCMUTATE_ACTION_DEFAULT_DESTINATION=platform=macOS
  elif [[ "${DESTINATION_MODE:-default}" != "args" ]]; then
    arguments+=(--destination platform=macOS)
  fi
fi
# The tool's messages about the destination name the inputs of the action
export XCMUTATE_GITHUB_ACTION=1

# The lines to look at: what the pull request changes, unless the workflow says otherwise
SINCE="${INPUT_SINCE:-}"
if [[ -z "$SINCE" && "${GITHUB_EVENT_NAME:-}" == pull_request* && -n "${GITHUB_BASE_REF:-}" ]]; then
  SINCE="origin/$GITHUB_BASE_REF"
fi
if [[ -n "$SINCE" && "$SINCE" != "none" ]]; then
  if ! git rev-parse --verify --quiet "$SINCE^{commit}" >/dev/null; then
    # A checkout with the default depth has only the merge commit of the pull request
    branch="${SINCE#origin/}"
    git fetch --no-tags --quiet origin "+refs/heads/$branch:refs/remotes/origin/$branch" || true
  fi
  if [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == "true" ]]; then
    echo "::warning::the checkout is shallow: \"git diff\" against $SINCE may show more than the pull request changes. Use actions/checkout with fetch-depth: 0."
  fi
  arguments+=(--since "$SINCE")
fi

if [[ -n "${INPUT_SELECT_TESTS:-}" && "$INPUT_SELECT_TESTS" != "none" ]]; then arguments+=(--select-tests "$INPUT_SELECT_TESTS"); fi
if [[ "${INPUT_SHARED_PROCESS:-auto}" == "true" ]]; then arguments+=(--shared-process); fi
if [[ "${INPUT_SHARED_PROCESS:-auto}" == "false" ]]; then arguments+=(--shared-process off); fi
# compare-tests.py: the accepted mutants of the merge base, for both runs, when the pull request changes the file
if [[ -n "${XCMUTATE_COMPARISON_ACCEPTED:-}" ]]; then arguments+=(--accepted "$XCMUTATE_COMPARISON_ACCEPTED"); fi
if [[ -n "${INPUT_BASELINE_REPORT:-}" ]]; then arguments+=(--baseline-report "$INPUT_BASELINE_REPORT"); fi
if [[ -n "${INPUT_FAIL_UNDER:-}" ]]; then arguments+=(--fail-under "$INPUT_FAIL_UNDER"); fi
if [[ "${INPUT_FAIL_ON_SURVIVED:-false}" == "true" ]]; then arguments+=(--fail-on-survived); fi
if [[ "${INPUT_STOP_WHEN_GATE_DECIDED:-false}" == "true" ]]; then arguments+=(--stop-when-gate-decided); fi
if [[ -n "${INPUT_PROFILE:-}" ]]; then arguments+=(--profile "$INPUT_PROFILE"); fi
if [[ -n "${INPUT_MAX_MUTANTS:-}" ]]; then arguments+=(--max-mutants "$INPUT_MAX_MUTANTS"); fi
if [[ -n "${INPUT_TIME_LIMIT:-}" ]]; then arguments+=(--time-limit "$INPUT_TIME_LIMIT"); fi
if [[ -n "${INPUT_WORK_DIR:-}" ]]; then arguments+=(--work-dir "$INPUT_WORK_DIR"); fi
if [[ -n "${INPUT_PACKAGE_CACHE:-}" && -d "${INPUT_PACKAGE_CACHE}" ]]; then arguments+=(--package-cache "$INPUT_PACKAGE_CACHE"); fi

# The progress file is uploaded with the reports: for a job that was cancelled or timed out, it shows how far the run got.
# agent.json is the report for coding agents (docs/agent-integration.md): a reviewer can hand it to one with the artifact.
# compare-tests.py names another file for the run with the tests before a change (XCMUTATE_COMPARISON_PROGRESS)
arguments+=(--no-caffeinate --progress-file "${XCMUTATE_COMPARISON_PROGRESS:-$REPORTS/progress.jsonl}" --reporter text --report "json:$REPORTS/mutation.json" --report "markdown:$REPORTS/mutation.md" --report "html:$REPORTS/mutation.html" --report "agent:$REPORTS/agent.json")
# A release before the sarif report (input version) does not know the format: no SARIF then, rather than a failed run
# (the help in a variable first: with pipefail, grep -q ending early would fail the pipe)
run_help="$(xcmutate run --help 2>/dev/null || true)"
if grep -qw sarif <<<"$run_help"; then
  arguments+=(--report "sarif:$REPORTS/mutation.sarif")
else
  echo "xcmutate: this version of the tool has no sarif report; mutation.sarif is not written"
fi
if [[ "${INPUT_ANNOTATIONS:-true}" == "true" ]]; then arguments+=(--report "github:-"); fi
if [[ "${INPUT_PULL_REQUEST_COMMENT:-false}" == "true" ]]; then arguments+=(--report "comment:$REPORTS/comment.md"); fi

# Further arguments: one per line, taken as they are (no word splitting, so values may hold spaces)
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  if [[ -n "$line" ]]; then arguments+=("$line"); fi
done <<<"${INPUT_ARGS:-}"

# Files: one per line when the input has several lines (a path may then hold spaces), otherwise separated by spaces.
# A line or word that is not the path of a file is expanded as a shell pattern.
if [[ "${INPUT_FILES:-}" == *$'\n'* ]]; then
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" ]] || continue
    if [[ -e "$line" ]]; then
      arguments+=("$line")
    else
      matches=()
      while IFS= read -r match; do matches+=("$match"); done < <(compgen -G "$line" || true)
      if [[ ${#matches[@]} -gt 0 ]]; then arguments+=("${matches[@]}"); else arguments+=("$line"); fi
    fi
  done <<<"$INPUT_FILES"
else
  for file in ${INPUT_FILES:-}; do arguments+=("$file"); done
fi

printf 'xcmutate'; printf ' %q' "${arguments[@]}"; printf '\n'
xcmutate "${arguments[@]}"
status=$?

# The package cache is filled from the first build, for the workflow's cache step to keep
if [[ -n "${INPUT_PACKAGE_CACHE:-}" && ! -d "$INPUT_PACKAGE_CACHE" && -d "${INPUT_WORK_DIR:-}/DerivedData/SourcePackages" ]]; then
  mkdir -p "$(dirname "$INPUT_PACKAGE_CACHE")"
  cp -Rc "$INPUT_WORK_DIR/DerivedData/SourcePackages" "$INPUT_PACKAGE_CACHE" 2>/dev/null || cp -R "$INPUT_WORK_DIR/DerivedData/SourcePackages" "$INPUT_PACKAGE_CACHE" || true
fi

# The logs and screenshots that the warnings name are in the work directory, which is gone when the job ends: copied
# into the report directory (warning-logs/, with their paths below the work directory), so that the artifact holds
# them. At most 20 MB a file and 100 MB in all
if [[ "${INPUT_WARNING_LOGS:-false}" != "true" ]]; then
  if [[ -f "$REPORTS/mutation.json" && -n "${INPUT_WORK_DIR:-}" ]] && grep -qF "$INPUT_WORK_DIR/logs/" "$REPORTS/mutation.json"; then
    echo "xcmutate: the warnings name logs in the work directory, which is gone when the job ends; the input warning-logs: true puts them into the artifact (read first what it says about the output of the tests)"
  fi
elif [[ -f "$REPORTS/mutation.json" && -n "${INPUT_WORK_DIR:-}" && -d "$INPUT_WORK_DIR" ]]; then
  work="$(cd "$INPUT_WORK_DIR" && pwd -P)"
  named="$(mktemp)"
  if [[ ! -x /usr/bin/python3 && "$(uname -s)" == Linux ]]; then
    swift - "$REPORTS/mutation.json" <<'SWIFT' >"$named" 2>/dev/null || true
import Foundation
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments.last!))
let report = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
for warning in report["warnings"] as? [[String: Any]] ?? [] { print(warning["message"] as? String ?? "") }
SWIFT
  else
    /usr/bin/python3 - "$REPORTS/mutation.json" <<'PY' >"$named" 2>/dev/null || true
import json, sys
for warning in json.load(open(sys.argv[1], encoding="utf-8")).get("warnings", []):
    print(warning.get("message", ""))
PY
  fi
  total=0
  copied=0
  skipped=0
  while IFS= read -r path; do
    path="${path%.}"
    for base in "$INPUT_WORK_DIR" "$work"; do
      [[ "$path" == "$base"/* ]] || continue
      relative="${path#"$base"/}"
      [[ -f "$path" && "$relative" != *..* ]] || break
      size=$(wc -c <"$path" | tr -d ' ')
      if (( size > 20000000 || total + size > 100000000 )); then skipped=$((skipped + 1)); break; fi
      mkdir -p "$REPORTS/warning-logs/$(dirname "$relative")"
      cp "$path" "$REPORTS/warning-logs/$relative" && total=$((total + size)) && copied=$((copied + 1))
      break
    done
  done < <(grep -oE '/[^ ,;:()"]+[.](log|png|txt)' "$named" | sort -u)
  rm -f "$named"
  if (( copied > 0 )); then echo "xcmutate: $copied files that the warnings name were copied to $REPORTS/warning-logs (paths below the work directory)"; fi
  if (( skipped > 0 )); then echo "xcmutate: $skipped files that the warnings name were not copied (more than 20 MB, or 100 MB in all)"; fi
fi

if [[ -f "$REPORTS/mutation.md" && -n "${GITHUB_STEP_SUMMARY:-}" ]]; then cat "$REPORTS/mutation.md" >>"$GITHUB_STEP_SUMMARY"; fi
{
  echo "exit-code=$status"
  if [[ -f "$REPORTS/mutation.json" ]]; then
    echo "report=$REPORTS/mutation.json"
    if [[ ! -x /usr/bin/python3 && "$(uname -s)" == Linux ]]; then
      # The swift images have no Python
      swift - "$REPORTS/mutation.json" <<'SWIFT' || true
import Foundation
struct Report: Decodable {
    struct Result: Decodable { let status: String }
    let score: Double?
    let results: [Result]?
}
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments.last!))
let report = try JSONDecoder().decode(Report.self, from: data)
print("score=" + (report.score.map { String(format: "%.4f", $0) } ?? ""))
print("undetected=" + String((report.results ?? []).filter { ["Survived", "NotReached"].contains($0.status) }.count))
SWIFT
    else
      /usr/bin/python3 - "$REPORTS/mutation.json" <<'PY' || true
import json, sys
report = json.load(open(sys.argv[1]))
score = report.get("score")
print("score=" + ("" if score is None else f"{score:.4f}"))
print("undetected=" + str(sum(1 for result in report.get("results", []) if result["status"] in ("Survived", "NotReached"))))
PY
    fi
  fi
  # Why the run ended with its exit code, as the tool wrote it at the end of the progress file (earlier releases
  # write it only for wrong options): for result.sh
  progress="${XCMUTATE_COMPARISON_PROGRESS:-$REPORTS/progress.jsonl}"
  reason_file="${RUNNER_TEMP:-$REPORTS}/xcmutate-exit-reason.txt"
  rm -f "$reason_file"
  if [[ "$status" != 0 && -f "$progress" ]]; then
    if [[ ! -x /usr/bin/python3 && "$(uname -s)" == Linux ]]; then
      swift - "$progress" "$reason_file" <<'SWIFT' >/dev/null 2>&1 || true
import Foundation
let arguments = CommandLine.arguments.suffix(2)
let text = try String(contentsOfFile: arguments.first!, encoding: .utf8)
var message = ""
for line in text.split(separator: "\n") {
    guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], event["event"] as? String == "runEnd" else { continue }
    message = event["message"] as? String ?? ""
}
try message.write(toFile: arguments.last!, atomically: true, encoding: .utf8)
SWIFT
    else
      /usr/bin/python3 - "$progress" "$reason_file" <<'PY' >/dev/null 2>&1 || true
import json, sys
message = ""
for line in open(sys.argv[1], encoding="utf-8"):
    try:
        event = json.loads(line)
    except ValueError:
        continue
    if event.get("event") == "runEnd":
        message = event.get("message", "")
open(sys.argv[2], "w", encoding="utf-8").write(message)
PY
    fi
    if [[ -s "$reason_file" ]]; then echo "exit-reason-file=$reason_file"; fi
  fi
} >>"$GITHUB_OUTPUT"
exit 0
