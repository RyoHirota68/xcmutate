#!/bin/sh
# Passes only when every job it is given succeeded: the step of a job that stands for several others under one name,
# such as a required check made of two parallel jobs.
#
#   scripts/require-jobs.sh "<what passes>" <job>=<result> [<job>=<result> ...]
#
# <result> is `needs.<job>.result` of GitHub Actions: success, failure, cancelled or skipped. Anything but success
# fails, an empty result too (a `needs` entry that names no job gives one), and so does a call without any job. The
# job that runs this needs `if: always()`: with `!cancelled()` or no condition, a cancelled run or a failed job would
# skip it, and a skipped job passes a required check.
#
# Each job that did not succeed gets an error annotation with the link of the workflow run (and its attempt), where
# the job's log is; with GITHUB_STEP_SUMMARY set, a table of the results goes into the job summary.
#
# Exit status: 0 every job succeeded, 1 one did not, 2 usage.
set -u

if [ $# -lt 2 ]; then
  echo "usage: scripts/require-jobs.sh \"<what passes>\" <job>=<result> [<job>=<result> ...]" >&2
  exit 2
fi
label=$1
shift

for pair in "$@"; do
  case "$pair" in
    =*) echo "require-jobs: '$pair' names no job" >&2; exit 2 ;;
    *=*) ;;
    *) echo "require-jobs: '$pair' is not <job>=<result>" >&2; exit 2 ;;
  esac
done

run_url=""
if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
  run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  [ -n "${GITHUB_RUN_ATTEMPT:-}" ] && run_url="$run_url/attempts/$GITHUB_RUN_ATTEMPT"
fi

# A property of a workflow command (the annotation's title) cannot hold % , : or a line break as they are
title=$(printf '%s' "$label" | sed -e 's/%/%25/g' -e 's/,/%2C/g' -e 's/:/%3A/g' | tr -d '\r\n')

summary=${GITHUB_STEP_SUMMARY:-/dev/null}
{
  echo "### $label"
  echo
  echo "| Job | Result |"
  echo "|---|---|"
} >> "$summary"

status=0
for pair in "$@"; do
  job=${pair%%=*}
  result=${pair#*=}
  shown=${result:-no result}
  echo "| $job | $shown |" >> "$summary"
  if [ "$result" = "success" ]; then
    echo "require-jobs: $job: success"
  else
    echo "require-jobs: $job: $shown"
    echo "::error title=$title::$job ended with '$shown'${run_url:+; its log: $run_url}"
    status=1
  fi
done

if [ $status -eq 0 ]; then
  echo "require-jobs: $label: every job succeeded"
else
  echo "require-jobs: $label: not every job succeeded"
fi
exit $status
