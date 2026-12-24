#!/bin/bash
# Sourced by comment.sh and result.sh (steps of the GitHub Action, action.yml): the decision of the input fail-on-lost,
# from the state of the comparison that the run step recorded (action/compare-tests.py, action/run.sh), so that the
# comment, the job summary and the result of the job say the same.
#
# Environment: FAIL_ON_LOST, COMPARISON_STATUS (not-applicable, passed, lost, incomplete, or empty when the run step
# recorded none), COMPARISON_LOST (the number of lost detections, empty when unknown), COMPARISON_REASON.
#
# comparison_gate sets:
#   gate       off (fail-on-lost is not true), not-applicable (no comparison was due: the usual run and its gates),
#              passed, or failed (lost detections, or no complete comparison: never a pass without one)
#   gate_text  one sentence for the comment, the job summary and the log; empty when gate is off
comparison_gate() {
  local status="${COMPARISON_STATUS:-}" lost="${COMPARISON_LOST:-}" reason="${COMPARISON_REASON:-}"
  gate=off
  gate_text=""
  [[ "${FAIL_ON_LOST:-false}" == true ]] || return 0
  case "$status" in
    not-applicable)
      gate=not-applicable
      gate_text="fail-on-lost was not applied: ${reason:-the pull request is not one of tests only}; the usual run and its gates decide."
      ;;
    passed)
      gate=passed
      gate_text="fail-on-lost passed: the tests of this pull request detect every mutant that the tests before it detected."
      ;;
    lost)
      gate=failed
      if [[ "$lost" == 1 ]]; then
        gate_text="fail-on-lost: the tests of this pull request no longer detect 1 mutant that the tests before it detected (listed under \"Detected before, not now\"; comparison.json of the artifact has the details)."
      else
        gate_text="fail-on-lost: the tests of this pull request no longer detect ${lost:-some} mutants that the tests before it detected (listed under \"Detected before, not now\"; comparison.json of the artifact has them all)."
      fi
      ;;
    incomplete)
      gate=failed
      gate_text="fail-on-lost: the comparison is incomplete, so it does not show that the pull request keeps its detections: ${reason:-no reason was recorded}."
      ;;
    *)
      gate=failed
      gate_text="fail-on-lost: the run step recorded no state of the comparison${status:+ (\"$status\")}, so it does not show that the pull request keeps its detections."
      ;;
  esac
}
