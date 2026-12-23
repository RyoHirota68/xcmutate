#!/bin/bash
# Xcode Cloud: mutation testing of the lines of a pull request (docs/ci.md#xcode-cloud).
#
# Copy this file to ci_scripts/ci_post_xcodebuild.sh (next to the project or workspace) and make it executable
# (chmod +x). Copy examples/ci.sh and examples/ci-services/post-comment.py into ci_scripts/ as well. The workflow
# needs a Pull Request Changes start condition and a Test action. In its Environment section, set XCMUTATE_VERSION
# (the release to install, for example 0.22.0), and COMMENT_TOKEN as a secret if a comment should be posted.
#
# It runs after the build of an iOS test action (CI_XCODEBUILD_ACTION is build-for-testing), when the source is there:
# once for each iOS test action of the workflow, so give it a workflow with one.
# Its exit code is that of the run: a gate that fails (3, 4, 5), or a run that does not work, fails the action.
set -uo pipefail

if [ -z "${CI_PULL_REQUEST_NUMBER:-}" ]; then echo "xcmutate: not a pull request build; skipped"; exit 0; fi
if [ "${CI_XCODEBUILD_ACTION:-}" != build-for-testing ]; then echo "xcmutate: runs after build-for-testing only; skipped"; exit 0; fi
if [ "${CI_PRODUCT_PLATFORM:-iOS}" != iOS ]; then echo "xcmutate: runs for an iOS test action only (this one is ${CI_PRODUCT_PLATFORM}); skipped"; exit 0; fi
if [ "${CI_XCODEBUILD_EXIT_CODE:-0}" != 0 ]; then echo "xcmutate: the build failed; skipped"; exit 0; fi

here="$(cd "$(dirname "$0")" && pwd)"
cd "${CI_PRIMARY_REPOSITORY_PATH:?}" || exit 2

# The base: the target commit of the pull request if the clone has it, else the target branch from origin
if git cat-file -e "${CI_PULL_REQUEST_TARGET_COMMIT:?}^{commit}" 2>/dev/null; then
  export BASE="$CI_PULL_REQUEST_TARGET_COMMIT"
else
  export BASE_BRANCH="${CI_PULL_REQUEST_TARGET_BRANCH:?}"
fi

# What the test action builds and where it tests
case "${CI_PROJECT_FILE_PATH:?}" in
  *.xcworkspace) export WORKSPACE="$CI_PROJECT_FILE_PATH" ;;
  *) export PROJECT="$CI_PROJECT_FILE_PATH" ;;
esac
export SCHEME="${CI_XCODE_SCHEME:?}"
if [ -n "${CI_TEST_DESTINATION_UDID:-}" ] && xcrun simctl list devices | grep -q "$CI_TEST_DESTINATION_UDID"; then
  export UDID="$CI_TEST_DESTINATION_UDID"
elif xcrun simctl list devices available | grep -q "^ *${CI_TEST_DESTINATION_DEVICE_TYPE:-iPhone 17} ("; then
  export DEVICE="${CI_TEST_DESTINATION_DEVICE_TYPE:-iPhone 17}"
else
  UDID="$(xcrun simctl create xcmutate "${CI_TEST_DESTINATION_DEVICE_TYPE:-iPhone 17}")" || { echo "xcmutate: no simulator"; exit 2; }
  export UDID
fi

# Files that a script writes are not kept as artifacts of the build: the reports go to the log, and to the comment
export REPORTS="${CI_WORKSPACE_PATH:-$PWD}/mutation-report"
export WORK_DIR="${CI_WORKSPACE_PATH:-$PWD}/xcmutate-work"
"$here/ci.sh"
status=$?

[ -f "$REPORTS/mutation.md" ] && cat "$REPORTS/mutation.md"
GITHUB_REPOSITORY="${CI_PULL_REQUEST_TARGET_REPO:-}" PULL_REQUEST="$CI_PULL_REQUEST_NUMBER" BUILD_URL="${CI_BUILD_URL:-}" \
  python3 "$here/post-comment.py" "$REPORTS/mutation-comment.md"
exit "$status"
