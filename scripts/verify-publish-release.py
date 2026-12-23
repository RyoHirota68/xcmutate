#!/usr/bin/python3
"""Runs scripts/publish-release.py against a fake gh: the draft, the retries, and what must stop it.

    scripts/verify-publish-release.py

No network and no GitHub account: the fake gh keeps the releases, tags and attestations of a repository in a JSON file
and answers the calls that publish-release.py makes. Each case prints a line; the last line says how many passed.
Exits 1 if one failed. CI runs it (.github/workflows/ci.yml, job release-publish).
"""

import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile

REPO_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(REPO_DIR, "scripts", "publish-release.py")
REPO = "owner/xcmutate"
VERSION = "1.2.3"
TAG = f"v{VERSION}"
COMMIT = "c" * 40

FAKE_GH = r'''
import hashlib, json, os, sys

STATE = os.environ["FAKE_GH_STATE"]
BLOBS = STATE + ".blobs"


def load():
    with open(STATE) as f:
        return json.load(f)


def save(state):
    with open(STATE, "w") as f:
        json.dump(state, f)


def fail(message, code=1):
    sys.stderr.write(message + "\n")
    sys.exit(code)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def blob(asset_id):
    with open(os.path.join(BLOBS, str(asset_id)), "rb") as f:
        return f.read()


def view(state, release):
    assets = []
    for a in release["assets"]:
        digest = None if state.get("no_digest") else "sha256:" + sha(blob(a["id"]))
        assets.append({"id": a["id"], "name": a["name"], "digest": digest})
    return {"id": release["id"], "tag_name": release["tag_name"], "draft": release["draft"],
            "immutable": release["immutable"], "assets": assets,
            "upload_url": f"https://uploads.example/repos/{state['repo']}/releases/{release['id']}/assets{{?name,label}}"}


def release_by_id(state, rid):
    for r in state["releases"]:
        if str(r["id"]) == str(rid):
            return r
    fail("HTTP 404: Not Found")


def api(state, args):
    method, fields, flags, endpoint, input_path = "GET", {}, set(), None, None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "-X":
            method = args[i + 1]; i += 2
        elif a == "-H":
            flags.add(args[i + 1]); i += 2
        elif a in ("-f", "-F"):
            key, value = args[i + 1].split("=", 1)
            fields[key] = (value == "true") if a == "-F" and value in ("true", "false") else value
            i += 2
        elif a == "--input":
            input_path = args[i + 1]; i += 2
        elif a in ("--paginate", "--slurp"):
            flags.add(a); i += 1
        else:
            endpoint = a; i += 1
    repo = state["repo"]
    if endpoint.startswith("https://uploads.example/"):
        path, query = endpoint.split("?", 1)
        name = query.split("name=", 1)[1]
        release = release_by_id(state, path.split("/releases/")[1].split("/")[0])
        if not release["draft"] and release["immutable"]:
            fail("HTTP 422: Cannot upload assets to an immutable release")
        if any(a["name"] == name for a in release["assets"]):
            fail("HTTP 422: already_exists")
        with open(input_path, "rb") as f:
            data = f.read()
        if state.get("corrupt_upload") == name:
            data += b"!"
        asset_id = state["next_id"]; state["next_id"] += 1
        with open(os.path.join(BLOBS, str(asset_id)), "wb") as f:
            f.write(data)
        release["assets"].append({"id": asset_id, "name": name})
        state["calls"].append(f"upload {name}")
        save(state)
        print(json.dumps({"id": asset_id, "name": name}))
        return
    if method == "GET" and endpoint == f"repos/{repo}/releases?per_page=100":
        if "--slurp" not in flags:
            fail("fake gh: list releases with --paginate --slurp")
        print(json.dumps([[view(state, r) for r in state["releases"]]]))
        return
    if method == "GET" and endpoint.startswith(f"repos/{repo}/git/ref/tags/"):
        tag = endpoint.rsplit("/", 1)[1]
        if tag not in state["tags"]:
            fail("HTTP 404: Not Found")
        t = state["tags"][tag]
        obj = {"type": "tag", "sha": "a" * 40} if t.get("annotated") else {"type": "commit", "sha": t["sha"]}
        print(json.dumps({"ref": f"refs/tags/{tag}", "object": obj}))
        return
    if method == "GET" and endpoint.startswith(f"repos/{repo}/git/tags/"):
        for t in state["tags"].values():
            if t.get("annotated"):
                print(json.dumps({"object": {"type": "commit", "sha": t["sha"]}}))
                return
        fail("HTTP 404: Not Found")
    if method == "POST" and endpoint == f"repos/{repo}/releases":
        rid = state["next_id"]; state["next_id"] += 1
        release = {"id": rid, "tag_name": fields["tag_name"], "draft": fields.get("draft", False),
                   "immutable": False, "assets": []}
        state["releases"].append(release)
        state["calls"].append(f"create draft={release['draft']}")
        save(state)
        print(json.dumps(view(state, release)))
        return
    if method == "GET" and endpoint.startswith(f"repos/{repo}/releases/tags/"):
        tag = endpoint.rsplit("/", 1)[1]
        for r in state["releases"]:
            if r["tag_name"] == tag and not r["draft"]:
                print(json.dumps(view(state, r)))
                return
        fail("HTTP 404: Not Found")
    if endpoint.startswith(f"repos/{repo}/releases/assets/"):
        asset_id = int(endpoint.rsplit("/", 1)[1])
        release = next((r for r in state["releases"] if any(a["id"] == asset_id for a in r["assets"])), None)
        if release is None:
            fail("HTTP 404: Not Found")
        if method == "DELETE":
            if not release["draft"] and release["immutable"]:
                fail("HTTP 422: Cannot delete assets of an immutable release")
            name = next(a["name"] for a in release["assets"] if a["id"] == asset_id)
            release["assets"] = [a for a in release["assets"] if a["id"] != asset_id]
            state["calls"].append(f"delete {name}")
            save(state)
            return
        if "Accept: application/octet-stream" in flags:
            sys.stdout.buffer.write(blob(asset_id))
            return
    if endpoint.startswith(f"repos/{repo}/releases/"):
        release = release_by_id(state, endpoint.rsplit("/", 1)[1])
        if method == "GET":
            print(json.dumps(view(state, release)))
            return
        if method == "PATCH":
            if not release["draft"] and release["immutable"]:
                fail("HTTP 422: immutable release")
            if fields.get("draft") is False and release["draft"]:
                release["draft"] = False
                release["immutable"] = state.get("immutable_setting", False)
                state["calls"].append("publish")
            save(state)
            print(json.dumps(view(state, release)))
            return
    fail(f"fake gh: unexpected api call {method} {endpoint}", 2)


def published(state, tag):
    return next((r for r in state["releases"] if r["tag_name"] == tag and not r["draft"]), None)


def main():
    state = load()
    args = sys.argv[1:]
    if args[0] == "api":
        api(state, args[1:])
    elif args[:2] == ["attestation", "verify"]:
        with open(args[2], "rb") as f:
            digest = sha(f.read())
        ref = args[args.index("--source-ref") + 1]
        if state["attested"].get(digest) != ref:
            fail("no matching attestations found")
        print("Verification succeeded!")
    elif args[:2] == ["release", "verify"]:
        r = published(state, args[2])
        if not r or not r["immutable"]:
            fail("no attestation found for the release")
        state["calls"].append("release verify")
        save(state)
    elif args[:2] == ["release", "verify-asset"]:
        r = published(state, args[2])
        with open(args[3], "rb") as f:
            digest = sha(f.read())
        if not r or not r["immutable"] or digest not in {sha(blob(a["id"])) for a in r["assets"]}:
            fail("the asset does not match the release's attestation")
        state["calls"].append("verify-asset")
        save(state)
    else:
        fail(f"fake gh: unexpected call {args}", 2)


main()
'''


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class Case:
    def __init__(self, root, name):
        self.dir = os.path.join(root, name)
        os.makedirs(self.dir)
        self.files = os.path.join(self.dir, "files")
        self.out = os.path.join(self.dir, "out")
        self.state_path = os.path.join(self.dir, "state.json")
        os.makedirs(self.state_path + ".blobs")
        self.gh = os.path.join(self.dir, "gh")
        with open(os.path.join(self.dir, "fake_gh.py"), "w") as f:
            f.write(FAKE_GH)
        with open(self.gh, "w") as f:
            f.write(f"#!/bin/sh\nexec '{sys.executable}' '{self.dir}/fake_gh.py' \"$@\"\n")
        os.chmod(self.gh, os.stat(self.gh).st_mode | stat.S_IEXEC)
        self.local = make_files(self.files, "built")
        self.state = {"repo": REPO, "tags": {TAG: {"sha": COMMIT}}, "releases": [], "next_id": 1000, "calls": [],
                      "attested": {sha256(data): f"refs/tags/{TAG}" for name, data in self.local.items()
                                   if name.endswith(".tar.gz")}}

    def add_release(self, files, draft, immutable=False):
        release = {"id": self.state["next_id"], "tag_name": TAG, "draft": draft, "immutable": immutable, "assets": []}
        self.state["next_id"] += 1
        for name, data in files.items():
            asset_id = self.state["next_id"]
            self.state["next_id"] += 1
            with open(os.path.join(self.state_path + ".blobs", str(asset_id)), "wb") as f:
                f.write(data)
            release["assets"].append({"id": asset_id, "name": name})
        self.state["releases"].append(release)
        return release

    def run(self):
        with open(self.state_path, "w") as f:
            json.dump(self.state, f)
        env = dict(os.environ, XCMUTATE_GH=self.gh, FAKE_GH_STATE=self.state_path, GITHUB_REPOSITORY=REPO)
        result = subprocess.run([sys.executable, SCRIPT, "--tag", TAG, "--commit", COMMIT, "--files", self.files,
                                 "--out", self.out, "--title", f"xcmutate {VERSION}"],
                                env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        with open(self.state_path) as f:
            self.after = json.load(f)
        self.output = result.stdout.decode("utf-8", "replace")
        return result.returncode

    def releases(self):
        return self.after["releases"]

    def assets_of(self, release):
        result = {}
        for a in release["assets"]:
            with open(os.path.join(self.state_path + ".blobs", str(a["id"])), "rb") as f:
                result[a["name"]] = f.read()
        return result

    def out_files(self):
        if not os.path.isdir(self.out):
            return {}
        result = {}
        for name in os.listdir(self.out):
            with open(os.path.join(self.out, name), "rb") as f:
                result[name] = f.read()
        return result


def make_files(directory, seed):
    """The nine files of a release, with archives whose content depends on seed (two builds differ)."""
    os.makedirs(directory, exist_ok=True)
    files = {}
    for kind in ("macos-universal", "linux-x86_64", "linux-x86_64-swift6.3", "linux-x86_64-swift6.4"):
        name = f"xcmutate-{VERSION}-{kind}.tar.gz"
        data = f"{seed} {kind}".encode()
        files[name] = data
        files[name + ".sha256"] = f"{sha256(data)}  {name}\n".encode()
    macos = files[f"xcmutate-{VERSION}-macos-universal.tar.gz"]
    files["xcmutate.rb"] = f'class Xcmutate < Formula\n  sha256 "{sha256(macos)}"\nend\n'.encode()
    for name, data in files.items():
        with open(os.path.join(directory, name), "wb") as f:
            f.write(data)
    return files


def expect(condition, message):
    if not condition:
        raise AssertionError(message)


def case_new_release(c):
    expect(c.run() == 0, "the run failed")
    expect(len(c.releases()) == 1, "not one release")
    r = c.releases()[0]
    expect(not r["draft"], "the release is still a draft")
    expect(c.assets_of(r) == c.local, "the release does not hold the built files")
    calls = c.after["calls"]
    expect(calls[0] == "create draft=True", f"the release was not created as a draft: {calls}")
    expect(calls.index("publish") > max(i for i, call in enumerate(calls) if call.startswith("upload")),
           f"published before all uploads: {calls}")
    expect(c.out_files() == c.local, "the downloaded files differ from the built ones")
    expect("::warning::" in c.output and "not immutable" in c.output, "no warning that the release is not immutable")
    return "no release: a draft is created, gets the nine files, and is published after them"


def case_immutable(c):
    c.state["immutable_setting"] = True
    expect(c.run() == 0, "the run failed")
    calls = c.after["calls"]
    expect(calls.count("verify-asset") == 4, f"gh release verify-asset did not pass for the four archives: {calls}")
    expect("release verify" in calls, "gh release verify was not run")
    expect("changed archive does not" in c.output, "the changed archive was not checked with verify-asset")
    expect("::warning::" not in c.output, "a warning for an immutable release")
    return "immutable releases enabled: each archive passes gh release verify-asset, a changed copy fails"


def case_resume_draft(c):
    stale = make_files(os.path.join(c.dir, "stale"), "earlier build")
    files = dict(stale)
    del files["xcmutate.rb"]                          # the earlier run stopped before the last upload
    files["notes.txt"] = b"not a file of the release"
    files[f"xcmutate-{VERSION}-linux-x86_64.tar.gz"] = c.local[f"xcmutate-{VERSION}-linux-x86_64.tar.gz"]
    c.add_release(files, draft=True)
    expect(c.run() == 0, "the run failed")
    expect(len(c.releases()) == 1, "another release was created instead of resuming the draft")
    r = c.releases()[0]
    expect(not r["draft"], "the draft was not published")
    expect(c.assets_of(r) == c.local, "the draft does not hold exactly the built files")
    calls = c.after["calls"]
    expect("delete notes.txt" in calls, "the extra file was not removed")
    expect(f"upload xcmutate-{VERSION}-linux-x86_64.tar.gz" not in calls, "a file with the same digest was uploaded again")
    return "a draft of an earlier run: stale files are replaced, extra ones removed, unchanged ones kept, then published"


def case_published_complete(c):
    earlier = make_files(os.path.join(c.dir, "earlier"), "earlier build")
    for name, data in earlier.items():
        if name.endswith(".tar.gz"):
            c.state["attested"][sha256(data)] = f"refs/tags/{TAG}"
    c.add_release(earlier, draft=False)
    expect(c.run() == 0, "the run failed")
    calls = c.after["calls"]
    expect(not any(call.startswith(("upload", "delete", "create", "publish")) for call in calls),
           f"a published release was changed: {calls}")
    expect(c.out_files() == earlier, "the published files were not the ones downloaded for the tap")
    return "published with all files (a retry of the tap): nothing changes, the published files are checked and used"


def case_published_incomplete(c):
    files = dict(c.local)
    del files["xcmutate.rb"]
    c.add_release(files, draft=False)
    expect(c.run() == 1, "the run did not fail")
    expect(not c.after["calls"], f"a published release was changed: {c.after['calls']}")
    expect("is published without all of its files" in c.output, "no reason given")
    return "published without all files: stops and changes nothing"


def case_published_not_attested(c):
    other = make_files(os.path.join(c.dir, "other"), "not from the workflow")
    c.add_release(other, draft=False)
    expect(c.run() == 1, "the run did not fail")
    expect("does not pass gh attestation verify" in c.output, "no reason given")
    return "published files without an attestation for the tag: stops before the tap"


def case_no_tag(c):
    c.state["tags"] = {}
    expect(c.run() == 1, "the run did not fail")
    expect(not c.releases(), "a release was created without its tag")
    return "the tag is not on GitHub: no release is created"


def case_tag_elsewhere(c):
    c.state["tags"][TAG] = {"sha": "d" * 40, "annotated": True}
    expect(c.run() == 1, "the run did not fail")
    expect(not c.releases(), "a release was created for a tag on another commit")
    return "an annotated tag on another commit: no release is created"


def case_annotated_tag(c):
    c.state["tags"][TAG] = {"sha": COMMIT, "annotated": True}
    expect(c.run() == 0, "the run failed")
    expect(not c.releases()[0]["draft"], "the release was not published")
    return "an annotated tag on the commit: published"


def case_corrupt_upload(c):
    c.state["corrupt_upload"] = f"xcmutate-{VERSION}-macos-universal.tar.gz"
    expect(c.run() == 1, "the run did not fail")
    expect(c.releases()[0]["draft"], "a release with a wrong file was published")
    expect("has the digest" in c.output, "no reason given")
    return "a file arrives changed: the draft stays a draft"


def case_corrupt_upload_no_digest(c):
    c.state["corrupt_upload"] = "xcmutate.rb"
    c.state["no_digest"] = True
    expect(c.run() == 1, "the run did not fail")
    expect(c.releases()[0]["draft"], "a release with a wrong file was published")
    return "a file arrives changed and GitHub gives no digest: the download is compared, the draft stays a draft"


def case_two_drafts(c):
    c.add_release({}, draft=True)
    c.add_release({}, draft=True)
    expect(c.run() == 1, "the run did not fail")
    expect(all(r["draft"] for r in c.releases()), "a draft was published")
    return "two drafts for the tag: stops"


def case_formula_mismatch(c):
    files = dict(c.local)
    files["xcmutate.rb"] = b'class Xcmutate < Formula\n  sha256 "0000"\nend\n'
    for name, data in files.items():
        with open(os.path.join(c.files, name), "wb") as f:
            f.write(data)
    expect(c.run() == 1, "the run did not fail")
    expect("does not name the SHA-256" in c.output, "no reason given")
    expect(not any(not r["draft"] for r in c.releases()), "a release with a wrong formula was published")
    return "a formula that does not name the macOS archive: nothing is published"


def case_built_not_attested(c):
    c.state["attested"] = {}
    expect(c.run() == 1, "the run did not fail")
    expect(not any(not r["draft"] for r in c.releases()), "a release without attestations was published")
    expect("does not pass gh attestation verify" in c.output, "no reason given")
    return "built archives without an attestation for the tag: nothing is published"


def case_bad_sha256_file(c):
    name = f"xcmutate-{VERSION}-linux-x86_64-swift6.4.tar.gz.sha256"
    with open(os.path.join(c.files, name), "w") as f:
        f.write(f"{'0' * 64}  {name[:-7]}\n")
    expect(c.run() == 1, "the run did not fail")
    expect(not any(not r["draft"] for r in c.releases()), "a release with a wrong .sha256 file was published")
    return "a .sha256 file that does not match its archive: nothing is published"


CASES = [case_new_release, case_immutable, case_resume_draft, case_published_complete, case_published_incomplete,
         case_published_not_attested, case_no_tag, case_tag_elsewhere, case_annotated_tag, case_corrupt_upload,
         case_corrupt_upload_no_digest, case_two_drafts, case_formula_mismatch, case_built_not_attested,
         case_bad_sha256_file]


def main():
    root = tempfile.mkdtemp(prefix="verify-publish-release.")
    failed = 0
    try:
        for case in CASES:
            c = Case(root, case.__name__)
            try:
                line = case(c)
                print(f"passed: {line}")
            except AssertionError as e:
                failed += 1
                print(f"FAILED: {case.__name__}: {e}")
                print("  " + getattr(c, "output", "").replace("\n", "\n  "))
    finally:
        shutil.rmtree(root, ignore_errors=True)
    passed = len(CASES) - failed
    print(f"verify-publish-release: {passed} of {len(CASES)} cases passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
