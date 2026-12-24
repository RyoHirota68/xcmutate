#!/bin/bash
# Step of the GitHub Action (action.yml), with the input pull-request-comment: posts the comment report of the run on the
# pull request, or edits the comment that an earlier run of the action posted there (found by the marker in its first
# line), so that a pull request has one comment that follows its pushes. Adds the result of the gates and a link to
# the run. A token that may not write (a pull request from a fork) gives a warning, not a failed job.
#
# Environment: COMMENT_FILE (the comment report), EXIT_CODE (of the tool), those of comparison-gate.sh, GATES_REQUESTED (not empty when the run had a
# gate: an input fail-under, fail-on-survived or baseline-report, or a profile, whose gates the action does not see), GH_TOKEN, and GitHub's GITHUB_EVENT_NAME,
# GITHUB_REF, GITHUB_EVENT_PATH, GITHUB_REPOSITORY, GITHUB_SERVER_URL, GITHUB_RUN_ID.
set -uo pipefail
MARKER='<!-- xcmutate: pull request comment -->'

if [[ "${GITHUB_EVENT_NAME:-}" != pull_request* ]]; then
  echo "xcmutate: pull-request-comment: the event is ${GITHUB_EVENT_NAME:-unknown}, not a pull request; no comment."
  exit 0
fi
if ! command -v gh >/dev/null; then
  echo "::warning::xcmutate: pull-request-comment: the GitHub CLI (gh) is not installed on this runner; no comment."
  exit 0
fi
# The ref of a pull_request event is refs/pull/<number>/merge; the event file says it too
number=""
if [[ "${GITHUB_REF:-}" =~ ^refs/pull/([0-9]+)/ ]]; then number="${BASH_REMATCH[1]}"; fi
if [[ -z "$number" && -x /usr/bin/python3 ]]; then
  number=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pull_request"]["number"])' "${GITHUB_EVENT_PATH:-}" 2>/dev/null)
fi
if [[ -z "$number" ]]; then
  echo "::warning::xcmutate: pull-request-comment: the number of the pull request is not in the event; no comment."
  exit 0
fi
if [[ ! -s "${COMMENT_FILE:-}" ]]; then
  echo "::warning::xcmutate: pull-request-comment: the run wrote no report (exit code ${EXIT_CODE:-unknown}); no comment."
  exit 0
fi

# The decision of fail-on-lost (comparison-gate.sh): the same as in the job summary and the result of the job
source "$(dirname "$0")/comparison-gate.sh"
comparison_gate
lost_gate="$gate"
lost_text="$gate_text"
case "${EXIT_CODE:-2}" in
  0) if [[ "$lost_gate" == failed ]]; then gate="**Gate failed**: $lost_text"
     elif [[ -n "${GATES_REQUESTED:-}" || "$lost_gate" == passed ]]; then gate="Every requested gate passed."
     else gate="No gate was requested."; fi ;;
  3) gate="**Gate failed**: mutants were not detected (fail-on-survived)." ;;
  4) gate="**Gate failed**: the score is below the threshold (fail-under)." ;;
  5) gate="**Gate failed**: there are undetected mutants that the baseline report does not have (baseline-report)." ;;
  7) gate="**Not confirmed**: not everything could be examined (see the job summary)." ;;
  *) gate="The run ended with exit code ${EXIT_CODE:-unknown}; see the log." ;;
esac
# A loss next to a failed gate of a profile, and what fail-on-lost found when it did not decide alone
if [[ "${EXIT_CODE:-2}" != 0 && "${COMPARISON_STATUS:-}" == lost && "$lost_gate" == failed ]]; then gate="$gate **Gate failed**: $lost_text"
elif [[ "$lost_gate" == passed || "$lost_gate" == not-applicable ]]; then gate="$gate $lost_text"; fi
body="$(cat "$COMMENT_FILE")"$'\n\n'"$gate [Run](${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID:-})"

existing=$(gh api --paginate "repos/$GITHUB_REPOSITORY/issues/$number/comments" \
  --jq ".[] | select(.body | startswith(\"$MARKER\")) | .id" 2>/dev/null | head -1)
if [[ -n "$existing" ]]; then
  if gh api -X PATCH "repos/$GITHUB_REPOSITORY/issues/comments/$existing" -f body="$body" >/dev/null; then
    echo "xcmutate: updated the comment on pull request #$number."
    exit 0
  fi
else
  if gh api -X POST "repos/$GITHUB_REPOSITORY/issues/$number/comments" -f body="$body" >/dev/null; then
    echo "xcmutate: commented on pull request #$number."
    exit 0
  fi
fi
echo "::warning::xcmutate: pull-request-comment: the comment could not be written. The workflow needs \"permissions: pull-requests: write\", and a pull request from a fork gets a token that cannot write."
exit 0
