#!/usr/bin/python3
"""Publishes the GitHub release of a tag with its files: the job publish of .github/workflows/release.yml.

    scripts/publish-release.py --tag v<version> --commit <sha> --files <dir> --out <dir> [--title <t>] [--notes-file <f>]

The files go into a draft first, and the draft is published only when it holds exactly the files of <dir> (the four
archives, their .sha256 files and xcmutate.rb), each with the digest of the local file, and when the local files pass
the checks below that do not need a published release (the .sha256 files, the formula, the attestations). A release with immutable
releases enabled cannot be changed after it is published, so it must never be published without its files.

What it finds for the tag:

- no release: it creates a draft (only if the tag exists and points to <commit>; it never creates a tag), uploads the
  files, checks them and publishes the draft;
- a draft (an earlier run stopped before publishing it): it uploads the files again, replacing those of the same name,
  deletes files that are not among them, checks them and publishes the draft;
- a published release: it changes nothing. If the release holds all the files, it goes on to the check below, so that
  a run that failed after the publication (the tap) can be run again; otherwise it stops.

Then it downloads the files of the published release into <out> and checks them as a user would: the .sha256 files,
the formula names the SHA-256 of the macOS archive, and each archive passes `gh attestation verify` for the tag (and a
changed copy does not). When the release is immutable it also runs `gh release verify` and `gh release verify-asset`
for each archive, and checks that a changed copy fails. The tap is updated from the formula in <out>.

Environment: GITHUB_REPOSITORY (<owner>/<name>), GH_TOKEN for gh, and XCMUTATE_GH, the gh to run (default gh;
scripts/verify-publish-release.py runs this script with a fake one).
"""

import argparse
import glob
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

GH = os.environ.get("XCMUTATE_GH", "gh")


class Failure(Exception):
    pass


def gh(*args, output_path=None, check=True):
    """Runs gh; returns its stdout (text), or writes it to output_path. None when it failed and check is False."""
    command = [GH, *args]
    if output_path:
        with open(output_path, "wb") as out:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.PIPE)
        stdout = ""
    else:
        result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        stdout = result.stdout.decode("utf-8", "replace")
    if check and result.returncode != 0:
        raise Failure(f"gh {' '.join(args[:3])} failed ({result.returncode}): "
                      f"{result.stderr.decode('utf-8', 'replace').strip()}")
    return stdout if result.returncode == 0 else None


def api(*args, **kwargs):
    out = gh("api", *args, **kwargs)
    return json.loads(out) if out and out.strip() else None


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def log(message):
    print(f"publish-release: {message}", flush=True)


def expected_names(version):
    names = []
    for kind in ("macos-universal", "linux-x86_64", "linux-x86_64-swift6.3", "linux-x86_64-swift6.4"):
        names += [f"xcmutate-{version}-{kind}.tar.gz", f"xcmutate-{version}-{kind}.tar.gz.sha256"]
    return sorted(names + ["xcmutate.rb"])


def archives(names):
    return [name for name in names if name.endswith(".tar.gz")]


def releases_of_tag(repo, tag):
    pages = api("--paginate", "--slurp", f"repos/{repo}/releases?per_page=100") or []
    return [r for page in pages for r in page if r.get("tag_name") == tag]


def tag_commit(repo, tag):
    ref = api(f"repos/{repo}/git/ref/tags/{tag}", check=False)
    if not ref or ref.get("ref") != f"refs/tags/{tag}":
        return None
    target = ref["object"]
    # An annotated tag points to a tag object, which points to the commit
    while target.get("type") == "tag":
        target = api(f"repos/{repo}/git/tags/{target['sha']}")["object"]
    return target.get("sha")


def check_digests(release, files_dir, names):
    """The release must hold exactly `names`, each with the digest of the local file."""
    assets = {a["name"]: a for a in release.get("assets", [])}
    if sorted(assets) != names:
        missing = sorted(set(names) - set(assets))
        extra = sorted(set(assets) - set(names))
        raise Failure(f"the release holds other files than the release's: missing {missing}, extra {extra}")
    for name in names:
        local = sha256(os.path.join(files_dir, name))
        digest = assets[name].get("digest") or ""
        if not digest:
            # GitHub did not give a digest: download the file and compare
            with tempfile.TemporaryDirectory() as tmp:
                path = os.path.join(tmp, name)
                download(release["_repo"], assets[name], path)
                digest = "sha256:" + sha256(path)
        if digest != f"sha256:{local}":
            raise Failure(f"{name} on the release has the digest {digest}, the built file sha256:{local}")


def download(repo, asset, path):
    gh("api", "-H", "Accept: application/octet-stream", f"repos/{repo}/releases/assets/{asset['id']}",
       output_path=path)


def get_release(repo, release_id):
    release = api(f"repos/{repo}/releases/{release_id}")
    release["_repo"] = repo
    return release


def publish(args, repo, names):
    found = releases_of_tag(repo, args.tag)
    published = [r for r in found if not r.get("draft")]
    if not published:
        # Everything that is checked after the publication is checked on the built files first: a published release
        # may not be changed again
        check_files(args.files, names, repo, args.tag, "built")
    drafts = [r for r in found if r.get("draft")]
    if published:
        release = published[0]
        present = sorted(a["name"] for a in release.get("assets", []))
        if present != names:
            missing = sorted(set(names) - set(present))
            raise Failure(f"{args.tag} is published without all of its files (missing {missing}); a published release "
                          "is not changed. Make the next patch version")
        log(f"{args.tag} is published already with all of its files: nothing is uploaded, the published files are checked")
        return
    if len(drafts) > 1:
        raise Failure(f"{len(drafts)} drafts for {args.tag} ({', '.join(str(d['id']) for d in drafts)}): delete all but one")

    commit = tag_commit(repo, args.tag)
    if commit is None:
        raise Failure(f"the tag {args.tag} was not found on GitHub (or GitHub did not answer): push it first, "
                      "a release never creates its tag")
    if commit != args.commit:
        raise Failure(f"the tag {args.tag} points to {commit}, the files were built from {args.commit}")

    if drafts:
        release = get_release(repo, drafts[0]["id"])
        log(f"resuming the draft {release['id']} of {args.tag}")
    else:
        notes = ""
        if args.notes_file:
            with open(args.notes_file, encoding="utf-8") as f:
                notes = f.read().strip()
        created = api("-X", "POST", f"repos/{repo}/releases", "-f", f"tag_name={args.tag}",
                      "-f", f"name={args.title or args.tag}", "-f", f"body={notes or 'See CHANGELOG.md.'}",
                      "-F", "draft=true")
        release = get_release(repo, created["id"])
        log(f"created the draft {release['id']} of {args.tag}")

    # A draft can still be changed: replace files of the same name, and remove files that are not the release's
    for asset in release.get("assets", []):
        if asset["name"] in names and asset.get("digest") == "sha256:" + sha256(os.path.join(args.files, asset["name"])):
            continue
        gh("api", "-X", "DELETE", f"repos/{repo}/releases/assets/{asset['id']}")
        log(f"removed {asset['name']} from the draft")
    present = {a["name"] for a in get_release(repo, release["id"]).get("assets", [])}
    upload_url = release["upload_url"].split("{", 1)[0]
    for name in names:
        if name in present:
            continue
        gh("api", "-X", "POST", "-H", "Content-Type: application/octet-stream", f"{upload_url}?name={name}",
           "--input", os.path.join(args.files, name))
        log(f"uploaded {name}")

    release = get_release(repo, release["id"])
    check_digests(release, args.files, names)
    log(f"the draft holds the {len(names)} files, each with the digest of the built file")

    # Publish only if no other run published a release of the tag in the meantime
    if any(not r.get("draft") for r in releases_of_tag(repo, args.tag)):
        raise Failure(f"another release of {args.tag} was published while this run uploaded; this draft is left as it is")
    api("-X", "PATCH", f"repos/{repo}/releases/{release['id']}", "-F", "draft=false")
    log(f"published {args.tag}")


def attestation(path, repo, tag):
    return gh("attestation", "verify", path, "--repo", repo, "--signer-workflow", f"{repo}/.github/workflows/release.yml",
              "--source-ref", f"refs/tags/{tag}", check=False) is not None


def check_files(directory, names, repo, tag, which):
    """What a user checks: the .sha256 files, the formula, and the attestation of each archive for the tag."""
    for name in archives(names):
        path = os.path.join(directory, name)
        with open(path + ".sha256", encoding="utf-8") as f:
            fields = f.read().split()
        if fields[1:2] != [name] or fields[0] != sha256(path):
            raise Failure(f"{name} does not match {name}.sha256")
    macos = next(name for name in names if name.endswith("-macos-universal.tar.gz"))
    with open(os.path.join(directory, "xcmutate.rb"), encoding="utf-8") as f:
        formula = f.read()
    if f'"{sha256(os.path.join(directory, macos))}"' not in formula:
        raise Failure(f"xcmutate.rb does not name the SHA-256 of {macos}")
    with tempfile.TemporaryDirectory() as tmp:
        changed = os.path.join(tmp, macos)
        shutil.copyfile(os.path.join(directory, macos), changed)
        with open(changed, "ab") as f:
            f.write(b"x")
        for name in archives(names):
            if not attestation(os.path.join(directory, name), repo, tag):
                raise Failure(f"the {which} {name} does not pass gh attestation verify for {tag}")
        if attestation(changed, repo, tag):
            raise Failure("a changed archive passed gh attestation verify")
    log(f"the {which} files match their .sha256 files, the formula names the macOS archive, each archive passes "
        "gh attestation verify for the tag, and a changed archive does not")


def retry(check, attempts=6, wait=10):
    """GitHub may sign the release attestation a little after the release is published."""
    for attempt in range(attempts):
        if check():
            return True
        if attempt + 1 < attempts:
            time.sleep(wait)
    return False


def check_published(args, repo, names):
    release = api(f"repos/{repo}/releases/tags/{args.tag}")
    if release.get("draft"):
        raise Failure(f"{args.tag} is still a draft")
    release["_repo"] = repo
    present = sorted(a["name"] for a in release.get("assets", []))
    if present != names:
        raise Failure(f"the published release holds {present}, expected {names}")
    if os.path.exists(args.out):
        shutil.rmtree(args.out)
    os.makedirs(args.out)
    for asset in release["assets"]:
        download(repo, asset, os.path.join(args.out, asset["name"]))
        digest = asset.get("digest")
        if digest and digest != "sha256:" + sha256(os.path.join(args.out, asset["name"])):
            raise Failure(f"the download of {asset['name']} does not have the digest that GitHub gives for it")

    check_files(args.out, names, repo, args.tag, "published")

    macos = next(name for name in names if name.endswith("-macos-universal.tar.gz"))
    with tempfile.TemporaryDirectory() as tmp:
        changed = os.path.join(tmp, macos)
        shutil.copyfile(os.path.join(args.out, macos), changed)
        with open(changed, "ab") as f:
            f.write(b"x")

        if not release.get("immutable"):
            print(f"::warning::{args.tag} is not immutable: enable immutable releases in the settings of {repo} "
                  "before the next release, so that gh release verify-asset can check its files", flush=True)
            return
        if not retry(lambda: gh("release", "verify", args.tag, "--repo", repo, check=False) is not None):
            raise Failure(f"gh release verify {args.tag} found no valid release attestation")

        def verify_asset(path):
            return gh("release", "verify-asset", args.tag, path, "--repo", repo, check=False) is not None

        for name in archives(names):
            if not retry(lambda: verify_asset(os.path.join(args.out, name))):
                raise Failure(f"{name} does not pass gh release verify-asset {args.tag}")
        if verify_asset(changed):
            raise Failure("a changed archive passed gh release verify-asset")
        log(f"{args.tag} is immutable: each archive passes gh release verify-asset, a changed archive does not")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True, help="the commit the files were built from: the tag's")
    parser.add_argument("--files", required=True, help="the directory of the built files")
    parser.add_argument("--out", required=True, help="where the files of the published release are downloaded to")
    parser.add_argument("--title")
    parser.add_argument("--notes-file")
    args = parser.parse_args()
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if "/" not in repo:
        sys.exit("publish-release: set GITHUB_REPOSITORY to <owner>/<name>")
    if not args.tag.startswith("v"):
        sys.exit(f"publish-release: the tag must be v<version>, got {args.tag}")
    names = expected_names(args.tag[1:])
    local = sorted(os.path.basename(p) for p in glob.glob(os.path.join(args.files, "*")))
    if local != names:
        sys.exit(f"publish-release: {args.files} holds {local}, expected {names}")
    try:
        publish(args, repo, names)
        check_published(args, repo, names)
    except Failure as e:
        print(f"::error::{e}", flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
