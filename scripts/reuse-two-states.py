#!/usr/bin/env python3
"""The two-entry store of the experiment in `scripts/verify-reuse.sh --two-states` (issue #303).

The tool keeps one `reuse/killed.json` per work directory. A run in another state (other product code, other
shared test files, other options) replaces it, so a return to the earlier state takes nothing over. This script
emulates, outside the tool, a store that keeps the latest results of up to two states, and leaves every decision
about a mutant to the tool:

    reuse-two-states.py before <archive> <work-dir> <state-store> <options-key>
    reuse-two-states.py after  <archive> <work-dir> <options-key>
    reuse-two-states.py self-test

`before` runs before a `run --reuse` in <work-dir>. It reads the state of the working tree from <state-store>, the
`reuse/killed.json` that a run with the current store has just written for the same tree (the tool computes the
product and support state; a real implementation would compute them before the run, as it does now). It looks for
an archived store with the same tool version, product state and support state, made with the same options
(<options-key>: the run's options; the environment hash itself contains the work directory, so it is checked by the
tool), and copies it to `<work-dir>/reuse/killed.json`, or removes that file when there is none. The tool then
calls `Reuse.decide` on it as on any store: every Killed is checked against the current declaration hashes, the
baseline test identifiers and the killer test files, and the environment is compared.

`after` runs after it. It archives the store the run wrote as the latest one for its state (replacing the older
one of that state, so a later contrary result removes an older Killed) and evicts the least recently used state
beyond two.

Missing evidence is never a match: an unreadable, incomplete or other-version archived store, or an unknown current
state, is a miss. Each command prints one JSON line.
"""
import json
import os
import shutil
import sys
import tempfile
import time

CAPACITY = 2
FORMAT_VERSION = 1  # ReuseStore.formatVersion
STATE_FIELDS = ("toolVersion", "environment", "productState", "supportState")


def header(path):
    """The state fields of a store, or None when the file cannot be read or is not a complete store."""
    try:
        with open(path) as f:
            store = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(store, dict) or store.get("version") != FORMAT_VERSION or not isinstance(store.get("entries"), dict):
        return None
    if not all(isinstance(store.get(field), str) and store[field] for field in STATE_FIELDS):
        return None
    return {field: store[field] for field in STATE_FIELDS} | {"entries": len(store["entries"])}


def load_index(archive):
    try:
        with open(os.path.join(archive, "index.json")) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"clock": 0, "entries": []}


def save_index(archive, index):
    os.makedirs(archive, exist_ok=True)
    with open(os.path.join(archive, "index.json"), "w") as f:
        json.dump(index, f, indent=2, sort_keys=True)


def archive_bytes(archive, index):
    return sum(os.path.getsize(os.path.join(archive, e["file"])) for e in index["entries"] if os.path.exists(os.path.join(archive, e["file"])))


def before(archive, work_dir, state_store, options):
    started = time.perf_counter()
    target = os.path.join(work_dir, "reuse", "killed.json")
    index = load_index(archive)
    current = header(state_store)
    chosen, reason = None, None
    if current is None:
        reason = "the current state is not known"
    else:
        skipped = 0
        for entry in sorted(index["entries"], key=lambda e: -e["used"]):
            if entry["options"] != options or any(entry[f] != current[f] for f in ("toolVersion", "productState", "supportState")):
                continue
            stored = header(os.path.join(archive, entry["file"]))
            # The index and the file must agree; anything else is treated as missing evidence
            if stored is None or any(stored[f] != entry[f] for f in STATE_FIELDS):
                skipped += 1
                continue
            chosen = entry
            break
        if chosen is None:
            reason = "an archived store of this state is unreadable or incomplete" if skipped else "no archived store of this state"
    if os.path.exists(target):
        os.remove(target)
    if chosen is not None:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copyfile(os.path.join(archive, chosen["file"]), target)
        index["clock"] += 1
        chosen["used"] = index["clock"]
        save_index(archive, index)
    return {"hit": chosen is not None, "reason": reason, "lookupMs": round((time.perf_counter() - started) * 1000, 2),
            "candidates": len(index["entries"])}


def after(archive, work_dir, options):
    source = os.path.join(work_dir, "reuse", "killed.json")
    stored = header(source)
    index = load_index(archive)
    evicted = []
    if stored is not None:
        index["clock"] += 1
        index["entries"] = [e for e in index["entries"] if any(e[f] != stored[f] for f in STATE_FIELDS) or e["options"] != options]
        name = f"store-{index['clock']}.json"
        os.makedirs(archive, exist_ok=True)
        shutil.copyfile(source, os.path.join(archive, name))
        index["entries"].append({f: stored[f] for f in STATE_FIELDS} | {"options": options, "file": name, "used": index["clock"]})
        while len(index["entries"]) > CAPACITY:
            oldest = min(index["entries"], key=lambda e: e["used"])
            index["entries"].remove(oldest)
            evicted.append(oldest["file"])
            try:
                os.remove(os.path.join(archive, oldest["file"]))
            except OSError:
                pass
        save_index(archive, index)
    return {"archived": stored is not None, "evicted": evicted, "states": len(index["entries"]),
            "archiveBytes": archive_bytes(archive, index), "storeBytes": os.path.getsize(source) if os.path.exists(source) else 0}


def corrupt(archive, options):
    """Truncates the most recently used archived store made with these options (the experiment's unreadable input)."""
    index = load_index(archive)
    entries = [e for e in index["entries"] if e["options"] == options]
    if not entries:
        return {"corrupted": None}
    entry = max(entries, key=lambda e: e["used"])
    path = os.path.join(archive, entry["file"])
    with open(path) as f:
        text = f.read()
    with open(path, "w") as f:
        f.write(text[: len(text) // 2])
    return {"corrupted": entry["file"]}


def self_test():
    """Checks the selection on stores written here, without running the tool."""
    failures = []

    def store(path, product, support="s", tool="1", environment="e", version=FORMAT_VERSION, entries=None):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            json.dump({"version": version, "toolVersion": tool, "environment": environment, "productState": product,
                       "supportState": support, "entries": {"k": {}} if entries is None else entries}, f)

    def expect(name, value, wanted):
        if value != wanted:
            failures.append(f"{name}: {value!r}, expected {wanted!r}")

    with tempfile.TemporaryDirectory() as root:
        archive, work, state = (os.path.join(root, n) for n in ("archive", "work", "state/killed.json"))
        kept = os.path.join(work, "reuse", "killed.json")
        for product in ("A", "B"):
            store(kept, product)
            after(archive, work, "o")
        store(state, "A")
        expect("return to A", before(archive, work, state, "o")["hit"], True)
        expect("installed A", header(kept)["productState"], "A")
        expect("other options", before(archive, work, state, "o2")["hit"], False)
        expect("removed after a miss", os.path.exists(kept), False)
        store(state, "A", support="s2")
        expect("changed helper", before(archive, work, state, "o")["hit"], False)
        store(state, "A", tool="2")
        expect("other tool version", before(archive, work, state, "o")["hit"], False)
        os.remove(state)
        expect("unknown state", before(archive, work, state, "o")["reason"], "the current state is not known")
        with open(state, "w") as f:
            f.write("{")
        expect("unreadable state", before(archive, work, state, "o")["hit"], False)
        # B was used less recently than A (A was taken at the return): C evicts B
        store(kept, "C")
        expect("evicts B", len(after(archive, work, "o")["evicted"]), 1)
        store(state, "B")
        expect("B evicted", before(archive, work, state, "o")["hit"], False)
        store(state, "A")
        expect("A kept", before(archive, work, state, "o")["hit"], True)
        # A later result of the same state replaces the earlier one
        store(kept, "A", entries={})
        after(archive, work, "o")
        before(archive, work, state, "o")
        expect("latest of A", header(kept)["entries"], 0)
        expect("one entry per state", len(load_index(archive)["entries"]), 2)
        corrupt(archive, "o")
        expect("truncated store", before(archive, work, state, "o")["reason"], "an archived store of this state is unreadable or incomplete")
        for name, product, kwargs in (("other format version", "D", {"version": 2}), ("no entries", "D", {"entries": "x"}),
                                      ("empty product state", "", {})):
            store(kept, product, **kwargs)
            expect(name, after(archive, work, "o")["archived"], False)
        store(kept, "A")
        after(archive, work, "o")
        path = os.path.join(archive, max(load_index(archive)["entries"], key=lambda e: e["used"])["file"])
        os.chmod(path, 0)
        if os.geteuid() != 0:
            expect("unreadable store", before(archive, work, state, "o")["hit"], False)
        os.chmod(path, 0o644)
    print(json.dumps({"failures": failures}))
    return 1 if failures else 0


def main(argv):
    if argv[:1] == ["self-test"]:
        return self_test()
    if len(argv) == 5 and argv[0] == "before":
        print(json.dumps(before(*argv[1:])))
    elif len(argv) == 4 and argv[0] == "after":
        print(json.dumps(after(*argv[1:])))
    elif len(argv) == 3 and argv[0] == "corrupt":
        print(json.dumps(corrupt(*argv[1:])))
    else:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
