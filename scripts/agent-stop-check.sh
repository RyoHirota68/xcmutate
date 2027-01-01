#!/bin/bash
# The quick checks of a branch, for a coding agent before it ends its turn: .claude/settings.json runs this as a Claude
# Code Stop hook. A long session forgets steps that AGENTS.md asks for; this repeats the cheap ones on what a
# worktree changed, committed or not, before anything is pushed:
#
#   - scripts/git-hooks/pre-push --worktree: private names, local paths and addresses, and secrets in what the commits
#     since origin/main and the working tree add, untracked files included (the pre-push hook runs only at a push, and
#     only where core.hooksPath is set);
#   - scripts/generate-agent-guide.py --check, when the branch changed a generated text or its original;
#   - scripts/checks-for-change.py --check-table, when it changed the script or CONTRIBUTING.md;
#   - scripts/collect-changelog.py --check, when it changed CHANGELOG.md or changelog.d/.
#
# The last three run only for what the branch changed, so that a problem already on origin/main does not stop every
# session. Each takes well under a second; swift test and the long checks are not run here.
#
# Which worktrees: those of this repository in which the session edited a file, with an Edit, Write or NotebookEdit of
# its transcript or of its subagents' transcripts (kept next to it, in <transcript>/subagents/). A session that only
# read, or that reads a worktree where another one works, is not stopped for the other one's changes; one that changes
# files only with shell commands is not checked here, and CI's job repository-checks runs the same checks on every
# pull request.
#
# Exit status 0 lets the agent stop; 2 (with the problems on standard error, at most 40 lines; the text of a match of
# the search for secrets is left out) makes Claude Code continue the turn, so that the agent fixes them. The same
# problems (the failing checks and the files they name) block a session at most twice. What was not checked (a script
# that the branch changed, problems that blocked twice) is said in a systemMessage on standard output.
#
# The hook in .claude/settings.json passes --hook: then standard input is read to its end, as the hook's JSON. Run by
# hand (without --hook), it checks the worktree of the current directory, every time. An agent's shell often gives it a
# standard input that never closes (#685): without --hook, standard input that is not a terminal is read for at most
# 5 seconds, and only what ended in that time counts as the hook's JSON (a session that started before the hook
# passed --hook keeps the command it started with). `scripts/agent-stop-check.sh < /dev/null` does not wait.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

input=""
if [[ "${1:-}" == --hook ]]; then
  input="$(cat 2>/dev/null || true)"   # the hook's JSON: session_id, transcript_path
elif [[ ! -t 0 ]]; then
  # Up to its end or a NUL; at the time limit (a status above 128) what was read is not the whole of anything
  IFS= read -r -d '' -t 5 input
  (( $? > 128 )) && input=""
  [[ -n "${input//[[:space:]]/}" ]] || input=""   # only blank lines (`echo |`): no input, as $(cat) gave
fi
exec </dev/null   # nothing below reads the caller's standard input
session="" tops=()
if [[ -n "$input" ]]; then
  # The session id, then the directories of the files that the session and its subagents edited
  listing="$(printf '%s' "$input" | /usr/bin/python3 -I -c '
import glob, json, os, re, sys
try: data = json.load(sys.stdin)
except Exception: data = {}
print(re.sub(r"[^A-Za-z0-9-]", "", str(data.get("session_id") or ""))[:64] or "unknown")
transcript = str(data.get("transcript_path") or "")
if not transcript: sys.exit(0)
files = [transcript] + sorted(glob.glob(os.path.join(transcript[:-len(".jsonl")] if transcript.endswith(".jsonl") else transcript, "subagents", "*.jsonl")))
directories = set()
for name in files:
    try: handle = open(name, encoding="utf-8", errors="replace")
    except OSError: continue
    with handle:
        for line in handle:
            if "tool_use" not in line: continue
            try: message = json.loads(line).get("message")
            except Exception: continue
            for item in (message.get("content") if isinstance(message, dict) else None) or []:
                if (isinstance(item, dict) and item.get("type") == "tool_use"
                        and item.get("name") in ("Edit", "Write", "MultiEdit", "NotebookEdit")):
                    arguments = item.get("input") or {}
                    path = str(arguments.get("file_path") or arguments.get("notebook_path") or "")
                    if os.path.isabs(path): directories.add(os.path.dirname(path))
for directory in sorted(directories):
    # A directory that no longer exists: its nearest parent that does, with the missing path, which is checked below
    missing = ""
    while directory and not os.path.isdir(directory) and directory != os.path.dirname(directory):
        missing = directory
        directory = os.path.dirname(directory)
    print(directory + "\t" + missing)
' 2>/dev/null)"
  session="$(head -n 1 <<<"$listing")"
  session="${session:-unknown}"
  while IFS=$'\t' read -r directory missing; do
    [[ -n "$directory" ]] || continue
    top="$(git -C "$directory" rev-parse --show-toplevel 2>/dev/null)" || continue
    # A deleted directory counts for the repository around it only when that branch has it in a commit or deleted it
    # from the index; a removed worktree inside a clone (.claude/worktrees/<name>) is in neither
    if [[ -n "${missing:-}" ]] &&
      [[ -z "$(git -C "$top" log -1 --format=%H origin/main..HEAD -- "$missing" 2>/dev/null)" &&
         -z "$(git -C "$top" diff --name-only HEAD -- "$missing" 2>/dev/null)" ]]; then
      continue
    fi
    [[ " ${tops[*]-} " == *" $top "* ]] || tops+=("$top")
  done < <(tail -n +2 <<<"$listing")
else
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
  tops=("$top")
fi

check() {   # check <worktree>: 0 to let the agent stop, 2 to block, with the report on standard error
  cd "$1" || return 0
  # Not this repository, or a branch whose pre-push hook does not know --worktree yet
  grep -q -e '--worktree)' scripts/git-hooks/pre-push 2>/dev/null || return 0
  local base changed report places failed="" problems states state last="" attempts=0
  base="$(git merge-base HEAD origin/main 2>/dev/null)" || return 0
  # The worktree's own scripts run only when the branch did not change them, or when they are as on origin/main or as
  # next to this hook: a branch that someone else wrote (a fork's pull request, say) does not run its code when a turn
  # ends. CI checks the others
  trusted() {
    local ref
    for ref in "$base" origin/main; do
      git diff --quiet "$ref" -- "$1" 2>/dev/null && [[ -z "$(git ls-files --others -- "$1")" ]] && return 0
    done
    cmp -s "$1" "$here/../$1" && return 0
    echo "agent-stop-check: $PWD: not run, the branch changed it: $1" >&2
    return 1
  }
  trusted scripts/git-hooks/pre-push || return 0
  changed="$( { git diff --name-only "$base" --; git ls-files --others --exclude-standard; } | sort -u)"
  [[ -n "$changed" || -n "$(git rev-list "$base..HEAD")" ]] || return 0   # no commit and no change since origin/main
  report="$(mktemp "${TMPDIR:-/tmp}/xcmutate-stop-check.XXXXXX")"
  run() {   # run <what> <command...>
    local what="$1"
    shift
    if ! "$@" >>"$report" 2>&1; then
      failed+="$what"$'\n'
      echo "agent-stop-check: failed: $what" >>"$report"
    fi
  }
  touches() { grep -q -E "$1" <<<"$changed"; }
  quietly() { "$@" >/dev/null 2>&1; }   # its message quotes the lines it refuses, which the report must not repeat
  places="$(mktemp "${TMPDIR:-/tmp}/xcmutate-stop-check.XXXXXX")"
  XCMUTATE_SECRET_PLACES="$places" \
    run "private names, paths and secrets (scripts/git-hooks/pre-push --worktree)" scripts/git-hooks/pre-push --worktree
  touches '^(docs/agent-(guide|tasks)\.md|\.claude/skills/mutation-test-loop/|Sources/MutatorRunner/Agent(Guide|Skill|Task)Text\.swift|scripts/generate-agent-guide\.py)' &&
    trusted scripts/generate-agent-guide.py &&
    run "generated texts are out of date: run scripts/generate-agent-guide.py" /usr/bin/python3 -I scripts/generate-agent-guide.py --check
  touches '^(CONTRIBUTING\.md|scripts/checks-for-change\.py)$' && trusted scripts/checks-for-change.py &&
    run "the table of CONTRIBUTING.md and scripts/checks-for-change.py disagree" /usr/bin/python3 -I scripts/checks-for-change.py --check-table
  touches '^(CHANGELOG\.md|changelog\.d/)' && trusted scripts/collect-changelog.py &&
    run "changelog entries: run scripts/collect-changelog.py --check --base origin/main (changelog.d/README.md)" \
      quietly /usr/bin/python3 -I scripts/collect-changelog.py --check --base "$base"
  if [[ -z "$failed" ]]; then
    # Passed: a problem that comes back later in the session blocks again
    [[ -n "$session" ]] && rm -f "$(git rev-parse --git-path xcmutate-agent-stop-check)/$session"
    rm -f "$report" "$places"
    return 0
  fi

  if [[ -n "$session" ]]; then
    # The same problems: the same failing checks, naming the same files (a log that grows keeps its name)
    problems="$({ printf '%s' "$failed"; grep -a -o -E '^[a-z ]+: [^:]+:' "$report" | sort -u; } | git hash-object --stdin)"
    states="$(git rev-parse --git-path xcmutate-agent-stop-check)"
    mkdir -p "$states" 2>/dev/null
    find "$states" -type f -mtime +7 -delete 2>/dev/null       # those of sessions that ended long ago
    state="$states/$session"
    [[ -f "$state" ]] && read -r last attempts <"$state"
    [[ "$last" == "$problems" ]] || attempts=0
    if (( attempts >= 2 )); then
      echo "agent-stop-check: $1: the same problems for the third time; not blocking again (CI runs these checks too)" >&2
      rm -f "$report" "$places"
      return 0
    fi
    echo "$problems $(( attempts + 1 ))" >"$state" 2>/dev/null
  fi
  {
    echo "agent-stop-check: the changes in $1 do not pass the quick checks of AGENTS.md. Fix them before you stop,"
    echo "or, if they cannot be fixed now, say which and why. Output:"
    # Where the search for secrets matched, expected or not, every search's match shows the place and not the text
    grep -a -v '^$' "$report" | /usr/bin/python3 -I -c '
import re, sys
hidden = set(open(sys.argv[1], encoding="utf-8", errors="replace").read().split("\n")) - {""}
match = re.compile(r"^([a-z ]+): (commit [0-9a-f]+:[0-9]+|[^:]+:[0-9]+):")   # as pre-push writes the places
label = re.compile(r"^(secret|path or address|private term|identifier|trailer|address): ")
for line in sys.stdin.buffer.read().decode("utf-8", "replace").split("\n"):
    m = match.match(line)
    if m:
        print(f"{m.group(0)} (text left out)" if m.group(2) in hidden else line)
    elif label.match(line):
        print(f"{label.match(line).group(0)}(a place that cannot be read; text left out)")
    else:
        print(line)' "$places" | cut -c1-300 | head -n 40
    (( $(grep -a -c -v '^$' "$report") > 40 )) && echo "agent-stop-check: ... $(grep -a -c -v '^$' "$report") lines in all"
  } >&2
  rm -f "$report" "$places"
  return 2
}

# A worktree that blocks: its report on standard error. Otherwise what was skipped (a script that the branch changed,
# problems that blocked twice) goes into a systemMessage, which Claude Code shows also when the hook lets it stop
status=0 notes=""
for top in "${tops[@]-}"; do
  [[ -n "$top" ]] || continue
  if out="$( ( check "$top" ) 2>&1 )"; then
    [[ -z "$out" ]] || notes+="$out"$'\n'
  else
    printf '%s\n' "$out" >&2
    status=2
  fi
done
if (( status == 0 )) && [[ -n "$notes" ]]; then
  printf '%s' "$notes" | /usr/bin/python3 -I -c 'import json, sys
print(json.dumps({"systemMessage": sys.stdin.read().strip()}))'
fi
exit "$status"
