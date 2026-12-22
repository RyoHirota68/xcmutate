#!/bin/bash
# Last step of the GitHub Action (action.yml): turns the tool's exit code into the result of the job, with a
# line that says what the code means, and the tool's own reason when run.sh found one. Environment: EXIT_CODE,
# EXIT_REASON_FILE (optional).
set -uo pipefail
code="${EXIT_CODE:-2}"
reason=""
if [[ -n "${EXIT_REASON_FILE:-}" && -s "$EXIT_REASON_FILE" ]]; then reason="$(cat "$EXIT_REASON_FILE")"; fi
case "$code" in
  0) echo "xcmutate: finished; every requested gate passed."; exit 0 ;;
  3) echo "::error::xcmutate: mutants were not detected (--fail-on-survived). The job summary lists them." ;;
  4) echo "::error::xcmutate: the mutation score is below the threshold (--fail-under)." ;;
  5) echo "::error::xcmutate: there are undetected mutants that the baseline report does not have (--baseline-report)." ;;
  6) echo "::error::xcmutate: the tests fail without any mutant, or no test ran. Fix the tests or the selection first." ;;
  7) if [[ -n "$reason" ]]; then where="The tool's reason follows."; else where="The lines of the run step that start with \"xcmutate: the report is incomplete\" or \"xcmutate: gate failed\" say what."; fi
     echo "::error::xcmutate: not everything could be examined. This is not a statement about the tests. $where" ;;
  64) echo "::error::xcmutate: the options are wrong (see the log of the run step)." ;;
  130) echo "::error::xcmutate: the run was interrupted." ;;
  *) echo "::error::xcmutate: the run itself did not work (exit code $code): build, simulator or the tool. See the log of the run step." ;;
esac
# The tool's reason, one annotation per line (a line break would end a workflow command)
if [[ -n "$reason" && "$code" != 64 ]]; then
  while IFS= read -r line; do
    line="${line//'%'/%25}"
    line="${line//$'\r'/}"
    [[ -n "$line" ]] && echo "::error::xcmutate: $line"
  done <<<"$reason"
fi
exit "$code"
