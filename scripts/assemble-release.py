#!/usr/bin/python3
"""Checks the files that the build jobs of .github/workflows/release.yml made and gathers them: the job assemble.

    scripts/assemble-release.py --version <x.y.z> --owner <account> --inputs <dir> --out <dir>

<dir> holds one directory per artifact of the run, as actions/download-artifact writes them without merge-multiple,
and nothing else:

    macos-release/       xcmutate-<version>-macos-universal.tar.gz, its .sha256 file, xcmutate.rb
    linux-release-6.3/   xcmutate-<version>-linux-x86_64-swift6.3.tar.gz, xcmutate-<version>-linux-x86_64.tar.gz,
                         and their .sha256 files
    linux-release-6.4/   xcmutate-<version>-linux-x86_64-swift6.4.tar.gz and its .sha256 file

Each directory must hold exactly its files: a missing file, a file that is not among them, or a file found in two
artifacts stops the script. Then it checks:

- each .sha256 file is one line, `<sha256>  <archive>`, naming its own archive with the SHA-256 of that archive;
- each archive is a gzip stream that reads to its end (the CRC-32 and the length of its trailer match, and nothing
  but another gzip member follows) and holds a tar whose every entry reads in full and that ends with the
  end-of-archive blocks, so a cut or damaged file fails; all of its entries are regular files and directories in a
  directory named as the archive without .tar.gz, with no absolute path, no `..` and no link, and it holds the executable `xcmutate`, `LICENSE` and `THIRD_PARTY_NOTICES.md` as regular files;
- the archive without a toolchain in its name holds the same executable as the one for Swift 6.3 (make-linux-release.sh
  packs one build twice);
- xcmutate.rb is, byte for byte, what scripts/make-formula.sh writes for <version>, the SHA-256 of the macOS archive
  and <owner>.

Only when every check passes are the nine files copied into <out>, which must be empty or not exist yet. Nothing
there is signed or published: the job attest signs what this job uploads, and publish uploads it.
scripts/verify-assemble-release.py runs this script on missing, extra, conflicting and damaged files.
"""

import argparse
import hashlib
import io
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import zlib

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FORMULA = "xcmutate.rb"


class Failure(Exception):
    pass


def log(message):
    print(f"assemble-release: {message}", flush=True)


def archive_names(version):
    """The archives of each artifact (each with a .sha256 file), and the artifact that holds the formula."""
    return {
        "macos-release": [f"xcmutate-{version}-macos-universal.tar.gz"],
        "linux-release-6.3": [f"xcmutate-{version}-linux-x86_64-swift6.3.tar.gz",
                              f"xcmutate-{version}-linux-x86_64.tar.gz"],
        "linux-release-6.4": [f"xcmutate-{version}-linux-x86_64-swift6.4.tar.gz"],
    }


def expected_files(version):
    files = {artifact: sorted([*archives, *(a + ".sha256" for a in archives)])
             for artifact, archives in archive_names(version).items()}
    files["macos-release"] = sorted([*files["macos-release"], FORMULA])
    return files


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def check_layout(inputs, version):
    """Each artifact directory holds exactly its files, as regular files. Returns {file name: path}."""
    expected = expected_files(version)
    problems = []
    if not os.path.isdir(inputs):
        raise Failure(f"{inputs} is not a directory")
    found = sorted(os.listdir(inputs))
    for name in found:
        if name not in expected:
            problems.append(f"{name} is not an artifact of the release (expected {', '.join(sorted(expected))})")
    seen = {}
    for artifact in found:
        directory = os.path.join(inputs, artifact)
        if not os.path.isdir(directory) or os.path.islink(directory):
            continue
        for name in sorted(os.listdir(directory)):
            seen.setdefault(name, []).append(artifact)
    for name, artifacts in sorted(seen.items()):
        if len(artifacts) > 1:
            problems.append(f"{name} is in more than one artifact: {', '.join(artifacts)}")
    paths = {}
    for artifact, names in sorted(expected.items()):
        directory = os.path.join(inputs, artifact)
        if not os.path.isdir(directory) or os.path.islink(directory):
            problems.append(f"the artifact {artifact} is missing")
            continue
        present = sorted(os.listdir(directory))
        for name in present:
            if name not in names:
                problems.append(f"{artifact}/{name} is not a file of the release")
        for name in names:
            path = os.path.join(directory, name)
            if name not in present:
                problems.append(f"{artifact}/{name} is missing")
            elif not stat.S_ISREG(os.lstat(path).st_mode):
                problems.append(f"{artifact}/{name} is not a regular file")
            else:
                paths[name] = path
    if problems:
        raise Failure("the artifacts do not hold the files of the release:\n  " + "\n  ".join(problems))
    return paths


def check_sha256_file(path, archive_name, archive_path):
    with open(path, "rb") as f:
        text = f.read().decode("utf-8", "replace")
    lines = text.splitlines()
    match = re.fullmatch(r"([0-9a-f]{64}) [ *](.+)", lines[0]) if len(lines) == 1 and text.endswith("\n") else None
    if not match:
        raise Failure(f"{os.path.basename(path)} is not one line `<sha256>  {archive_name}`")
    if match.group(2) != archive_name:
        raise Failure(f"{os.path.basename(path)} names {match.group(2)}, not {archive_name}")
    actual = sha256(archive_path)
    if match.group(1) != actual:
        raise Failure(f"{archive_name} has SHA-256 {actual}, its .sha256 file says {match.group(1)}")
    return actual


def check_archive(path, name):
    """Reads the whole archive and every entry; returns the bytes of its executable."""
    top = name[:-len(".tar.gz")]
    required = {f"{top}/xcmutate", f"{top}/LICENSE", f"{top}/THIRD_PARTY_NOTICES.md"}
    regular = {}
    try:
        # The whole gzip stream first, to its end: zlib checks the CRC-32 and the length in each member's trailer,
        # and every byte after the last member must start another member. tarfile alone stops at the end-of-archive
        # block and never reaches the trailer, and the gzip module skips zero bytes after the stream without an
        # error, where `gzip -t` and GNU tar fail
        with open(path, "rb") as f:
            rest = f.read()
        if not rest:
            raise Failure(f"{name} is empty")
        parts = []
        while rest:
            member = zlib.decompressobj(wbits=31)
            parts.append(member.decompress(rest))
            parts.append(member.flush())
            if not member.eof:
                raise Failure(f"{name} cannot be read to the end as a gzip tar: its gzip stream ends before "
                              "its trailer")
            rest = member.unused_data
        data = b"".join(parts)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as tar:
            for member in tar:
                entry = member.name.rstrip("/")
                parts = entry.split("/")
                if entry.startswith("/") or ".." in parts or parts[0] != top:
                    raise Failure(f"{name} holds {member.name}, outside the directory {top}")
                if not member.isfile() and not member.isdir():
                    raise Failure(f"{name}: {member.name} is neither a regular file nor a directory (the builds pack "
                                  "only those; a link could point outside the directory)")
                if member.isfile():
                    content = tar.extractfile(member).read()
                    if len(content) != member.size:
                        raise Failure(f"{name}: {entry} is cut short")
                    if entry in required:
                        regular[entry] = (content, member.mode)
                elif entry in required:
                    raise Failure(f"{name}: {entry} is not a regular file")
            # tarfile also ends the iteration without an error on a damaged header after the first one: the rest of
            # the stream must be the end-of-archive blocks (at least two blocks of zeros) and their zero padding
            rest = data[tar.offset:]
            if len(rest) < 2 * tarfile.BLOCKSIZE or rest.count(0) != len(rest):
                raise Failure(f"{name} does not end with the end-of-archive blocks after its last entry "
                              f"(offset {tar.offset} of {len(data)} bytes)")
    except (tarfile.TarError, EOFError, OSError, ValueError, zlib.error) as error:
        raise Failure(f"{name} cannot be read to the end as a gzip tar: {error}")
    missing = sorted(required - regular.keys())
    if missing:
        raise Failure(f"{name} does not hold {', '.join(missing)}")
    executable, mode = regular[f"{top}/xcmutate"]
    if not mode & 0o111 or not executable:
        raise Failure(f"{name}: {top}/xcmutate is empty or not executable")
    return executable


def check_formula(path, version, macos_sha, owner):
    result = subprocess.run(["bash", os.path.join(REPO, "scripts", "make-formula.sh"), version, macos_sha, owner],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode != 0:
        raise Failure(f"scripts/make-formula.sh failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    with open(path, "rb") as f:
        if f.read() != result.stdout:
            raise Failure(f"{FORMULA} is not the formula of version {version} for the macOS archive "
                          f"(SHA-256 {macos_sha}) and the account {owner}")


def assemble(inputs, out, version, owner):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise Failure(f"the version must look like 1.2.3, not {version!r}")
    if os.path.exists(out) and (not os.path.isdir(out) or os.listdir(out)):
        raise Failure(f"{out} must be an empty directory or not exist")
    paths = check_layout(inputs, version)
    digests, executables = {}, {}
    for artifact, archives in sorted(archive_names(version).items()):
        for name in archives:
            digests[name] = check_sha256_file(paths[name + ".sha256"], name, paths[name])
            executables[name] = check_archive(paths[name], name)
            log(f"{artifact}/{name}: sha256 {digests[name]}, entries read")
    plain = f"xcmutate-{version}-linux-x86_64.tar.gz"
    if executables[plain] != executables[f"xcmutate-{version}-linux-x86_64-swift6.3.tar.gz"]:
        raise Failure(f"{plain} does not hold the executable of the archive for Swift 6.3")
    macos = f"xcmutate-{version}-macos-universal.tar.gz"
    check_formula(paths[FORMULA], version, digests[macos], owner)
    log(f"{FORMULA}: the formula of {macos}")
    os.makedirs(out, exist_ok=True)
    for name in sorted(paths):
        shutil.copyfile(paths[name], os.path.join(out, name))
    log(f"{len(paths)} files checked and copied to {out}")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--version", required=True)
    parser.add_argument("--owner", required=True)
    parser.add_argument("--inputs", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    try:
        assemble(args.inputs, args.out, args.version, args.owner)
    except Failure as failure:
        print(f"::error::assemble-release: {failure}", flush=True)
        sys.exit(1)


if __name__ == "__main__":
    main()
