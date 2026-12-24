#!/usr/bin/python3
# A stand-in for `xcmutate merge` in the tests of scripts/self-mutation-queue.py (XCMUTATE_BIN): refuses a missing or
# repeated shard (exit 2) and writes the union of the shards' results to every --report.
import json, sys
args = sys.argv[1:]; assert args[0] == "merge"
reports, outputs, i = [], [], 1
while i < len(args):
    if args[i] in ("--report", "--root"): (outputs.append(args[i+1]) if args[i] == "--report" else None); i += 2
    else: reports.append(json.load(open(args[i]))); i += 1
n = reports[0]["shard"]["count"]
if sorted(r["shard"]["index"] for r in reports) != list(range(1, n + 1)): print("shard missing or repeated"); sys.exit(2)
merged = dict(results=[x for r in reports for x in r["results"]], commit=reports[0]["commit"], mergedShards=n)
for spec in outputs:
    kind, path = spec.split(":", 1); json.dump(merged, open(path, "w"))
