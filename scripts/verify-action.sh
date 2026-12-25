#!/bin/bash
# Runs the steps of the GitHub Action (action.yml, action/*.sh) on this Mac, with the environment that a GitHub
# runner would give them, against a small package on macOS. It checks the shell of the steps; it cannot check
# what only GitHub does (expressions in action.yml, actions/cache, actions/upload-artifact, how annotations are shown).
#
#   scripts/verify-action.sh
#
# Everything goes to .build/action-check/. The tool is built from this checkout (the "source" path of install.sh).
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"
OUT="$REPO/.build/action-check"
mkdir -p "$OUT"
failures=0
check() { if "$@"; then echo "  ok: $CHECK"; else echo "  FAILED: $CHECK"; failures=$((failures + 1)); fi; }

# A repository of its own with a pull-request-like change: a base commit, then a changed line
PROJECT="$OUT/project"
if [[ -d "$PROJECT" ]]; then find "$PROJECT" -mindepth 1 -delete; fi
mkdir -p "$PROJECT/Sources/Sample" "$PROJECT/Tests/SampleTests"
cat >"$PROJECT/Package.swift" <<'SWIFT'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "Sample", products: [.library(name: "Sample", targets: ["Sample"])],
                      targets: [.target(name: "Sample"), .testTarget(name: "SampleTests", dependencies: ["Sample"])])
SWIFT
cat >"$PROJECT/Sources/Sample/Age.swift" <<'SWIFT'
public func isAdult(_ age: Int) -> Bool { age >= 18 }
public func isChild(_ age: Int) -> Bool { age < 13 }
SWIFT
cat >"$PROJECT/Sources/Sample/Old Age.swift" <<'SWIFT'
public func isSenior(_ age: Int) -> Bool { age > 64 }
SWIFT
cat >"$PROJECT/Tests/SampleTests/AgeTests.swift" <<'SWIFT'
import XCTest
@testable import Sample
final class AgeTests: XCTestCase {
    func testAdult() { XCTAssertTrue(isAdult(30)); XCTAssertFalse(isAdult(3)) }
    func testChild() { XCTAssertTrue(isChild(3)); XCTAssertFalse(isChild(13)); XCTAssertTrue(isChild(12)) }
}
SWIFT
git -C "$PROJECT" init -q -b main
git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid add -A
git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid commit -q -m base
git -C "$PROJECT" update-ref refs/remotes/origin/main HEAD
git -C "$PROJECT" checkout -q -b change
# The pull request changes isAdult (whose boundary no test tries) and leaves isChild alone
sed -i '' 's/age >= 18 }/age >= 20 }/' "$PROJECT/Sources/Sample/Age.swift"
sed -i '' 's/isAdult(3))/isAdult(3)); XCTAssertTrue(isAdult(40))/' "$PROJECT/Tests/SampleTests/AgeTests.swift"
git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid commit -q -am change

export GITHUB_OUTPUT="$OUT/github-output.txt" GITHUB_PATH="$OUT/github-path.txt" GITHUB_STEP_SUMMARY="$OUT/step-summary.md"
: >"$GITHUB_OUTPUT"; : >"$GITHUB_PATH"; : >"$GITHUB_STEP_SUMMARY"
output() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | tail -1; }

# An executable left by an earlier run of this script is of other sources: on GitHub the cache key holds a hash of
# the sources, here nothing does
if [[ -d "$OUT/tool/bin" ]]; then find "$OUT/tool/bin" -type f -name 'xcmutate*' -delete; fi

echo "== install.sh (the sources of this checkout)"
export INPUT_VERSION="" ACTION_REF="main" ACTION_PATH="$REPO" ACTION_REPOSITORY="owner/xcmutate" TOOL_DIR="$OUT/tool"
"$REPO/action/install.sh" key
CHECK="a branch ref means: build from the sources"
check bash -c "[[ '$(output key)' == source-* ]]"
CHECK="a release tag means: that release"
check bash -c "ACTION_REF=v1.2.3 GITHUB_OUTPUT=/dev/stdout '$REPO/action/install.sh' key | grep -q '^key=release-1.2.3\$'"
CHECK="the input version wins over the ref, with or without a leading v"
check bash -c "INPUT_VERSION=0.9.9 ACTION_REF=main GITHUB_OUTPUT=/dev/stdout '$REPO/action/install.sh' key | grep -q '^key=release-0.9.9\$' && INPUT_VERSION=v0.9.9 ACTION_REF=main GITHUB_OUTPUT=/dev/stdout '$REPO/action/install.sh' key | grep -q '^key=release-0.9.9\$'"
"$REPO/action/install.sh" install >"$OUT/install.log" 2>&1
CHECK="install.sh builds the tool and adds its directory to the PATH file"
check bash -c "[ -x '$OUT/tool/bin/xcmutate' ] && grep -qx '$OUT/tool/bin' '$GITHUB_PATH'"
"$REPO/action/install.sh" install >"$OUT/install-again.log" 2>&1
CHECK="a second install uses the executable that is there (what a cache hit gives)"
check grep -q "using the cached executable" "$OUT/install-again.log"
THIS="$("$OUT/tool/bin/xcmutate" --version)"
CHECK="a version that the workflow names and that cannot be downloaded is an error, and nothing else is installed in its place"
mv "$OUT/tool/bin/xcmutate" "$OUT/tool/bin/xcmutate.first"
INPUT_VERSION=v0.0.1 ACTION_REPOSITORY=owner/does-not-exist-xcmutate "$REPO/action/install.sh" install >"$OUT/install-named.log" 2>&1
named=$?
check bash -c "[ $named -ne 0 ] && grep -q '::error::xcmutate 0.0.1 could not be downloaded' '$OUT/install-named.log' && [ ! -e '$OUT/tool/bin/xcmutate' ]"
CHECK="called by a tag without a version: when the release cannot be downloaded, the sources of that tag are built, with a notice"
INPUT_VERSION="" ACTION_REF="v$THIS" ACTION_REPOSITORY=owner/does-not-exist-xcmutate "$REPO/action/install.sh" install >"$OUT/install-fallback.log" 2>&1
check bash -c "grep -q '::notice::xcmutate $THIS could not be downloaded' '$OUT/install-fallback.log' && [ -x '$OUT/tool/bin/xcmutate' ]"
CHECK="a cached executable of another version than the one asked for is not used"
INPUT_VERSION=0.0.1 ACTION_REPOSITORY=owner/does-not-exist-xcmutate "$REPO/action/install.sh" install >"$OUT/install-cached-other.log" 2>&1
check bash -c "grep -q 'the cached executable is version $THIS, not 0.0.1' '$OUT/install-cached-other.log' && grep -q '::error::' '$OUT/install-cached-other.log'"
mv "$OUT/tool/bin/xcmutate.first" "$OUT/tool/bin/xcmutate"
export PATH="$OUT/tool/bin:$PATH"

echo "== check-inputs.sh"
inputs() {   # inputs <VAR=value...>: one run of check-inputs.sh; its output in $OUT/inputs.log, the mode in $OUT/inputs-output.txt
  : >"$OUT/inputs-output.txt"
  env INPUT_PROFILE= INPUT_ARGS= INPUT_DESTINATION= INPUT_SIMULATOR_PERMISSIONS= GITHUB_OUTPUT="$OUT/inputs-output.txt" "$@" "$REPO/action/check-inputs.sh" >"$OUT/inputs.log" 2>&1
}
mode() { sed -n 's/^destination-mode=//p' "$OUT/inputs-output.txt"; }
inputs INPUT_PROFILE=pr
CHECK="a profile without a destination: mode profile, a warning that says what is used (the file's destination, else platform=macOS), what to write for a simulator and how to list the runner's simulators"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = profile ] && grep -q '::warning::the input destination is empty, so the run uses the destination of the config file (in the profile pr, else in run)' '$OUT/inputs.log' && grep -q 'or platform=macOS when the file has none' '$OUT/inputs.log' && grep -q 'name=iPhone 16' '$OUT/inputs.log' && grep -q 'destination: platform=macOS' '$OUT/inputs.log' && grep -q 'xcrun simctl list devices available' '$OUT/inputs.log' && ! grep -q 'simulator-permissions' '$OUT/inputs.log'"
inputs INPUT_ARGS=$'--max-mutants\n3\n--profile\n\nnightly'
CHECK="--profile among the further arguments counts as a profile, also with an empty line before its value"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = profile ] && grep -q 'in the profile nightly' '$OUT/inputs.log'"
inputs INPUT_PROFILE=pr INPUT_SIMULATOR_PERMISSIONS='photos dev.example.App'
CHECK="simulator-permissions with the destination of the file: a warning that they are not granted"
check grep -q "::warning::simulator-permissions are not granted" "$OUT/inputs.log"
inputs INPUT_ARGS=$'--destination\nplatform=iOS Simulator,name=iPhone 16' INPUT_SIMULATOR_PERMISSIONS='photos dev.example.App'
CHECK="--destination in args with simulator-permissions: a warning that they are not granted, naming args"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = args ] && grep -q '::warning::simulator-permissions are not granted.*--destination in args' '$OUT/inputs.log'"
inputs INPUT_PROFILE=pr INPUT_ARGS=$'--destination=platform=macOS'
CHECK="--destination among the further arguments: mode args, no warning"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = args ] && ! grep -q '::warning::' '$OUT/inputs.log'"
inputs INPUT_PROFILE=pr INPUT_DESTINATION=platform=macOS
CHECK="a profile with the input destination: mode input, no warning"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = input ] && ! grep -q '::warning::' '$OUT/inputs.log'"
inputs
CHECK="no profile and no destination: mode default, no warning"
check bash -c "[ \"\$(sed -n 's/^destination-mode=//p' '$OUT/inputs-output.txt')\" = default ] && ! grep -q '::warning::' '$OUT/inputs.log'"

echo "== destination.sh"
INPUT_DESTINATION="platform=macOS" "$REPO/action/destination.sh" >/dev/null
CHECK="a macOS destination is handed on as it is"
check bash -c "[ '$(output destination)' = 'platform=macOS' ]"
CHECK="with the destination of the config file or of args: nothing is booted, and the destination handed on is empty"
check bash -c ": >'$GITHUB_OUTPUT'; INPUT_DESTINATION= DESTINATION_MODE=profile '$REPO/action/destination.sh' >/dev/null && grep -qx 'destination=' '$GITHUB_OUTPUT' && : >'$GITHUB_OUTPUT' && INPUT_DESTINATION= DESTINATION_MODE=args '$REPO/action/destination.sh' >/dev/null && grep -qx 'destination=' '$GITHUB_OUTPUT'"
CHECK="without a profile, an empty destination is platform=macOS"
check bash -c ": >'$GITHUB_OUTPUT'; INPUT_DESTINATION= DESTINATION_MODE=default '$REPO/action/destination.sh' >/dev/null && grep -qx 'destination=platform=macOS' '$GITHUB_OUTPUT'"
CHECK="macOS without = is handed on as platform=macOS"
check bash -c ": >'$GITHUB_OUTPUT'; INPUT_DESTINATION=macOS '$REPO/action/destination.sh' >/dev/null && grep -qx 'destination=platform=macOS' '$GITHUB_OUTPUT'"
CHECK="a UDID alone is handed on as id=<UDID> (here one that no simulator has, so nothing is booted)"
check bash -c ": >'$GITHUB_OUTPUT'; INPUT_DESTINATION=AAAAAAAA-0000-0000-0000-0000000000AB '$REPO/action/destination.sh' >/dev/null && grep -qx 'destination=id=AAAAAAAA-0000-0000-0000-0000000000AB' '$GITHUB_OUTPUT'"
CHECK="a simulator platform without a name or an id is an error"
check bash -c "INPUT_DESTINATION='platform=iOS Simulator' '$REPO/action/destination.sh' 2>&1 | grep -q '::error::'"
CHECK="a simulator name that no device has is an error"
check bash -c "! INPUT_DESTINATION='platform=iOS Simulator,name=No Such Device 0000' '$REPO/action/destination.sh' >'$OUT/destination.log' 2>&1 && grep -q '::error::no available simulator' '$OUT/destination.log'"

run_action() {   # run_action <label> [VAR=value...]: one run of run.sh in the project, as a pull_request event
  local label="$1"
  shift
  : >"$GITHUB_OUTPUT"; : >"$GITHUB_STEP_SUMMARY"
  (cd "$PROJECT" && env INPUT_PACKAGE=. INPUT_SCHEME=Sample INPUT_DESTINATION="platform=macOS" INPUT_WORK_DIR="$OUT/work" \
      INPUT_REPORT_DIRECTORY="$OUT/reports-$label" GITHUB_EVENT_NAME=pull_request GITHUB_BASE_REF=main GITHUB_WORKSPACE="$PROJECT" "$@" \
      "$REPO/action/run.sh") >"$OUT/run-$label.out" 2>"$OUT/run-$label.err"
}

echo "== run.sh: reports of an earlier run in the report directory"
mkdir -p "$OUT/reports-stale"
for old in mutation.json agent.json mutation.sarif; do echo '{"stale": true}' >"$OUT/reports-stale/$old"; done
run_action stale INPUT_WORKSPACE=Other.xcworkspace
CHECK="a run that stops before it writes reports (two containers given, exit code 64) leaves no report of the earlier run, agent.json and mutation.sarif included"
check bash -c "[ '$(output exit-code)' = 64 ] && [ ! -e '$OUT/reports-stale/mutation.json' ] && [ ! -e '$OUT/reports-stale/agent.json' ] && [ ! -e '$OUT/reports-stale/mutation.sarif' ]"

echo "== run.sh: a pull request, gate on undetected mutants"
run_action gate INPUT_FAIL_ON_SURVIVED=true
CHECK="run.sh itself succeeds (the reports are uploaded before the job fails)"
check test $? -eq 0
CHECK="the exit code of the tool is recorded: 3, an undetected mutant on the changed line"
check bash -c "[ '$(output exit-code)' = 3 ]"
CHECK="only the changed lines were mutated (--since origin/<base branch>): isChild is not in the report"
check bash -c "grep -q 'isAdult' '$OUT/reports-gate/mutation.json' && ! grep -q 'isChild' '$OUT/reports-gate/mutation.json'"
CHECK="the Markdown report is in the job summary"
check grep -q "^## Mutation testing (xcmutate" "$GITHUB_STEP_SUMMARY"
CHECK="the undetected mutant is an annotation on its line, with a path relative to the workspace"
check grep -q "^::warning file=Sources/Sample/Age.swift,line=1,col=[0-9]*,title=.*::" "$OUT/run-gate.out"
CHECK="the outputs score, undetected and report are set"
check bash -c "[ -n '$(output score)' ] && [ '$(output undetected)' -ge 1 ] && [ -f '$(output report)' ]"
CHECK="the JSON, Markdown, HTML, agent and SARIF reports are in the report directory"
check test -s "$OUT/reports-gate/mutation.json" -a -s "$OUT/reports-gate/mutation.md" -a -s "$OUT/reports-gate/mutation.html" -a -s "$OUT/reports-gate/agent.json" -a -s "$OUT/reports-gate/mutation.sarif"
CHECK="agent.json (version 7) is complete and names the undetected mutant of the JSON report by its key"
check /usr/bin/python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); r=json.load(open(sys.argv[2])); gaps=[g["key"] for s in a["scopes"] for g in s["gaps"]]; survived=[x["mutant"]["key"] for x in r["results"] if x["status"] == "Survived"]; sys.exit(0 if a["version"] == 7 and a["complete"] is True and "incompleteReasons" not in a and survived and set(survived) <= set(gaps) else 1)' "$OUT/reports-gate/agent.json" "$OUT/reports-gate/mutation.json"
CHECK="the progress file is in the report directory and ends with the exit code of the run (3)"
check bash -c "tail -n 1 '$OUT/reports-gate/progress.jsonl' | /usr/bin/python3 -c 'import json,sys; e=json.loads(sys.stdin.read()); sys.exit(0 if e[\"event\"] == \"runEnd\" and e[\"exitCode\"] == 3 and e[\"version\"] == 1 else 1)' && grep -q '\"event\":\"mutant\"' '$OUT/reports-gate/progress.jsonl'"
EXIT_CODE="$(output exit-code)" "$REPO/action/result.sh" >"$OUT/result.out" 2>&1
result=$?
CHECK="result.sh fails the job with that code and says why"
check bash -c "[ $result -eq 3 ] && grep -q '::error::xcmutate: mutants were not detected' '$OUT/result.out'"

echo "== comment.sh: the pull-request comment"
run_action comment INPUT_FAIL_ON_SURVIVED=true INPUT_PULL_REQUEST_COMMENT=true
CHECK="with pull-request-comment the comment report is written, with its marker, the score and the undetected mutant"
check bash -c "head -1 '$OUT/reports-comment/comment.md' | grep -qx '<!-- xcmutate: pull request comment -->' && grep -q 'mutants detected' '$OUT/reports-comment/comment.md' && grep -q 'Sources/Sample/Age.swift:1' '$OUT/reports-comment/comment.md'"
CHECK="without it there is no comment report"
check test ! -e "$OUT/reports-gate/comment.md"
# A stand-in for gh: answers the list of comments from $FAKE_COMMENTS and records every call
mkdir -p "$OUT/fake-gh"
cat >"$OUT/fake-gh/gh" <<'GH'
#!/bin/bash
echo "$*" >>"$FAKE_GH_LOG"
if [[ "$*" == *"--paginate"* ]]; then cat "$FAKE_COMMENTS"; exit 0; fi
[[ -n "${FAKE_GH_FAIL:-}" ]] && exit 1
exit 0
GH
chmod +x "$OUT/fake-gh/gh"
echo '{"pull_request": {"number": 42}}' >"$OUT/event.json"
comment() {   # comment <label> [VAR=value...]
  local label="$1"
  shift
  : >"$OUT/gh-$label.log"
  env PATH="$OUT/fake-gh:$PATH" FAKE_GH_LOG="$OUT/gh-$label.log" COMMENT_FILE="$OUT/reports-comment/comment.md" EXIT_CODE=3 \
    GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$OUT/event.json" GITHUB_REPOSITORY=owner/repo GITHUB_RUN_ID=7 "$@" \
    "$REPO/action/comment.sh" >"$OUT/comment-$label.out" 2>&1
}
: >"$OUT/no-comments.txt"
comment new FAKE_COMMENTS="$OUT/no-comments.txt"
CHECK="no comment of the action yet: one is posted on the pull request, with the gate's result and a link to the run"
check bash -c "grep -q '^api -X POST repos/owner/repo/issues/42/comments -f body=<!-- xcmutate: pull request comment -->' '$OUT/gh-new.log' && grep -q 'Gate failed' '$OUT/gh-new.log' && grep -q 'actions/runs/7' '$OUT/gh-new.log' && grep -q 'commented on pull request #42' '$OUT/comment-new.out'"
echo 1234 >"$OUT/one-comment.txt"
comment again FAKE_COMMENTS="$OUT/one-comment.txt"
CHECK="a comment of an earlier run: it is edited, not posted again"
check bash -c "grep -q '^api -X PATCH repos/owner/repo/issues/comments/1234 ' '$OUT/gh-again.log' && ! grep -q 'POST' '$OUT/gh-again.log'"
comment fork FAKE_COMMENTS="$OUT/no-comments.txt" FAKE_GH_FAIL=1
CHECK="a token that cannot write (a fork): a warning, and the step succeeds"
check bash -c "[ $? -eq 0 ] && grep -q '::warning::xcmutate: pull-request-comment: the comment could not be written' '$OUT/comment-fork.out'"
comment nogate FAKE_COMMENTS="$OUT/no-comments.txt" EXIT_CODE=0
CHECK="exit code 0 without a gate: the comment says that no gate was requested"
check bash -c "grep -q 'No gate was requested.' '$OUT/gh-nogate.log' && ! grep -q 'Every requested gate passed' '$OUT/gh-nogate.log'"
comment gate FAKE_COMMENTS="$OUT/no-comments.txt" EXIT_CODE=0 GATES_REQUESTED=fail-on-survived
CHECK="exit code 0 with a gate: every requested gate passed"
check grep -q 'Every requested gate passed.' "$OUT/gh-gate.log"
comment push FAKE_COMMENTS="$OUT/no-comments.txt" GITHUB_EVENT_NAME=push
CHECK="not a pull request: no call to GitHub"
check bash -c "[ ! -s '$OUT/gh-push.log' ] && grep -q 'not a pull request' '$OUT/comment-push.out'"
comment noreport FAKE_COMMENTS="$OUT/no-comments.txt" COMMENT_FILE="$OUT/none.md" EXIT_CODE=2
CHECK="no report (the run failed early): a warning and no call to GitHub"
check bash -c "[ ! -s '$OUT/gh-noreport.log' ] && grep -q 'the run wrote no report' '$OUT/comment-noreport.out'"

echo "== run.sh: the same gate, stopped as soon as its result is decided"
# The gap that decides it must be known while mutants are still to run. A Survived of Age.swift is not: a mutant that
# survives its own tests is run again against every test once nothing else is left, so its verdict always comes last.
# The mutant of Old Age.swift, which no test reaches, is NotReached before anything runs, and the two of Age.swift
# are then not run, in any order
run_action decided INPUT_FAIL_ON_SURVIVED=true INPUT_STOP_WHEN_GATE_DECIDED=true INPUT_SINCE=none INPUT_FILES="Sources/Sample/Old Age.swift
Sources/Sample/Age.swift"
CHECK="the gate's exit code (3); the report says that the gate's result was decided and lists what was not run"
check bash -c "[ '$(output exit-code)' = 3 ] && /usr/bin/python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if r.get(\"gateDecidedEarly\") and r[\"gateDecision\"].startswith(\"fails: --fail-on-survived, Sources/Sample/Old Age.swift:1\") and any(w[\"kind\"] == \"gateDecided\" for w in r[\"warnings\"]) and len(r[\"pendingKeys\"]) == 2 and all(k.startswith(\"Sources/Sample/Age.swift::\") for k in r[\"pendingKeys\"]) else 1)' '$OUT/reports-decided/mutation.json'"

echo "== run.sh: a profile without the input destination (the profile's destination is used, no --destination)"
printf 'profiles:\n  pr:\n    destination: platform=macOS\n    maxMutants: 1\n  bare:\n    maxMutants: 1\n' >"$PROJECT/xcmutate.yml"
run_action profile INPUT_DESTINATION= DESTINATION_MODE=profile INPUT_PROFILE=pr INPUT_SINCE=none INPUT_FILES="Sources/Sample/Age.swift"
CHECK="exit code 0; the report says that the destination came from the profile pr (the command line did not replace it)"
check bash -c "[ '$(output exit-code)' = 0 ] && /usr/bin/python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))[\"settings\"]; sys.exit(0 if s[\"fromFile\"][\"destination\"][\"source\"] == \"profile pr\" and \"destination\" not in s[\"overriddenByCommandLine\"] else 1)' '$OUT/reports-profile/mutation.json'"
run_action bareprofile INPUT_DESTINATION= DESTINATION_MODE=profile INPUT_PROFILE=bare INPUT_SINCE=none INPUT_FILES="Sources/Sample/Age.swift"
CHECK="a profile without a destination (and none in run): platform=macOS, the default of the action, recorded in defaults and not in fromFile (exit code 0)"
check bash -c "[ '$(output exit-code)' = 0 ] && /usr/bin/python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))[\"settings\"]; d=s[\"defaults\"][\"destination\"]; sys.exit(0 if d[\"source\"] == \"the default of the GitHub Action\" and d[\"value\"] == \"platform=macOS\" and \"destination\" not in s[\"fromFile\"] else 1)' '$OUT/reports-bareprofile/mutation.json'"
rm -f "$PROJECT/xcmutate.yml"
run_action nodestination INPUT_DESTINATION= INPUT_SINCE=none INPUT_FILES="Sources/Sample/Age.swift" INPUT_MAX_MUTANTS=1
CHECK="without a profile, an empty destination runs on platform=macOS (exit code 0)"
check bash -c "[ '$(output exit-code)' = 0 ] && /usr/bin/python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); sys.exit(0 if not r.get(\"settings\") and r[\"results\"] else 1)' '$OUT/reports-nodestination/mutation.json'"

echo "== run.sh: the whole file (since: none), no gate, further arguments, a limit on the number of mutants"
run_action full INPUT_SINCE=none INPUT_FILES="Sources/Sample/Old Age.swift
Sources/Sample/A*.swift" INPUT_MAX_MUTANTS=1 INPUT_ANNOTATIONS=false INPUT_ARGS="--disable-operator
return-value"
CHECK="exit code 0 without a gate"
check bash -c "[ '$(output exit-code)' = 0 ]"
CHECK="files given one per line: a path with a space and a pattern; one mutant of the three was examined (the report names the sample)"
check bash -c "[ \"\$(/usr/bin/python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(len(r[\"results\"]), r[\"sampling\"][\"candidates\"])' '$OUT/reports-full/mutation.json')\" = '1 3' ]"
CHECK="agent.json of the sample says that it is incomplete: sampled, 2 of the 3 mutants left out"
check /usr/bin/python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); sys.exit(0 if a["complete"] is False and a["incompleteReasons"] == ["sampled"] and a["sampling"]["omittedCount"] == 2 else 1)' "$OUT/reports-full/agent.json"
CHECK="no annotations when they are turned off"
check bash -c "! grep -q '^::warning' '$OUT/run-full.out'"
EXIT_CODE=0 "$REPO/action/result.sh" >/dev/null
CHECK="result.sh succeeds for exit code 0"
check test $? -eq 0

echo "== run.sh: wrong inputs"
: >"$GITHUB_OUTPUT"; : >"$GITHUB_STEP_SUMMARY"
# The reports of the run before are still in the directory, as on a runner that keeps its work space
(cd "$PROJECT" && INPUT_SCHEME=Sample INPUT_REPORT_DIRECTORY="$OUT/reports-full" "$REPO/action/run.sh") >"$OUT/run-bad.out" 2>&1
CHECK="no project, workspace or package: an error annotation and exit code 64"
check bash -c "grep -q '::error::give exactly one' '$OUT/run-bad.out' && [ '$(output exit-code)' = 64 ]"
CHECK="a run that fails does not report the numbers of the run before: no score, no report, nothing in the summary"
check bash -c "[ -z '$(output score)' ] && [ -z '$(output report)' ] && [ ! -e '$OUT/reports-full/mutation.json' ] && [ ! -s '$GITHUB_STEP_SUMMARY' ]"
: >"$GITHUB_OUTPUT"
run_action bad-args INPUT_ARGS="--only-testing SampleTests"
CHECK="an option and its value on one line of args is refused by the tool (exit code 64), as the input's description says"
check bash -c "[ '$(output exit-code)' = 64 ]"
: >"$GITHUB_OUTPUT"
run_action good-args INPUT_SINCE=none INPUT_FILES="Sources/Sample/Age.swift" INPUT_ANNOTATIONS=false INPUT_ARGS="--only-testing
SampleTests"
CHECK="on two lines they are two arguments"
check bash -c "[ '$(output exit-code)' = 0 ]"

echo "== run.sh: a baseline report, files that it did not examine, and a file that is new"
run_action base-part INPUT_SINCE=none INPUT_FILES="Sources/Sample/Age.swift" INPUT_ANNOTATIONS=false
cp "$OUT/reports-base-part/mutation.json" "$OUT/baseline-part.json"
run_action base-all INPUT_SINCE=none INPUT_ANNOTATIONS=false
cp "$OUT/reports-base-all/mutation.json" "$OUT/baseline-all.json"
run_action vs-part INPUT_SINCE=none INPUT_ANNOTATIONS=false INPUT_BASELINE_REPORT="$OUT/baseline-part.json"
CHECK="a file that existed when the baseline was made and that the baseline left out: its gaps are not new (exit code 0, with a warning)"
check bash -c "[ '$(output exit-code)' = 0 ] && grep -q 'existed when the earlier report was made' '$OUT/run-vs-part.err'"
cat >"$PROJECT/Sources/Sample/New.swift" <<'SWIFT'
public func isTeen(_ age: Int) -> Bool { age > 12 && age < 20 }
SWIFT
git -C "$PROJECT" add -A
git -C "$PROJECT" -c user.name=check -c user.email=check@example.invalid commit -q -m "a new file without tests"
run_action vs-all INPUT_SINCE=none INPUT_ANNOTATIONS=false INPUT_BASELINE_REPORT="$OUT/baseline-all.json"
CHECK="a file that did not exist when the baseline was made: its gaps are new (exit code 5)"
check bash -c "[ '$(output exit-code)' = 5 ] && grep -q 'did not exist at its commit' '$OUT/run-vs-all.err'"
run_action vs-all-diff INPUT_ANNOTATIONS=false INPUT_BASELINE_REPORT="$OUT/baseline-all.json"
CHECK="the same as a pull request (only the changed lines): exit code 5"
check bash -c "[ '$(output exit-code)' = 5 ]"

"$OUT/tool/bin/xcmutate" clean --work-dir "$OUT/work" >/dev/null 2>&1 || true
if [[ "$failures" -gt 0 ]]; then
  echo "$failures check(s) failed (logs: $OUT)"
  exit 1
fi
echo "all checks of the action's steps passed"
