# Sourced by scripts/verify-swiftpm-runner.sh and scripts/swiftpm-runner/self-test.sh.
#
# expect_exit <code> <text> <log> <command...>: runs the command in a subshell with its output in <log>, and succeeds
# only when the command exits with <code> and its output holds <text> (a fixed string). The exit status is taken from
# the command itself, before its output is read: neither a negation nor a pipeline stands between them.
expect_exit() {
  local code="$1" text="$2" log="$3" rc=0
  shift 3
  ("$@") >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne "$code" ]; then
    echo "    exit status $rc, not $code (log: $log)"
    return 1
  fi
  if ! grep -qF -- "$text" "$log"; then
    echo "    exit status $code, but the output does not say: $text (log: $log)"
    return 1
  fi
}
