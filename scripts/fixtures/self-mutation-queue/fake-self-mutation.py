#!/usr/bin/python3
# A stand-in for scripts/self-mutation.sh in the tests of scripts/self-mutation-queue.py (SELF_MUTATION_QUEUE_COMMAND):
# records selection.json with the real scripts/self-mutation-record.py, sleeps FAKE_SECONDS, writes a report of the
# mutants of its shard (FAKE_KEYS keys K0 …, split with ShardAssignment's hash; a run cut short holds half of them and
# names the rest as pending) and records its exit status. With FAKE_STOP_BEFORE_REPORT, SIGTERM ends it without a
# report, as in a build or baseline. FAKE_STATUS is the exit status of a run that was not cut short. A part named in the file FAKE_CUT is cut short once per
# mention; one named in FAKE_FAIL fails once per mention (exit 1, no report). SIGTERM cuts the run short. While the file
# FAKE_HOLD exists, the run goes on after FAKE_SECONDS, so that a test decides when the parts end, not the clock.
import hashlib, json, os, signal, subprocess, sys, time
out = os.environ["SELF_MUTATION_OUT"]; os.makedirs(out, exist_ok=True)
repo = os.getcwd()
record = lambda *a: subprocess.run([sys.executable, os.path.join(repo, "scripts/self-mutation-record.py"),
                                     os.path.join(out, "selection.json"), os.path.join(out, "report.json"), *a],
                                    capture_output=True, text=True)
args = sys.argv[1:]
if args == ["--resume"]:
    done = record("resume")
    if done.returncode: print(done.stderr); sys.exit(2)
    args = done.stdout.split("\0")[:-1]
else:
    for name in ("report.json",):
        try: os.remove(os.path.join(out, name))
        except OSError: pass
    record("start", *args)
k, n = map(int, args[args.index("--shard") + 1].split("/"))
keys = [f"K{i}" for i in range(int(os.environ.get("FAKE_KEYS", "30")))]
mine = [key for key in keys if int.from_bytes(hashlib.sha256(key.encode()).digest()[:8], "big") % n == k - 1]
head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
stopped = []
signal.signal(signal.SIGTERM, lambda *_: stopped.append(1))
def once(variable):
    """Whether this part is named in the file of `variable`; removes one mention."""
    path = os.environ.get(variable)
    if not path or not os.path.exists(path):
        return False
    parts = open(path).read().split()
    if str(k) not in parts:
        return False
    parts.remove(str(k)); open(path, "w").write(" ".join(parts))
    return True
cut = once("FAKE_CUT")
if once("FAKE_FAIL"):
    record("finish", "1"); sys.exit(1)
end = time.time() + float(os.environ.get("FAKE_SECONDS", "0.5"))
hold = os.environ.get("FAKE_HOLD")
while (time.time() < end or (hold and os.path.exists(hold))) and not stopped: time.sleep(0.05)
interrupted = bool(stopped) or cut
if stopped and os.environ.get("FAKE_STOP_BEFORE_REPORT"):
    # As a run stopped in its build or baseline: no report
    record("finish", "130"); sys.exit(130)
results = [dict(mutant=dict(key=key), status="Killed", durationSeconds=1) for key in mine]
report = dict(results=results if not interrupted else results[: len(results) // 2],
              pendingKeys=[] if not interrupted else mine[len(mine) // 2:], interrupted=interrupted,
              commit=dict(sha=head), shard=dict(index=k, count=n, candidates=len(keys)))
json.dump(report, open(os.path.join(out, "report.json"), "w"))
status = 130 if interrupted else int(os.environ.get("FAKE_STATUS", "0"))
record("finish", str(status)); sys.exit(status)
