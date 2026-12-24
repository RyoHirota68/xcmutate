#!/bin/bash
# Last step of the GitHub Action (action.yml): turns the tool's exit code into the result of the job, with a
# line that says what the code means, and the tool's own reason when run.sh found one. With the input fail-on-lost,
# a run that the tool passed fails when the comparison of test-only-pull-requests lost detections or is incomplete
# (comparison-gate.sh decides; the line goes to the job summary too). A tool's failure keeps its own code and reason.
# Environment: EXIT_CODE, EXIT_REASON_FILE (optional), and those of comparison-gate.sh.
set -uo pipefail
source "$(dirname "$0")/comparison-gate.sh"
comparison_gate
# (not after a run step that failed before it recorded a state, such as wrong inputs: its own error says what)
if [[ "$gate" != off && -n "${GITHUB_STEP_SUMMARY:-}" && ( -n "${COMPARISON_STATUS:-}" || "${EXIT_CODE:-2}" == 0 ) ]]; then
  printf '\n%s\n' "$([[ "$gate" == failed ]] && echo "**Gate failed**: ")$gate_text" >>"$GITHUB_STEP_SUMMARY"
fi
code="${EXIT_CODE:-2}"
reason=""
if [[ -n "${EXIT_REASON_FILE:-}" && -s "$EXIT_REASON_FILE" ]]; then reason="$(cat "$EXIT_REASON_FILE")"; fi
case "$code" in
  0) if [[ "$gate" == failed ]]; then echo "::error::xcmutate: $gate_text"; exit 1; fi
     if [[ "$gate" != off ]]; then echo "xcmutate: $gate_text"; fi
     echo "xcmutate: finished; every requested gate passed."; exit 0 ;;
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
# Lost detections are a failure of their own, next to a failed gate of a profile; an incomplete comparison follows
# from the failure above and adds nothing
if [[ "${COMPARISON_STATUS:-}" == lost && "$gate" == failed ]]; then echo "::error::xcmutate: $gate_text"; fi
# The tool's reason, one annotation per line (a line break would end a workflow command)
if [[ -n "$reason" && "$code" != 64 ]]; then
  while IFS= read -r line; do
    line="${line//'%'/%25}"
    line="${line//$'\r'/}"
    [[ -n "$line" ]] && echo "::error::xcmutate: $line"
  done <<<"$reason"
fi
exit "$code"
