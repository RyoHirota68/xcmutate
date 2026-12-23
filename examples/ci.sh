#!/bin/bash
# Mutation testing of the lines a change request touches, for a CI system other than GitHub Actions (or a
# self-hosted Mac): the same steps as the GitHub Action, as plain shell (docs/ci.md). The examples for Xcode Cloud,
# Bitrise and GitLab CI in examples/ci-services/ call it.
#
#   BASE_BRANCH=main SCHEME=App WORKSPACE=App.xcworkspace DEVICE="iPhone 17" examples/ci.sh
#
# Environment:
#   SCHEME, and WORKSPACE or PROJECT   what to build and test
#   DEVICE or UDID                     the simulator: a name (the last available one of that name) or an id
#   BASE_BRANCH                        the target branch of the change request: fetched from origin first
#   BASE                               the ref to compare with (default: origin/$BASE_BRANCH, else origin/main)
#   REPORTS                            the directory of the reports (default: mutation-report)
#   GATE                               the gate options (default: --fail-on-survived; set it empty for none)
#   TIME_LIMIT, WORK_DIR               --time-limit (default: 45m) and --work-dir
#   XCMUTATE_VERSION                   when xcmutate is not on the PATH: the release to install (for example 0.22.0)
#
# Needs: Xcode, git, and the tool on the PATH or curl to install it. Exit code: that of `xcmutate run`
# (docs/ci.md#exit-codes), or 2 when the setup fails.
set -uo pipefail

REPORTS="${REPORTS:-mutation-report}"
mkdir -p "$REPORTS"

# 1. The tool: the one on the PATH, or a release archive checked against its SHA-256
if ! command -v xcmutate >/dev/null 2>&1; then
  [ -n "${XCMUTATE_VERSION:-}" ] || { echo "xcmutate is not on the PATH; set XCMUTATE_VERSION to install a release"; exit 2; }
  name="xcmutate-$XCMUTATE_VERSION-macos-universal"
  dir="${TMPDIR:-/tmp}/xcmutate-install-$XCMUTATE_VERSION"
  url="https://github.com/RyoHirota68/xcmutate/releases/download/v$XCMUTATE_VERSION/$name.tar.gz"
  mkdir -p "$dir"
  (cd "$dir" && curl -fsSLO "$url" && curl -fsSLO "$url.sha256" && shasum -a 256 -c "$name.tar.gz.sha256" >/dev/null \
     && tar -xzf "$name.tar.gz") || { echo "could not install xcmutate $XCMUTATE_VERSION from $url"; exit 2; }
  PATH="$dir/$name:$PATH"
fi
xcmutate --version

# 2. The base. --since takes the lines changed since `git merge-base $BASE HEAD`, so the target branch has to be
#    there, and a shallow clone has to reach the merge base
if [ -n "${BASE_BRANCH:-}" ]; then
  git fetch --no-tags --quiet origin "+refs/heads/$BASE_BRANCH:refs/remotes/origin/$BASE_BRANCH" \
    || { echo "could not fetch $BASE_BRANCH from origin"; exit 2; }
fi
BASE="${BASE:-origin/${BASE_BRANCH:-main}}"
if ! git merge-base "$BASE" HEAD >/dev/null 2>&1 && [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  echo "the clone is shallow and does not reach the merge base with $BASE; fetching the whole history"
  refspec=()
  [ -n "${BASE_BRANCH:-}" ] && refspec=("+refs/heads/$BASE_BRANCH:refs/remotes/origin/$BASE_BRANCH")
  git fetch --no-tags --quiet --unshallow origin ${refspec[@]+"${refspec[@]}"} || { echo "could not fetch the history"; exit 2; }
fi
git merge-base "$BASE" HEAD >/dev/null 2>&1 || { echo "$BASE and HEAD have no merge base; nothing to compare with"; exit 2; }

# 3. A booted simulator, named by id (one that xcodebuild has to boot is shut down after every invocation)
UDID="${UDID:-}"
if [ -z "$UDID" ]; then
  UDID="$(xcrun simctl list devices available | sed -n "s/^ *${DEVICE:?set DEVICE or UDID} (\([0-9A-F-]*\)).*/\1/p" | tail -1)"
  [ -n "$UDID" ] || { echo "no simulator named $DEVICE"; exit 2; }
fi
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b >/dev/null || { echo "the simulator $UDID did not boot"; exit 2; }

if [ -n "${WORKSPACE:-}" ]; then container=(--workspace "$WORKSPACE"); else container=(--project "${PROJECT:?set WORKSPACE or PROJECT}"); fi
read -r -a gate <<< "${GATE---fail-on-survived}"
# The report for GitLab's merge request widget, from the release that has it on (a release before it does not know
# the format, and would stop)
codequality=()
if xcmutate run --help 2>/dev/null | grep -w codequality >/dev/null; then codequality=(--report "codequality:$REPORTS/mutation-codequality.json"); fi

# 4. The run. --time-limit keeps it inside the job's limit; the reports are written in any case. The comment report is
#    what examples/ci-services/post-comment.py posts on the change request
xcmutate run --since "$BASE" \
  "${container[@]}" --scheme "${SCHEME:?}" --destination "id=$UDID" \
  --select-tests reach --shared-process \
  --time-limit "${TIME_LIMIT:-45m}" \
  --work-dir "${WORK_DIR:-$PWD/.build/xcmutate-work}" \
  --no-caffeinate \
  --reporter text \
  --report "json:$REPORTS/mutation.json" --report "markdown:$REPORTS/mutation.md" --report "html:$REPORTS/mutation.html" \
  --report "comment:$REPORTS/mutation-comment.md" \
  ${codequality[@]+"${codequality[@]}"} ${gate[@]+"${gate[@]}"}
status=$?

# 5. What the exit code means for the job
case "$status" in
  0) echo "mutation testing: no gate failed" ;;
  3|4|5) echo "mutation testing: the tests have gaps (exit code $status); see $REPORTS/mutation.md" ;;
  6) echo "mutation testing: the tests fail without any mutant" ;;
  7) echo "mutation testing: not everything could be examined (mutants could not be run, or a gate could not be confirmed); this says nothing about the tests" ;;
  *) echo "mutation testing: the run did not work (exit code $status)" ;;
esac
exit "$status"
