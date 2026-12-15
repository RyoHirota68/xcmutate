#!/bin/bash
# First step of the GitHub Action (action.yml): decides where the destination of the run comes from.
#
#   input    the input destination (destination.sh looks a simulator up and boots it)
#   args     --destination among the further arguments (nothing is booted; run.sh adds no destination)
#   profile  a profile (the input profile, or --profile in args) and no destination: the destination of the config
#            file (the profile's, else the one of `run`), else platform=macOS. The action boots nothing and passes
#            platform=macOS to the tool as a default that only applies when the file has no destination. A warning
#            says so and what to write for a simulator, which the runner may not have.
#   default  none of these: platform=macOS
#
# Environment: INPUT_PROFILE, INPUT_ARGS, INPUT_DESTINATION, INPUT_SIMULATOR_PERMISSIONS. Output (to $GITHUB_OUTPUT):
# destination-mode.
set -euo pipefail

# On Linux the tool runs a Swift package with swift test: there is no destination and no simulator
if [[ "$(uname -s)" == Linux ]]; then
  if [[ -n "${INPUT_DESTINATION:-}${INPUT_SIMULATOR_PERMISSIONS:-}" ]]; then
    echo "::error::on Linux the action runs a Swift package with swift test: leave the inputs destination and simulator-permissions empty."
    exit 1
  fi
  echo "destination-mode=swiftpm" >>"$GITHUB_OUTPUT"
  exit 0
fi
profile="${INPUT_PROFILE:-}"
in_args=false
previous=""
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [[ -z "$line" ]] && continue
  if [[ "$previous" == "--profile" && -z "$profile" ]]; then profile="$line"; fi
  if [[ "$line" == --profile=* && -z "$profile" ]]; then profile="${line#--profile=}"; fi
  if [[ "$line" == "--destination" || "$line" == --destination=* ]]; then in_args=true; fi
  previous="$line"
done <<<"${INPUT_ARGS:-}"

if [[ -n "${INPUT_DESTINATION:-}" ]]; then
  mode=input
elif [[ "$in_args" == true ]]; then
  mode=args
elif [[ -n "$profile" ]]; then
  mode=profile
  echo "::warning::the input destination is empty, so the run uses the destination of the config file (in the profile $profile, else in run), as xcmutate init wrote it on a Mac, or platform=macOS when the file has none. For tests on macOS that is fine; write \"destination: platform=macOS\" to the action to drop this warning. For a simulator, the runner needs one of the same name and OS version, and the action does not boot it: write the simulator of the runner to the action instead, for example \"destination: platform=iOS Simulator,name=iPhone 16\". \"xcrun simctl list devices available\" in a step of the job lists the simulators of the runner."
else
  mode=default
fi
# The action grants permissions only on the simulator of the input destination, which it boots
if [[ "$mode" == profile || "$mode" == args ]] && [[ -n "$(echo "${INPUT_SIMULATOR_PERMISSIONS:-}" | tr -d '[:space:]')" ]]; then
  echo "::warning::simulator-permissions are not granted: the action grants them on the simulator that the input destination names, and that input is empty (the destination comes from $([[ "$mode" == args ]] && echo "--destination in args" || echo "the config file")). Write the simulator to the input destination."
fi
echo "destination-mode=$mode" >>"${GITHUB_OUTPUT:-/dev/null}"
